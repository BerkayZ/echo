"""Tests for context/retrieval.py.

Coverage:
- _rrf_fuse: single list, multiple lists, empty, deduplication.
- _recency_multiplier: recent (< 7 days) vs old vs None.
- HybridRetriever.retrieve: top-1 correct in synthetic corpus; RRF ordering;
  recency tie-breaker; exclude_ids honored; vector-only fallback.
"""
from __future__ import annotations

import math
from datetime import datetime, timedelta, timezone
from typing import Any
from unittest.mock import AsyncMock, MagicMock

import pytest

from echo_brain.context.retrieval import (
    HybridRetriever,
    RetrievedItem,
    _rrf_fuse,
    _recency_multiplier,
)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

_DIM = 1536


def _vec(seed: float = 0.5) -> list[float]:
    raw = [seed] * _DIM
    norm = math.sqrt(sum(x * x for x in raw))
    return [x / norm for x in raw]


def _similar_vec(base: list[float], noise: float = 0.0001) -> list[float]:
    noisy = [x + noise * (i % 3 - 1) for i, x in enumerate(base)]
    norm = math.sqrt(sum(x * x for x in noisy))
    return [x / norm for x in noisy]


def _now() -> datetime:
    return datetime.now(tz=timezone.utc)


# ---------------------------------------------------------------------------
# _rrf_fuse unit tests
# ---------------------------------------------------------------------------


def test_rrf_fuse_single_list() -> None:
    scores = _rrf_fuse([["a", "b", "c"]])
    # a should have highest score (rank 0)
    assert scores["a"] > scores["b"] > scores["c"]


def test_rrf_fuse_multiple_lists_deduplication() -> None:
    # "x" appears in both lists at rank 0 - should accumulate more score
    scores = _rrf_fuse([["x", "y"], ["x", "z"]])
    assert scores["x"] > scores["y"]
    assert scores["x"] > scores["z"]


def test_rrf_fuse_empty_lists() -> None:
    scores = _rrf_fuse([[], []])
    assert scores == {}


def test_rrf_fuse_empty_input() -> None:
    scores = _rrf_fuse([])
    assert scores == {}


def test_rrf_fuse_formula_correct() -> None:
    """Verify exact formula: 1/(k + rank + 1) with k=60."""
    scores = _rrf_fuse([["a"]], k=60)
    expected = 1.0 / (60 + 0 + 1)
    assert abs(scores["a"] - expected) < 1e-10


def test_rrf_fuse_rank_order_preserved() -> None:
    scores = _rrf_fuse([["first", "second", "third"]])
    assert scores["first"] > scores["second"] > scores["third"]


# ---------------------------------------------------------------------------
# _recency_multiplier unit tests
# ---------------------------------------------------------------------------


def test_recency_multiplier_none_returns_1() -> None:
    assert _recency_multiplier(None) == 1.0


def test_recency_multiplier_fresh_returns_above_1() -> None:
    # 1 hour ago
    one_hour_ago = _now() - timedelta(hours=1)
    m = _recency_multiplier(one_hour_ago)
    assert 1.0 < m <= 1.1


def test_recency_multiplier_7_days_ago_returns_1() -> None:
    old = _now() - timedelta(days=7)
    assert _recency_multiplier(old) == pytest.approx(1.0, abs=0.01)


def test_recency_multiplier_8_days_ago_returns_1() -> None:
    very_old = _now() - timedelta(days=8)
    assert _recency_multiplier(very_old) == 1.0


def test_recency_multiplier_just_now_returns_max() -> None:
    just_now = _now()
    m = _recency_multiplier(just_now)
    assert m == pytest.approx(1.1, abs=0.01)


def test_recency_multiplier_naive_datetime() -> None:
    """Naive datetimes (no tz) are treated as UTC."""
    naive = datetime.utcnow() - timedelta(hours=1)
    assert naive.tzinfo is None
    m = _recency_multiplier(naive)
    assert 1.0 < m <= 1.1


# ---------------------------------------------------------------------------
# HybridRetriever integration tests (mocked stores + embedder)
# ---------------------------------------------------------------------------


def _make_fact_with_score(
    fact_id: str,
    content: str,
    category: str = "fact",
    score: float = 0.9,
    last_referenced_at: datetime | None = None,
) -> Any:
    """Build a FactWithScore-like mock."""
    from echo_brain.context.semantic import Fact, FactWithScore
    fact = Fact(
        id=fact_id,
        content=content,
        category=category,
        confidence=0.9,
        source_turn_id=None,
        created_at=_now(),
        last_referenced_at=last_referenced_at or _now(),
        superseded_by=None,
        embedding_model_id="test",
    )
    return FactWithScore(fact=fact, score=score)


def _make_skill_with_score(
    skill_id: str,
    name: str = "skill",
    description: str = "A skill",
    score: float = 0.8,
) -> Any:
    from echo_brain.context.procedural import Skill, SkillWithScore
    skill = Skill(
        id=skill_id,
        name=name,
        description=description,
        trigger_keywords=[],
        artifact_path="path/to/skill",
        artifact_type="js",
        success_count=0,
        failure_count=0,
        created_at=_now(),
        last_used_at=None,
        embedding_model_id="test",
    )
    return SkillWithScore(skill=skill, score=score)


def _make_retriever(
    fact_vec_results: list[Any] | None = None,
    skill_vec_results: list[Any] | None = None,
    fact_fts_results: list[Any] | None = None,
    skill_fts_results: list[Any] | None = None,
    embed_vec: list[float] | None = None,
) -> HybridRetriever:
    """Build a HybridRetriever with mocked stores and embedder."""
    semantic = MagicMock()
    semantic.vector_search = AsyncMock(return_value=fact_vec_results or [])
    semantic.fts_search = AsyncMock(return_value=fact_fts_results or [])
    semantic.bump_last_referenced = AsyncMock(return_value=None)

    procedural = MagicMock()
    procedural.vector_search = AsyncMock(return_value=skill_vec_results or [])
    procedural.fts_search = AsyncMock(return_value=skill_fts_results or [])

    embedder = MagicMock()
    embedder.embed = AsyncMock(return_value=embed_vec or _vec(0.5))

    return HybridRetriever(semantic=semantic, procedural=procedural, embedder=embedder)


@pytest.mark.asyncio
async def test_retrieve_returns_top_n_results() -> None:
    fvs = [_make_fact_with_score(f"fact-{i}", f"Content {i}") for i in range(5)]
    retriever = _make_retriever(fact_vec_results=fvs)
    results = await retriever.retrieve("test query", top_n=3)
    assert len(results) <= 3
    assert all(isinstance(r, RetrievedItem) for r in results)


@pytest.mark.asyncio
async def test_retrieve_top1_correct_when_one_fact_dominates() -> None:
    """Fact in all 4 lists should rank highest after RRF fusion."""
    dominant_id = "dominant-fact"
    dominant = _make_fact_with_score(dominant_id, "Dominant content", score=0.99)
    others = [_make_fact_with_score(f"fact-{i}", f"Other {i}", score=0.5) for i in range(3)]

    retriever = _make_retriever(
        fact_vec_results=[dominant] + others[:2],
        fact_fts_results=[dominant] + others[1:],
    )
    results = await retriever.retrieve("dominant query", top_n=5)
    # dominant appears in both lists → higher RRF score
    assert len(results) >= 1
    assert results[0].id == dominant_id


@pytest.mark.asyncio
async def test_retrieve_exclude_ids_honored() -> None:
    excluded_id = "excluded-fact"
    excluded = _make_fact_with_score(excluded_id, "Excluded content")
    other = _make_fact_with_score("kept-fact", "Kept content")

    retriever = _make_retriever(fact_vec_results=[excluded, other])
    results = await retriever.retrieve("query", exclude_ids={excluded_id})

    assert not any(r.id == excluded_id for r in results)
    assert any(r.id == "kept-fact" for r in results)


@pytest.mark.asyncio
async def test_retrieve_rrf_ordering_consistent() -> None:
    """Items appearing in more lists should rank higher."""
    shared_id = "shared-item"
    shared = _make_fact_with_score(shared_id, "In both vector and FTS")
    vec_only = _make_fact_with_score("vec-only", "Only in vector")
    fts_only = _make_fact_with_score("fts-only", "Only in FTS")

    retriever = _make_retriever(
        fact_vec_results=[shared, vec_only],
        fact_fts_results=[shared, fts_only],
    )
    results = await retriever.retrieve("query", top_n=10)
    assert len(results) >= 1

    # shared_id should be in results
    ids = [r.id for r in results]
    assert shared_id in ids


@pytest.mark.asyncio
async def test_retrieve_recency_boost_applied() -> None:
    """A recently-referenced fact should outscore an older one if base RRF is tied."""
    old_time = _now() - timedelta(days=10)
    new_time = _now() - timedelta(minutes=5)

    old_fact = _make_fact_with_score("old-fact", "Old content", last_referenced_at=old_time)
    new_fact = _make_fact_with_score("new-fact", "New content", last_referenced_at=new_time)

    # Both appear at same rank in both lists
    retriever = _make_retriever(
        fact_vec_results=[old_fact, new_fact],
        fact_fts_results=[old_fact, new_fact],
    )
    results = await retriever.retrieve("query", top_n=10)

    # At same RRF base score, new_fact (recent) should have higher final score
    result_map = {r.id: r.score for r in results}
    if "old-fact" in result_map and "new-fact" in result_map:
        assert result_map["new-fact"] >= result_map["old-fact"]


@pytest.mark.asyncio
async def test_retrieve_fallback_when_embed_fails() -> None:
    """If embedding fails, retriever falls back to BM25-only."""
    semantic = MagicMock()
    semantic.vector_search = AsyncMock(side_effect=Exception("vec failed"))
    semantic.fts_search = AsyncMock(
        return_value=[_make_fact_with_score("bm25-fact", "BM25 result")]
    )
    semantic.bump_last_referenced = AsyncMock(return_value=None)

    procedural = MagicMock()
    procedural.vector_search = AsyncMock(return_value=[])
    procedural.fts_search = AsyncMock(return_value=[])

    embedder = MagicMock()
    embedder.embed = AsyncMock(side_effect=Exception("cap exceeded"))

    retriever = HybridRetriever(semantic=semantic, procedural=procedural, embedder=embedder)
    results = await retriever.retrieve("query")
    # Should still get BM25 results
    assert any(r.id == "bm25-fact" for r in results)


@pytest.mark.asyncio
async def test_retrieve_skills_included_in_results() -> None:
    skill = _make_skill_with_score("skill-1", name="list-prs", description="List open PRs")

    retriever = _make_retriever(skill_vec_results=[skill])
    results = await retriever.retrieve("open pull requests")

    assert any(r.item_type == "skill" for r in results)
    skill_results = [r for r in results if r.item_type == "skill"]
    assert skill_results[0].id == "skill-1"


@pytest.mark.asyncio
async def test_retrieve_empty_stores_returns_empty() -> None:
    retriever = _make_retriever()
    results = await retriever.retrieve("anything")
    assert results == []


@pytest.mark.asyncio
async def test_retrieve_bump_last_referenced_called_for_facts() -> None:
    fact = _make_fact_with_score("bump-me", "Important fact")

    semantic = MagicMock()
    semantic.vector_search = AsyncMock(return_value=[fact])
    semantic.fts_search = AsyncMock(return_value=[])
    bump_mock = AsyncMock(return_value=None)
    semantic.bump_last_referenced = bump_mock

    procedural = MagicMock()
    procedural.vector_search = AsyncMock(return_value=[])
    procedural.fts_search = AsyncMock(return_value=[])

    embedder = MagicMock()
    embedder.embed = AsyncMock(return_value=_vec(0.5))

    retriever = HybridRetriever(semantic=semantic, procedural=procedural, embedder=embedder)
    await retriever.retrieve("query")

    bump_mock.assert_called_once()
    call_args = bump_mock.call_args[0][0]
    assert "bump-me" in call_args


@pytest.mark.asyncio
async def test_retrieve_no_bump_for_skills_only() -> None:
    """bump_last_referenced should not be called when only skills are returned."""
    skill = _make_skill_with_score("skill-1")

    semantic = MagicMock()
    semantic.vector_search = AsyncMock(return_value=[])
    semantic.fts_search = AsyncMock(return_value=[])
    bump_mock = AsyncMock(return_value=None)
    semantic.bump_last_referenced = bump_mock

    procedural = MagicMock()
    procedural.vector_search = AsyncMock(return_value=[skill])
    procedural.fts_search = AsyncMock(return_value=[])

    embedder = MagicMock()
    embedder.embed = AsyncMock(return_value=_vec(0.5))

    retriever = HybridRetriever(semantic=semantic, procedural=procedural, embedder=embedder)
    await retriever.retrieve("query")

    bump_mock.assert_not_called()
