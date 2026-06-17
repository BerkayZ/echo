"""Hybrid retrieval pipeline: BM25 + vector + RRF re-rank.

HybridRetriever
---------------
Combines:
1. Titan embedding of the query (1 foreground call, cached).
2. Parallel: fact vector KNN (k=10), skill vector KNN (k=3), fact FTS5 (k=10),
   skill FTS5 (k=10).
3. RRF fusion (k=60): score = sum(1 / (60 + rank_i)) across all source lists.
4. exclude_ids filter (last 5 episodic turn ids already in episodic context).
5. Recency boost: up to 1.1x for items referenced within 7 days.
6. Return top-N=8.
7. Update last_referenced_at for returned facts (best-effort).

Output shape: ``list[RetrievedItem]`` ordered highest-score first.
"""
from __future__ import annotations

import asyncio
import logging
from datetime import datetime, timezone
from typing import Any, Literal

from pydantic import BaseModel

from echo_brain.context import RetrievalError as RetrievalError  # re-exported for backwards compat
from echo_brain.context.semantic import FactWithScore, SemanticStore
from echo_brain.context.procedural import SkillWithScore, ProceduralStore

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Output shape
# ---------------------------------------------------------------------------


class RetrievedItem(BaseModel):
    """A single retrieved memory item - fact or skill."""

    item_type: Literal["fact", "skill"]
    id: str
    content: str          # facts.content OR skills.description
    score: float          # fused RRF + recency-boosted score
    metadata: dict[str, Any]   # category for facts, artifact_path for skills


# ---------------------------------------------------------------------------
# RRF constants
# ---------------------------------------------------------------------------

_RRF_K = 60
_TOP_N = 8
_RECENCY_DAYS = 7
_RECENCY_BOOST_MAX = 1.1  # cap multiplier


# ---------------------------------------------------------------------------
# Recency helper
# ---------------------------------------------------------------------------


def _recency_multiplier(last_referenced_at: datetime | None) -> float:
    """Return a recency multiplier in [1.0, 1.1].

    Items referenced within _RECENCY_DAYS days get up to a 10 % boost,
    proportional to how recent they are.
    """
    if last_referenced_at is None:
        return 1.0
    now = datetime.now(tz=timezone.utc)
    # Ensure timezone-awareness
    if last_referenced_at.tzinfo is None:
        last_referenced_at = last_referenced_at.replace(tzinfo=timezone.utc)
    days_ago = (now - last_referenced_at).total_seconds() / 86_400
    if days_ago >= _RECENCY_DAYS:
        return 1.0
    fraction = max(0.0, 1.0 - days_ago / _RECENCY_DAYS)
    return 1.0 + 0.1 * fraction


# ---------------------------------------------------------------------------
# RRF fusion
# ---------------------------------------------------------------------------


def _rrf_fuse(
    ranked_lists: list[list[str]],
    k: int = _RRF_K,
) -> dict[str, float]:
    """Compute RRF scores from multiple ranked id lists.

    Args:
        ranked_lists: Each inner list is a ranked sequence of item ids
                      (rank 0 = best).
        k:            RRF constant (default 60).

    Returns:
        Dict mapping item_id → fused RRF score (higher = better).
    """
    scores: dict[str, float] = {}
    for ranked in ranked_lists:
        for rank, item_id in enumerate(ranked):
            scores[item_id] = scores.get(item_id, 0.0) + 1.0 / (k + rank + 1)
    return scores


# ---------------------------------------------------------------------------
# HybridRetriever
# ---------------------------------------------------------------------------


class HybridRetriever:
    """Hybrid retrieval pipeline.

    Usage::

        retriever = HybridRetriever(semantic, procedural, embedder)
        items = await retriever.retrieve(query, exclude_ids={"turn-id-1", ...})
    """

    def __init__(
        self,
        semantic: SemanticStore,
        procedural: ProceduralStore,
        embedder: Any,  # TitanEmbedder (avoid circular import)
    ) -> None:
        self._semantic = semantic
        self._procedural = procedural
        self._embedder = embedder

    async def retrieve(
        self,
        query: str,
        exclude_ids: set[str] | None = None,
        top_n: int = _TOP_N,
        query_embedding: list[float] | None = None,
    ) -> list[RetrievedItem]:
        """Run the hybrid retrieval pipeline for *query*.

        Steps:
        1. Embed query (1 foreground Titan call, cached) - skipped if
           query_embedding is supplied.
        2. Parallel: vector_search facts/skills + FTS5 facts/skills.
        3. RRF re-rank (k=60).
        4. Filter exclude_ids.
        5. Recency tie-breaker (up to 1.1x boost).
        6. Return top_n=8.
        7. Bump last_referenced_at on returned facts.

        Args:
            query:           User query text.
            exclude_ids:     Set of item ids to exclude (last 5 turn ids typically).
            top_n:           Number of items to return.
            query_embedding: Pre-computed query vector. When provided, the embed step is skipped.

        Returns:
            List of RetrievedItem ordered by descending fused score.

        Raises:
            RetrievalError: on unrecoverable failure.
        """
        exclude = exclude_ids or set()

        # Step 1: embed query (skip if caller already computed the embedding)
        if query_embedding is not None:
            query_vec: list[float] = query_embedding
        else:
            try:
                query_vec = await self._embedder.embed(query, kind="foreground")
            except Exception as exc:  # broad: cap exceeded or Bedrock down; BM25 still works
                logger.warning(
                    "retrieval.embed_failed: %s, falling back to BM25-only", exc
                )
                query_vec = []

        # Step 2: parallel searches
        results = await self._parallel_search(query_vec, query)
        fact_vec_hits, skill_vec_hits, fact_bm25_hits, skill_bm25_hits = results

        # Step 3: RRF fusion
        # Build ranked id lists for each source
        fvec_ids = [h.fact.id for h in fact_vec_hits]
        svec_ids = [h.skill.id for h in skill_vec_hits]
        fbm_ids = [h.fact.id for h in fact_bm25_hits]
        sbm_ids = [h.skill.id for h in skill_bm25_hits]

        rrf_scores = _rrf_fuse([fvec_ids, svec_ids, fbm_ids, sbm_ids])

        # Step 4: filter exclude_ids
        filtered_scores = {
            item_id: score
            for item_id, score in rrf_scores.items()
            if item_id not in exclude
        }

        # Build a lookup of item metadata (score, content, metadata, last_ref)
        item_lookup: dict[str, RetrievedItem] = {}
        last_ref_lookup: dict[str, datetime | None] = {}

        for h in fact_vec_hits + fact_bm25_hits:
            fid = h.fact.id
            if fid not in item_lookup:
                item_lookup[fid] = RetrievedItem(
                    item_type="fact",
                    id=fid,
                    content=h.fact.content,
                    score=0.0,  # will be set below
                    metadata={
                        "category": h.fact.category,
                        "confidence": h.fact.confidence,
                    },
                )
                last_ref_lookup[fid] = h.fact.last_referenced_at

        for h in skill_vec_hits + skill_bm25_hits:
            sid = h.skill.id
            if sid not in item_lookup:
                item_lookup[sid] = RetrievedItem(
                    item_type="skill",
                    id=sid,
                    content=h.skill.description,
                    score=0.0,
                    metadata={
                        "name": h.skill.name,
                        "artifact_path": h.skill.artifact_path,
                        "artifact_type": h.skill.artifact_type,
                        "trigger_keywords": h.skill.trigger_keywords,
                    },
                )
                last_ref_lookup[sid] = h.skill.last_used_at

        # Step 5: apply recency boost and fused score
        boosted: list[RetrievedItem] = []
        for item_id, base_score in filtered_scores.items():
            if item_id not in item_lookup:
                continue
            item = item_lookup[item_id].model_copy()
            multiplier = _recency_multiplier(last_ref_lookup.get(item_id))
            item.score = base_score * min(multiplier, _RECENCY_BOOST_MAX)
            boosted.append(item)

        boosted.sort(key=lambda x: x.score, reverse=True)
        top_items = boosted[:top_n]

        # Step 7: bump last_referenced_at on returned facts (best-effort)
        fact_ids_returned = [
            item.id for item in top_items if item.item_type == "fact"
        ]
        if fact_ids_returned:
            try:
                await self._semantic.bump_last_referenced(fact_ids_returned)
            except Exception as exc:  # non-fatal
                logger.debug("retrieval.bump_last_referenced failed: %s", exc)

        logger.debug(
            "retrieval.retrieve query=%r total_candidates=%d returned=%d",
            query[:60],
            len(boosted),
            len(top_items),
        )
        return top_items

    async def _parallel_search(
        self,
        query_vec: list[float],
        query_text: str,
    ) -> tuple[
        list[FactWithScore],
        list[SkillWithScore],
        list[FactWithScore],
        list[SkillWithScore],
    ]:
        """Run all four retrieval sources in parallel."""

        async def _fact_vec() -> list[FactWithScore]:
            if not query_vec:
                return []
            try:
                return await self._semantic.vector_search(query_vec, k=10)
            except Exception as exc:
                logger.warning("retrieval.fact_vec_failed: %s", exc)
                return []

        async def _skill_vec() -> list[SkillWithScore]:
            if not query_vec:
                return []
            try:
                return await self._procedural.vector_search(
                    query_vec, k=10, min_score=0.0
                )
            except Exception as exc:
                logger.warning("retrieval.skill_vec_failed: %s", exc)
                return []

        async def _fact_bm25() -> list[FactWithScore]:
            try:
                return await self._semantic.fts_search(query_text, k=10)
            except Exception as exc:
                logger.warning("retrieval.fact_bm25_failed: %s", exc)
                return []

        async def _skill_bm25() -> list[SkillWithScore]:
            try:
                return await self._procedural.fts_search(query_text, k=10)
            except Exception as exc:
                logger.warning("retrieval.skill_bm25_failed: %s", exc)
                return []

        fv, sv, fb, sb = await asyncio.gather(
            _fact_vec(), _skill_vec(), _fact_bm25(), _skill_bm25()
        )
        return fv, sv, fb, sb
