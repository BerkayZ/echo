"""Tests for ContextEngine / WorkdirIndexer integration.

Coverage:
  - test_assemble_context_includes_workdir_hits_when_indexer_set
  - test_assemble_context_skips_workdir_when_indexer_none
  - test_assemble_context_reuses_query_embedding
  - test_assemble_context_continues_on_workdir_failure
"""
from __future__ import annotations

import pathlib
import tempfile
from typing import Any
from unittest.mock import AsyncMock, MagicMock

import pytest

from echo_brain.context.engine import ContextEngine
from echo_brain.workdir.indexer import WorkdirRetrievalHit


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _make_episodic_mock() -> MagicMock:
    ep = MagicMock()
    ep.last_n_turns = AsyncMock(return_value=[])
    ep.get_summary = AsyncMock(return_value=None)
    return ep


def _make_retriever_mock() -> MagicMock:
    r = MagicMock()
    r.retrieve = AsyncMock(return_value=[])
    return r


def _make_embedder_mock(call_log: list[str] | None = None) -> MagicMock:
    """Return an embedder whose .embed records each call into call_log."""
    log = call_log if call_log is not None else []
    vec = [0.1] * 1536

    async def _embed(text: str, kind: str = "foreground") -> list[float]:
        log.append(f"{kind}:{text}")
        return list(vec)

    embedder = MagicMock()
    embedder.embed = AsyncMock(side_effect=_embed)
    return embedder


def _make_engine(
    *,
    workdir_indexer: Any | None,
    embedder: Any | None = None,
    retriever: Any | None = None,
) -> ContextEngine:
    """Build a ContextEngine with mocked subsystems."""
    if embedder is None:
        embedder = _make_embedder_mock()
    if retriever is None:
        retriever = _make_retriever_mock()
    return ContextEngine(
        episodic=_make_episodic_mock(),
        semantic=MagicMock(),
        procedural=MagicMock(),
        retriever=retriever,
        summarizer=MagicMock(),
        embedder=embedder,
        bedrock=MagicMock(),
        workdir_indexer=workdir_indexer,
    )


# ---------------------------------------------------------------------------
# Test 1: workdir hits flow through when indexer is set
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_assemble_context_includes_workdir_hits_when_indexer_set() -> None:
    """When a WorkdirIndexer is wired, its hits ride on AssembledContext."""
    hit = WorkdirRetrievalHit(
        file_path="/wd/notes/idea.md",
        rel_path="notes/idea.md",
        l0_abstract="L0 abstract about a clever idea.",
        l1_overview="# idea.md\n\n## Purpose\nA clever idea about embeddings.",
        chunk_text="Some chunk text matching the query.",
        similarity=0.82,
        chunk_index=0,
    )
    indexer = MagicMock()
    indexer.retrieve = AsyncMock(return_value=[hit])

    engine = _make_engine(workdir_indexer=indexer)
    ctx = await engine.assemble_context(
        user_message="tell me about embeddings",
        conversation_id="conv-1",
    )

    assert len(ctx.workdir_hits) == 1
    assert ctx.workdir_hits[0].file_path == "/wd/notes/idea.md"
    assert ctx.workdir_hits[0].l1_overview.startswith("# idea.md")
    indexer.retrieve.assert_awaited_once()
    # And k=8 was used (the default)
    kwargs = indexer.retrieve.call_args.kwargs
    assert kwargs.get("k") == 8
    assert kwargs.get("query") == "tell me about embeddings"
    # query_embedding was passed (zero double-embed)
    assert kwargs.get("query_embedding") is not None
    assert len(kwargs.get("query_embedding")) == 1536


# ---------------------------------------------------------------------------
# Test 2: indexer=None is graceful - empty hits, no error
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_assemble_context_skips_workdir_when_indexer_none() -> None:
    """When no WorkdirIndexer is wired, assemble_context still succeeds."""
    engine = _make_engine(workdir_indexer=None)

    ctx = await engine.assemble_context(
        user_message="any query",
        conversation_id="conv-2",
    )

    assert ctx.workdir_hits == []


# ---------------------------------------------------------------------------
# Test 3: the query embedding is computed exactly once and reused
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_assemble_context_reuses_query_embedding() -> None:
    """Semantic retrieval + workdir retrieval share ONE Titan embed call.

    Mocking the embedder defeats the in-memory cache, so this test cleanly
    asserts that ContextEngine pre-embeds once and threads the vector down
    to both downstream paths.
    """
    call_log: list[str] = []
    embedder = _make_embedder_mock(call_log)

    indexer = MagicMock()
    indexer.retrieve = AsyncMock(return_value=[])

    engine = _make_engine(workdir_indexer=indexer, embedder=embedder)

    await engine.assemble_context(
        user_message="hello world",
        conversation_id="conv-3",
    )

    # Exactly ONE embed call across the whole assembly path.
    assert embedder.embed.await_count == 1, (
        f"expected 1 Titan call (shared embedding) but got "
        f"{embedder.embed.await_count}: {call_log!r}"
    )

    # The retriever received the pre-computed embedding (not None).
    retriever_kwargs = engine._retriever.retrieve.call_args.kwargs  # type: ignore[attr-defined]
    assert retriever_kwargs.get("query_embedding") is not None

    # The workdir indexer also received it.
    workdir_kwargs = indexer.retrieve.call_args.kwargs
    assert workdir_kwargs.get("query_embedding") is not None

    # And they're the SAME vector (identity check).
    assert retriever_kwargs["query_embedding"] == workdir_kwargs["query_embedding"]


# ---------------------------------------------------------------------------
# Test 4: workdir failure is non-fatal
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_assemble_context_continues_on_workdir_failure() -> None:
    """A WorkdirIndexer exception must not break context assembly."""
    indexer = MagicMock()
    indexer.retrieve = AsyncMock(
        side_effect=RuntimeError("simulated workdir DB error")
    )

    engine = _make_engine(workdir_indexer=indexer)

    # Must NOT raise.
    ctx = await engine.assemble_context(
        user_message="anything",
        conversation_id="conv-4",
    )

    assert ctx.workdir_hits == []
    indexer.retrieve.assert_awaited_once()
