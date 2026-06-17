"""Tests for workdir RPC handlers.

Coverage:
  - test_get_workdir_status_handler_shape - returns required keys; unavailable pre-init
  - test_sync_workdir_batch_handler_returns_indexed_count - indexes file, returns count
  - test_set_workdir_sync_policy_persists - policy persists to workdir_meta
"""
from __future__ import annotations

import asyncio
import pathlib
import tempfile
from typing import Any
from unittest.mock import AsyncMock, MagicMock

import pytest

import echo_brain.rpc.server as server_module
from echo_brain.rpc.server import RPCServer, _register_default_handlers
from echo_brain.rpc.schema import GetWorkdirStatusResult, SyncWorkdirBatchResult
from echo_brain.workdir.store import WorkdirStore
from echo_brain.workdir.ignore import IgnoreMatcher
from echo_brain.workdir.indexer import WorkdirIndexer


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _make_embedded_server() -> RPCServer:
    """Return a freshly-constructed RPCServer with all handlers wired."""
    server = RPCServer()
    _register_default_handlers(server)
    return server


def _make_bedrock_mock() -> MagicMock:
    bedrock = MagicMock()
    bedrock.last_usage = None

    _call_count = {"n": 0}

    async def _ok(*args: Any, **kwargs: Any) -> str:
        bedrock.last_usage = {"inputTokens": 100, "outputTokens": 50}
        _call_count["n"] += 1
        return f"Generated text {_call_count['n']}"

    bedrock.invoke_haiku = AsyncMock(side_effect=_ok)
    return bedrock


def _make_embedder_mock() -> MagicMock:
    embedder = MagicMock()

    async def _embed(text: str, kind: str = "foreground") -> list[float]:
        return [0.5] * 1536

    embedder.embed = AsyncMock(side_effect=_embed)
    embedder.initialise = AsyncMock()
    return embedder


async def _build_indexer(workdir: pathlib.Path) -> WorkdirIndexer:
    store = WorkdirStore(db_path=workdir / "workdir.db")
    await store.initialize()
    ignore = IgnoreMatcher(workdir=workdir)
    indexer = WorkdirIndexer(
        workdir=workdir,
        store=store,
        ignore_matcher=ignore,
        bedrock=_make_bedrock_mock(),
        embedder=_make_embedder_mock(),
    )
    await indexer.initialize()
    return indexer


# ---------------------------------------------------------------------------
# Test 1: get_workdir_status returns required keys (no indexer)
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_get_workdir_status_handler_shape() -> None:
    """get_workdir_status should return required keys regardless of init state."""
    # Save and restore module-level _workdir_indexer
    old_indexer = server_module._workdir_indexer
    server_module._workdir_indexer = None
    try:
        server = _make_embedded_server()
        handler = server._handlers["get_workdir_status"]
        result = await handler(None)

        # Must have all required keys
        assert "indexed_files" in result
        assert "total_size_mb" in result
        assert "last_sync_at" in result
        assert "workdir_index_available" in result
        assert result["workdir_index_available"] is False  # not initialized
        assert result["indexed_files"] == 0
    finally:
        server_module._workdir_indexer = old_indexer


@pytest.mark.asyncio
async def test_get_workdir_status_handler_with_indexer() -> None:
    """get_workdir_status should return live data when indexer is initialized."""
    tmp = tempfile.TemporaryDirectory()
    with tmp:
        wd = pathlib.Path(tmp.name)
        indexer = await _build_indexer(wd)

        # Index one file
        md_file = wd / "sample.md"
        md_file.write_text("# Sample\nHello.", encoding="utf-8")
        await indexer.sync_batch([md_file])

        old_indexer = server_module._workdir_indexer
        server_module._workdir_indexer = indexer
        try:
            server = _make_embedded_server()
            handler = server._handlers["get_workdir_status"]
            result = await handler(None)

            assert result["workdir_index_available"] is True
            assert result["indexed_files"] == 1
            assert result["last_sync_at"] != ""
        finally:
            server_module._workdir_indexer = old_indexer


# ---------------------------------------------------------------------------
# Test 2: sync_workdir_batch handler returns indexed count
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_sync_workdir_batch_handler_returns_indexed_count() -> None:
    """sync_workdir_batch should index a file and return indexed=1."""
    tmp = tempfile.TemporaryDirectory()
    with tmp:
        wd = pathlib.Path(tmp.name)
        indexer = await _build_indexer(wd)

        md_file = wd / "readme.md"
        md_file.write_text("# Readme\nContent.", encoding="utf-8")

        old_indexer = server_module._workdir_indexer
        server_module._workdir_indexer = indexer
        try:
            server = _make_embedded_server()
            handler = server._handlers["sync_workdir_batch"]

            result = await handler({"paths": [str(md_file)], "force": True})

            assert result["indexed"] == 1
            assert result["skipped"] == 0
            assert result["failed"] == []
            assert "embed_calls_used" in result
        finally:
            server_module._workdir_indexer = old_indexer


# ---------------------------------------------------------------------------
# Test 3: set_workdir_sync_policy persists to store
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_set_workdir_sync_policy_persists() -> None:
    """set_workdir_sync_policy should persist file_size_cap_mb to workdir_meta."""
    tmp = tempfile.TemporaryDirectory()
    with tmp:
        wd = pathlib.Path(tmp.name)
        indexer = await _build_indexer(wd)
        store: WorkdirStore = indexer._store  # type: ignore[attr-defined]

        old_indexer = server_module._workdir_indexer
        server_module._workdir_indexer = indexer
        try:
            server = _make_embedded_server()
            handler = server._handlers["set_workdir_sync_policy"]

            result = await handler({"file_size_cap_mb": 2.5})

            assert result["ok"] is True

            # Verify persisted in workdir_meta
            stored_val = await store.get_meta("file_size_cap_mb")
            assert stored_val == "2.5"

            # Verify max_file_size_bytes updated on the indexer
            expected_bytes = int(2.5 * 1024 * 1024)
            assert indexer._max_file_size_bytes == expected_bytes  # type: ignore[attr-defined]
        finally:
            server_module._workdir_indexer = old_indexer


# ---------------------------------------------------------------------------
# Test 4: dismiss_workdir_batch is a no-op returning ok=True
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_dismiss_workdir_batch_returns_ok() -> None:
    """dismiss_workdir_batch should always return {ok: True}."""
    server = _make_embedded_server()
    handler = server._handlers["dismiss_workdir_batch"]
    result = await handler({"batch_id": "test-batch-123"})
    assert result["ok"] is True
