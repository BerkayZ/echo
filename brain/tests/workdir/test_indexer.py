"""Tests for WorkdirIndexer orchestration.

Coverage:
  - test_sync_batch_indexes_new_file - full pipeline: L0+L1+embed+store
  - test_sync_batch_skips_unchanged_file - sha256 dedup prevents second Haiku call
  - test_sync_batch_over_cap_raises - cap check blocks batch
  - test_sync_batch_force_bypasses_cap - force=True skips cap check
  - test_retrieve_returns_relevant_files - vector search returns best match
  - test_full_reindex_with_paths_none - None paths -> walker scan
  - test_pending_changes_filters_via_ignore - ignored paths removed
  - test_sync_progress_notifications_emitted - one notification per file
"""
from __future__ import annotations

import asyncio
import pathlib
import tempfile
from typing import Any
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from echo_brain.workdir.store import WorkdirStore
from echo_brain.workdir.ignore import IgnoreMatcher
from echo_brain.workdir.indexer import WorkdirIndexer, WorkdirOverCapError
from echo_brain.workdir.cost_estimator import WorkdirBatchEstimate
from echo_brain.llm.spend_tracker import SpendTracker


# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------


def _tmp_workdir() -> tuple[tempfile.TemporaryDirectory, pathlib.Path]:  # type: ignore[type-arg]
    tmp = tempfile.TemporaryDirectory()
    return tmp, pathlib.Path(tmp.name)


async def _make_store(tmp_dir: pathlib.Path) -> WorkdirStore:
    store = WorkdirStore(db_path=tmp_dir / "workdir.db")
    await store.initialize()
    return store


async def _make_tracker(cap_usd: float = 50.0) -> tuple[SpendTracker, tempfile.TemporaryDirectory]:  # type: ignore[type-arg]
    tmp = tempfile.TemporaryDirectory()
    tracker = SpendTracker(cap_usd=cap_usd, db_path=pathlib.Path(tmp.name) / "spend.db")
    await tracker.initialize()
    return tracker, tmp


def _make_bedrock_mock(
    l0_text: str = "L0 abstract text.",
    l1_text: str = "# L1 Overview\nPurpose: ...",
    raise_exc: Exception | None = None,
) -> MagicMock:
    """Build a BedrockClient mock whose invoke_haiku returns canned text."""
    bedrock = MagicMock()
    bedrock.last_usage = None

    if raise_exc is not None:
        async def _raise(*args: Any, **kwargs: Any) -> str:
            raise raise_exc

        bedrock.invoke_haiku = AsyncMock(side_effect=_raise)
    else:
        _call_count = {"n": 0}

        async def _ok(*args: Any, **kwargs: Any) -> str:
            bedrock.last_usage = {"inputTokens": 500, "outputTokens": 100}
            _call_count["n"] += 1
            # Return L0 on odd calls, L1 on even calls
            if _call_count["n"] % 2 == 1:
                return l0_text
            return l1_text

        bedrock.invoke_haiku = AsyncMock(side_effect=_ok)

    return bedrock


def _make_embedder_mock(vec_value: float = 0.5) -> MagicMock:
    """Build a TitanEmbedder mock that returns a 1536-dim uniform vector."""
    embedder = MagicMock()
    _vec = [vec_value] * 1536

    async def _embed(text: str, kind: str = "foreground") -> list[float]:
        return list(_vec)

    embedder.embed = AsyncMock(side_effect=_embed)
    embedder.initialise = AsyncMock()
    return embedder


async def _make_indexer(
    workdir: pathlib.Path,
    store: WorkdirStore | None = None,
    bedrock: Any | None = None,
    embedder: Any | None = None,
    spend_tracker: Any | None = None,
    max_file_size_bytes: int = 1_048_576,
) -> WorkdirIndexer:
    """Build a WorkdirIndexer with sensible mock defaults."""
    if store is None:
        store = await _make_store(workdir)
    ignore = IgnoreMatcher(workdir=workdir)
    if bedrock is None:
        bedrock = _make_bedrock_mock()
    if embedder is None:
        embedder = _make_embedder_mock()
    indexer = WorkdirIndexer(
        workdir=workdir,
        store=store,
        ignore_matcher=ignore,
        bedrock=bedrock,
        embedder=embedder,
        spend_tracker=spend_tracker,
        max_file_size_bytes=max_file_size_bytes,
    )
    await indexer.initialize()
    return indexer


# ---------------------------------------------------------------------------
# Test 1: sync_batch indexes a new file
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_sync_batch_indexes_new_file() -> None:
    """A new .md file should produce a workdir_files row + chunk rows."""
    tmp, wd = _tmp_workdir()
    with tmp:
        md_file = wd / "notes.md"
        md_file.write_text("# My Notes\n\nThis is a test note.\n", encoding="utf-8")

        store = await _make_store(wd)
        indexer = await _make_indexer(wd, store=store)

        result = await indexer.sync_batch([md_file])

        assert result.indexed == 1
        assert result.skipped == 0
        assert result.failed == []

        # Check workdir_files row
        row = await store.get_file(str(md_file))
        assert row is not None
        assert row["sync_status"] == "indexed"
        assert row["l0_abstract"] != ""
        assert row["l1_overview"] != ""
        assert row["file_type"] == "markdown"

        # Check at least one chunk row
        all_files = await store.list_files()
        assert len(all_files) == 1

        # Confirm chunks exist via vector_search
        hits = await store.vector_search([0.5] * 1536, k=5)
        assert len(hits) >= 1
        assert hits[0]["file_path"] == str(md_file)


# ---------------------------------------------------------------------------
# Test 2: sync_batch skips unchanged file (sha256 dedup)
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_sync_batch_skips_unchanged_file() -> None:
    """Syncing the same content twice should not trigger Bedrock/embed calls the 2nd time."""
    tmp, wd = _tmp_workdir()
    with tmp:
        md_file = wd / "readme.md"
        md_file.write_text("# Readme\n\nHello world.\n", encoding="utf-8")

        bedrock = _make_bedrock_mock()
        embedder = _make_embedder_mock()
        store = await _make_store(wd)
        indexer = await _make_indexer(wd, store=store, bedrock=bedrock, embedder=embedder)

        # First sync - should call Bedrock + embed
        result1 = await indexer.sync_batch([md_file])
        assert result1.indexed == 1

        calls_after_first = bedrock.invoke_haiku.call_count
        embed_after_first = embedder.embed.call_count
        assert calls_after_first >= 2   # at least L0 + L1
        assert embed_after_first >= 1

        # Second sync - same content; should skip
        result2 = await indexer.sync_batch([md_file])
        assert result2.indexed == 0
        assert result2.skipped == 1
        assert result2.failed == []

        # No additional Bedrock or embed calls
        assert bedrock.invoke_haiku.call_count == calls_after_first
        assert embedder.embed.call_count == embed_after_first


# ---------------------------------------------------------------------------
# Test 3: sync_batch raises WorkdirOverCapError when cap exceeded
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_sync_batch_over_cap_raises() -> None:
    """With a $0.0001 cap, syncing a large file should raise WorkdirOverCapError."""
    tmp, wd = _tmp_workdir()
    with tmp:
        _ttmp = tempfile.TemporaryDirectory()
        small_tracker = SpendTracker(
            cap_usd=0.0001,
            db_path=pathlib.Path(_ttmp.name) / "spend.db",
        )
        await small_tracker.initialize()
        with _ttmp:
            # Write enough content to generate a non-trivial cost estimate
            big_file = wd / "big.md"
            big_file.write_text("# Big File\n" + "word " * 2000, encoding="utf-8")

            indexer = await _make_indexer(wd, spend_tracker=small_tracker)

            with pytest.raises(WorkdirOverCapError) as exc_info:
                await indexer.sync_batch([big_file], force=False)

            assert exc_info.value.reason  # has a non-empty reason string
            assert isinstance(exc_info.value.estimate, WorkdirBatchEstimate)
            assert exc_info.value.estimate.file_count == 1


# ---------------------------------------------------------------------------
# Test 4: sync_batch with force=True bypasses cap
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_sync_batch_force_bypasses_cap() -> None:
    """force=True should bypass the cap check and index the file."""
    tmp, wd = _tmp_workdir()
    with tmp:
        _ttmp = tempfile.TemporaryDirectory()
        with _ttmp:
            small_tracker = SpendTracker(
                cap_usd=0.0001,
                db_path=pathlib.Path(_ttmp.name) / "spend.db",
            )
            await small_tracker.initialize()

            md_file = wd / "test.md"
            md_file.write_text("# Forced\n" + "word " * 2000, encoding="utf-8")

            store = await _make_store(wd)
            indexer = await _make_indexer(wd, store=store, spend_tracker=small_tracker)

            # force=True - should NOT raise
            result = await indexer.sync_batch([md_file], force=True)

            assert result.indexed == 1
            assert result.failed == []


# ---------------------------------------------------------------------------
# Test 5: retrieve returns the most relevant file
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_retrieve_returns_relevant_files() -> None:
    """After indexing 3 files, retrieve should rank the most relevant first.

    Strategy: the query embedding has a non-zero component in dim 0 only.
    File A's embedding also has dim 0 non-zero (highest cosine match).
    Files B and C have zero in dim 0 (orthogonal; sim = 0).
    """
    tmp, wd = _tmp_workdir()
    with tmp:
        store = await _make_store(wd)

        # Query is a unit vector along dim 0
        import math as _math
        dim = 1536
        query_vec = [0.0] * dim
        query_vec[0] = 1.0  # unit vector in dim 0

        # File A: aligns with query (dim 0 dominant)
        vec_a = [0.0] * dim
        vec_a[0] = 1.0

        # File B: orthogonal to query (dim 1 only)
        vec_b = [0.0] * dim
        vec_b[1] = 1.0

        # File C: orthogonal to query (dim 2 only)
        vec_c = [0.0] * dim
        vec_c[2] = 1.0

        for path_str, vec, l0 in [
            (str(wd / "a.md"), vec_a, "File A about databases"),
            (str(wd / "b.md"), vec_b, "File B about networking"),
            (str(wd / "c.md"), vec_c, "File C about graphics"),
        ]:
            await store.upsert_file(
                path=path_str,
                content_sha256="abc",
                size_bytes=100,
                mtime=0.0,
                file_type="markdown",
                sync_status="indexed",
                l0_abstract=l0,
            )
            await store.upsert_chunk(
                file_path=path_str,
                chunk_index=0,
                text=l0,
                embedding=vec,
                token_count=10,
            )

        # Build embedder that returns the query_vec (dim-0 unit vector)
        _qv = query_vec

        async def _embed_query(text: str, kind: str = "foreground") -> list[float]:
            return list(_qv)

        embedder = MagicMock()
        embedder.embed = AsyncMock(side_effect=_embed_query)

        bedrock = _make_bedrock_mock()
        indexer = WorkdirIndexer(
            workdir=wd,
            store=store,
            ignore_matcher=IgnoreMatcher(workdir=wd),
            bedrock=bedrock,
            embedder=embedder,
        )

        hits = await indexer.retrieve("databases", k=3)

        assert len(hits) >= 1
        # File A (cosine sim = 1.0 with query) should rank first
        assert "a.md" in hits[0].file_path
        # Verify A has the highest similarity
        assert hits[0].similarity > 0.9


# ---------------------------------------------------------------------------
# Test 6: full reindex with paths=None scans workdir via walker
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_full_reindex_with_paths_none() -> None:
    """Calling sync_batch(None) should scan workdir and index all eligible files."""
    tmp, wd = _tmp_workdir()
    with tmp:
        # Write 3 files
        (wd / "a.md").write_text("# A\nContent A", encoding="utf-8")
        (wd / "b.py").write_text("def foo(): pass\n", encoding="utf-8")
        (wd / "c.txt").write_text("Plain text content\n", encoding="utf-8")

        store = await _make_store(wd)
        indexer = await _make_indexer(wd, store=store)

        result = await indexer.sync_batch(None)  # full reindex

        # All 3 files should be indexed (plus possibly the .echoignore that was written)
        assert result.indexed >= 3
        assert result.failed == []

        all_indexed = await store.list_files()
        paths_indexed = {pathlib.Path(f["path"]).name for f in all_indexed}
        assert "a.md" in paths_indexed
        assert "b.py" in paths_indexed
        assert "c.txt" in paths_indexed


# ---------------------------------------------------------------------------
# Test 7: pending_changes filters via ignore matcher
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_pending_changes_filters_via_ignore() -> None:
    """Ignored paths should be removed; valid paths should pass through."""
    tmp, wd = _tmp_workdir()
    with tmp:
        visible = wd / "visible.md"
        visible.write_text("visible", encoding="utf-8")

        # node_modules is in the built-in ignore list
        (wd / "node_modules").mkdir()
        ignored = wd / "node_modules" / "pkg.js"
        ignored.write_text("module", encoding="utf-8")

        indexer = await _make_indexer(wd)

        result = await indexer.pending_changes([str(visible), str(ignored)])

        assert len(result) == 1
        assert result[0].name == "visible.md"


# ---------------------------------------------------------------------------
# Test 8: sync_progress notifications emitted for each file
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_sync_progress_notifications_emitted() -> None:
    """One workdir.sync_progress notification per file should be emitted."""
    tmp, wd = _tmp_workdir()
    with tmp:
        files = []
        for name in ["one.md", "two.md", "three.md"]:
            f = wd / name
            f.write_text(f"# {name}\nContent.", encoding="utf-8")
            files.append(f)

        notifications: list[tuple[str, dict[str, Any]]] = []

        async def _capture_notify(method: str, params: dict[str, Any]) -> None:
            notifications.append((method, params))

        indexer = await _make_indexer(wd)
        result = await indexer.sync_batch(files, notify_fn=_capture_notify)

        assert result.indexed == 3

        progress_events = [n for n in notifications if n[0] == "workdir.sync_progress"]
        assert len(progress_events) == 3

        # completed should go from 1 → 3
        completed_vals = sorted(n[1]["completed"] for n in progress_events)
        assert completed_vals == [1, 2, 3]
