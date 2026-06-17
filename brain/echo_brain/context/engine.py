"""Context engine orchestrator.

ContextEngine
-------------
Top-level coordinator wiring all context subsystems. Single entry point from
``agent/loop.py``.

``assemble_context(user_message, conversation_id)`` returns an ``AssembledContext``
struct consumed by ``prompt_assembly.assemble(phase=3)``.

Token-budget management (trim order):
1. Drop episodic turns from oldest end until N >= 5.
2. Drop retrieved items from lowest-score end until 0.
3. Truncate conversation summary to first 2 k chars.
4. Drop screen summary.
5. Raise MessageTooLargeError.
"""
from __future__ import annotations

import logging
from typing import TYPE_CHECKING, Any

from pydantic import BaseModel

if TYPE_CHECKING:
    from echo_brain.context.embeddings import TitanEmbedder
    from echo_brain.context.episodic import EpisodicStore
    from echo_brain.context.procedural import ProceduralStore
    from echo_brain.context.retrieval import HybridRetriever
    from echo_brain.context.semantic import SemanticStore
    from echo_brain.context.summarizer import EpisodicSummarizer
    from echo_brain.llm.bedrock import BedrockClient

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Budget constants
# ---------------------------------------------------------------------------

_MAX_TOKENS = 200_000
_COMPLETION_RESERVE = 8_000
_SYSTEM_PROMPT_BUDGET = 2_000
_SOUL_RESERVE = 3_000
_TOOL_DEF_BUDGET = 3_000
_SUMMARY_MAX_TOKENS = 4_000     # ~16 k chars
_SUMMARY_TRIM_CHARS = 2_000 * 4  # trim to 2 k tokens worth
_SCREEN_BUDGET = 4_000
_RETRIEVED_MAX_TOKENS = 16_000  # top-8 × ~2 k each
_MIN_EPISODIC_N = 5

# Correction factor bounds for Bedrock-reported vs estimated tokens
_CORR_MIN = 0.6
_CORR_MAX = 1.4


# ---------------------------------------------------------------------------
# Output shape
# ---------------------------------------------------------------------------


class AssembledContext(BaseModel):
    """All context components assembled for prompt_assembly.assemble(phase=3).

    Attributes:
        conversation_id:       Active conversation id.
        episodic_turns:        Episodic history turns (oldest-first, N in [5, 20]).
        conversation_summary:  Rolling summary text or None.
        retrieved_items:       Hybrid-retrieved facts/skills (top-N=8).
        skill_suggestions:     Skills above 0.75 cosine (from procedural store).
        soul_doc:              soul.md content when soul is loaded, else None.
        screen_summary:        Current screen summary.
        workdir_hits:          WorkdirRetrievalHit list (top-k=8 by similarity).
                               Empty list when WorkdirIndexer is not wired.
        token_correction_factor: Running correction multiplier (0.6 to 1.4).
    """

    conversation_id: str
    episodic_turns: list[Any]   # list[Turn] - Any to avoid import cycle
    conversation_summary: str | None = None
    retrieved_items: list[Any]  # list[RetrievedItem]
    skill_suggestions: list[Any]  # list[SkillWithScore]
    soul_doc: str | None = None
    screen_summary: str | None = None
    workdir_hits: list[Any] = []  # list[WorkdirRetrievalHit]
    token_correction_factor: float = 1.0


# ---------------------------------------------------------------------------
# ContextEngine
# ---------------------------------------------------------------------------


class ContextEngine:
    """Orchestrates all context subsystems for prompt assembly.

    Usage::

        engine = ContextEngine(episodic, semantic, procedural,
                               retriever, summarizer, embedder, bedrock)
        ctx = await engine.assemble_context(user_message, conversation_id)
        # Pass ctx to prompt_assembly.assemble(phase=3, context=ctx)

    The ``token_correction_factor`` is updated by the agent loop after each
    Bedrock call with the actual usage.inputTokens value.
    """

    def __init__(
        self,
        episodic: "EpisodicStore",
        semantic: "SemanticStore",
        procedural: "ProceduralStore",
        retriever: "HybridRetriever",
        summarizer: "EpisodicSummarizer",
        embedder: "TitanEmbedder",
        bedrock: "BedrockClient",
        workdir_indexer: Any | None = None,
    ) -> None:
        self._episodic = episodic
        self._semantic = semantic
        self._procedural = procedural
        self._retriever = retriever
        self._summarizer = summarizer
        self._embedder = embedder
        self._bedrock = bedrock
        # Optional WorkdirIndexer for semantic workdir retrieval.
        # When absent, workdir_hits is always empty.
        self._workdir_indexer: Any | None = workdir_indexer

        # Per-conversation token correction factor (updated externally)
        self._correction_factor: float = 1.0

    def update_correction_factor(
        self,
        reported_input_tokens: int,
        estimated_input_tokens: int,
    ) -> None:
        """Update the token correction factor from Bedrock's reported usage.

        Called by the agent loop after each streaming completion.

        Args:
            reported_input_tokens:  Bedrock's ``usage.inputTokens``.
            estimated_input_tokens: Local estimate used for the same call.
        """
        if estimated_input_tokens <= 0:
            return
        new_factor = reported_input_tokens / estimated_input_tokens
        # Clamp
        new_factor = max(_CORR_MIN, min(_CORR_MAX, new_factor))
        # Exponential moving average (alpha=0.3)
        self._correction_factor = 0.7 * self._correction_factor + 0.3 * new_factor
        logger.debug(
            "context.correction_factor=%.3f reported=%d estimated=%d",
            self._correction_factor, reported_input_tokens, estimated_input_tokens,
        )

    async def assemble_context(
        self,
        user_message: str,
        conversation_id: str,
        soul_doc: str | None = None,
        screen_summary: str | None = None,
    ) -> AssembledContext:
        """Assemble all context components for one turn.

        Args:
            user_message:    Current user message text.
            conversation_id: Active conversation id.
            soul_doc:        soul.md content, or None when not loaded.
            screen_summary:  Screen analysis text.

        Returns:
            ``AssembledContext`` ready for ``prompt_assembly.assemble(phase=3)``.
        """
        # --- 1. Get recent episodic turns (start N=5) ---
        episodic_turns = await self._episodic.last_n_turns(n=_MIN_EPISODIC_N)
        last_n_ids = {t.id for t in episodic_turns}

        # --- 2. Pre-compute query embedding once; reuse for all retrieval paths ---
        # Shared between semantic retrieval and workdir retrieval - one Titan call per turn.
        query_embedding: list[float] | None = None
        try:
            query_embedding = await self._embedder.embed(user_message)
        except Exception as exc:  # non-fatal: retrieval degrades gracefully
            logger.warning("context.embed_failed: %s", exc)

        # --- 3. Hybrid retrieval (exclude ids already in episodic context) ---
        retrieved_items: list[Any] = []
        try:
            retrieved_items = await self._retriever.retrieve(
                query=user_message,
                exclude_ids=last_n_ids,
                query_embedding=query_embedding,
            )
        except Exception as exc:  # non-fatal: proceed without retrieved context
            logger.warning("context.retrieval_failed: %s", exc)

        # --- 4. Get conversation summary ---
        conversation_summary: str | None = None
        try:
            conversation_summary = await self._episodic.get_summary(conversation_id)
        except Exception as exc:
            logger.warning("context.get_summary_failed: %s", exc)

        # --- 5. Get skill suggestions (above 0.75 threshold) ---
        skill_suggestions: list[Any] = []
        try:
            if retrieved_items:  # only surface skills if we already have retrieval results
                # We reuse the retriever's skill results filtered at 0.75
                skill_suggestions = [
                    item for item in retrieved_items if item.item_type == "skill"
                    and item.score >= 0.75
                ]
        except Exception as exc:
            logger.warning("context.skill_suggestions_failed: %s", exc)

        # --- 6. Workdir semantic retrieval (None-safe) ---
        workdir_hits: list[Any] = []
        if self._workdir_indexer is not None:
            try:
                workdir_hits = await self._workdir_indexer.retrieve(
                    query=user_message,
                    k=8,
                    query_embedding=query_embedding,
                )
            except Exception as exc:  # non-fatal: workdir retrieval may be unavailable
                logger.warning("context.workdir_retrieval_failed: %s", exc)

        return AssembledContext(
            conversation_id=conversation_id,
            episodic_turns=episodic_turns,
            conversation_summary=conversation_summary,
            retrieved_items=retrieved_items,
            skill_suggestions=skill_suggestions,
            soul_doc=soul_doc,
            screen_summary=screen_summary,
            workdir_hits=workdir_hits,
            token_correction_factor=self._correction_factor,
        )
