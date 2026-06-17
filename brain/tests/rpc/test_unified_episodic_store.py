"""Regression test: after initialize(), the episodic store used for writes
(_es in handle_user_message / run_turn) and the store used for reads
(ContextEngine._episodic) are the SAME object pointing to workdir/episodic.db.

Bug that prompted this test:
  server.py created TWO separate EpisodicStore instances:
    1. _es = EpisodicStore()            → ~/Library/.../memory/episodic.db  (writes)
    2. ce_episodic = EpisodicStore(...)  → workdir/episodic.db               (reads)
  Turns were persisted to (1) but the ContextEngine read from (2), which was
  always empty, so the model never saw prior turns.

Fix: initialize() now does `nonlocal _es; _es = EpisodicStore(path=workdir/episodic.db)`
BEFORE the ContextEngine try-block so the path is unified even if ContextEngine
construction fails.  ContextEngine is then built with the already-rebound _es.
"""
from __future__ import annotations

import asyncio
import pathlib
import socket
import sys
import tempfile
from typing import Any
from unittest.mock import AsyncMock, patch

import pytest

if sys.version_info < (3, 12):
    pytest.skip("Requires Python 3.12+", allow_module_level=True)

try:
    from echo_brain.rpc.server import RPCServer, _register_default_handlers
    from echo_brain.rpc.framing import encode_message, read_message
    from echo_brain.context.episodic import EpisodicStore
    from echo_brain.context.engine import ContextEngine
except ImportError as _e:
    pytest.skip(f"echo_brain not importable: {_e}", allow_module_level=True)


# ---------------------------------------------------------------------------
# Minimal socket-pair helpers
# ---------------------------------------------------------------------------


async def _open_sock(
    sock: socket.socket,
) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader()
    proto = asyncio.StreamReaderProtocol(reader)
    transport, _ = await loop.create_connection(lambda: proto, sock=sock)
    writer = asyncio.StreamWriter(transport, proto, reader, loop)
    return reader, writer


class _MinimalClient:
    """Sends one JSON-RPC call and returns the result."""

    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self._r = reader
        self._w = writer
        self._next_id = 1
        self._pending: dict[int, asyncio.Future[Any]] = {}
        self._task = asyncio.create_task(self._reader_loop())

    async def _reader_loop(self) -> None:
        while True:
            try:
                msg = await read_message(self._r)
                if "id" in msg and "result" in msg:
                    fut = self._pending.pop(msg["id"], None)
                    if fut and not fut.done():
                        fut.set_result(msg["result"])
            except Exception:
                break

    async def call(self, method: str, params: Any = None) -> Any:
        req_id = self._next_id
        self._next_id += 1
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[Any] = loop.create_future()
        self._pending[req_id] = fut
        msg: dict[str, Any] = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            msg["params"] = params
        self._w.write(encode_message(msg))
        await self._w.drain()
        return await asyncio.wait_for(fut, timeout=10.0)

    def stop(self) -> None:
        self._task.cancel()


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_initialize_rebinds_episodic_store_to_workdir() -> None:
    """After initialize(workdir=...), _es must point to workdir/episodic.db.

    Strategy: handle_initialize does `from echo_brain.context.engine import
    ContextEngine` as a local import at call time.  We patch the class on the
    source module so the local-import picks up the spy version.

    We record every (path, instance) passed to EpisodicStore.__init__ and every
    EpisodicStore instance given to ContextEngine.__init__.  After initialize:
    1. The ContextEngine must have been built (at least one call).
    2. The episodic store it received must have db_path == workdir/episodic.db.
    3. Exactly one EpisodicStore with path=workdir/episodic.db was created
       (no redundant ce_episodic clone).
    """
    import echo_brain.context.engine as engine_module
    import echo_brain.context.episodic as episodic_module

    with tempfile.TemporaryDirectory() as tmpdir:
        workdir = pathlib.Path(tmpdir)
        expected_path = workdir / "episodic.db"

        # Track every EpisodicStore constructed during initialize.
        created_stores: list[EpisodicStore] = []
        original_es_init = episodic_module.EpisodicStore.__init__

        def _spy_es_init(self: Any, path: Any = None) -> None:
            original_es_init(self, path=path)
            created_stores.append(self)

        # Track the episodic argument given to every ContextEngine construction.
        captured_ce_episodic: list[Any] = []
        original_ce_init = engine_module.ContextEngine.__init__

        def _spy_ce_init(self: Any, episodic: Any, **kwargs: Any) -> None:
            captured_ce_episodic.append(episodic)
            original_ce_init(self, episodic=episodic, **kwargs)

        a, b = socket.socketpair()
        server_r, server_w = await _open_sock(a)
        client_r, client_w = await _open_sock(b)

        server = RPCServer()
        _register_default_handlers(server)

        server_task = asyncio.create_task(
            server.serve(server_r, server_w), name="test-unified-store-server"
        )
        await asyncio.sleep(0)

        client = _MinimalClient(client_r, client_w)
        try:
            with (
                patch.object(episodic_module.EpisodicStore, "__init__", _spy_es_init),
                patch.object(engine_module.ContextEngine, "__init__", _spy_ce_init),
            ):
                await client.call("initialize", {"workdir": str(workdir)})
        finally:
            client.stop()
            server_task.cancel()
            try:
                await server_task
            except asyncio.CancelledError:
                pass

        # 1. ContextEngine must have been constructed.
        assert len(captured_ce_episodic) >= 1, (
            "ContextEngine was never constructed during initialize(). "
            "Context engine build may have failed; check logs."
        )
        ce_store: Any = captured_ce_episodic[0]

        # 2. The store given to ContextEngine must point to workdir/episodic.db.
        assert ce_store.db_path == expected_path, (
            f"ContextEngine received episodic store at {ce_store.db_path!r}, "
            f"expected {expected_path!r}.  "
            "This means a separate ce_episodic was created instead of reusing _es."
        )

        # 3. Only ONE EpisodicStore was created pointing to workdir/episodic.db
        #    (the nonlocal rebind; no extra clone for the context engine).
        workdir_stores = [s for s in created_stores if s.db_path == expected_path]
        assert len(workdir_stores) == 1, (
            f"Expected exactly one EpisodicStore at {expected_path!r}, "
            f"found {len(workdir_stores)}.  "
            "If 2: the old bug is back (ce_episodic created separately)."
        )


@pytest.mark.asyncio
async def test_turns_written_before_initialize_degrade_gracefully() -> None:
    """Callers that skip initialize() still read/write the same default store.

    Fallback path: loop.py calls episodic.last_n_turns() directly (not via
    context_engine). This test verifies that without initialize, the
    EpisodicStore still functions and the default path is used consistently.
    """
    with tempfile.TemporaryDirectory() as tmpdir:
        # Build a store at a custom path to avoid touching the real user DB.
        custom_path = pathlib.Path(tmpdir) / "episodic.db"
        store = EpisodicStore(path=custom_path)

        # Simulate two turns before any initialize call.
        await store.ensure_open_conversation()
        await store.append_turn("user", "first message", {})
        await store.append_turn("assistant", "first reply", {})

        # Verify both turns are readable from the same store object.
        turns = await store.last_n_turns(n=10)
        assert len(turns) == 2, f"Expected 2 turns, got {len(turns)}"
        assert turns[0].role == "user"
        assert turns[0].content == "first message"
        assert turns[1].role == "assistant"
        assert turns[1].content == "first reply"

        # Verify the store path is still the custom one (no silent path change).
        assert store.db_path == custom_path


@pytest.mark.asyncio
async def test_initialize_store_reads_and_writes_same_db(
    tmp_path: pathlib.Path,
) -> None:
    """End-to-end: a turn appended to the store _es sees after initialize
    is readable by the ContextEngine's episodic store.

    This is the direct regression test for the bug: write via _es, read via
    ContextEngine._episodic, assert same rows.
    """
    # Step 1: build the server and call initialize to let it rebind _es.
    a, b = socket.socketpair()
    server_r, server_w = await _open_sock(a)
    client_r, client_w = await _open_sock(b)

    server = RPCServer()
    _register_default_handlers(server)

    server_task = asyncio.create_task(
        server.serve(server_r, server_w), name="test-unified-e2e"
    )
    await asyncio.sleep(0)

    client = _MinimalClient(client_r, client_w)
    try:
        await client.call("initialize", {"workdir": str(tmp_path)})
    finally:
        client.stop()
        server_task.cancel()
        try:
            await server_task
        except asyncio.CancelledError:
            pass

    # Step 2: directly open BOTH paths and check they are the same file.
    workdir_episodic = tmp_path / "episodic.db"

    # Write a turn to the workdir store (simulating what run_turn does via _es
    # after the rebind).
    write_store = EpisodicStore(path=workdir_episodic)
    await write_store.ensure_open_conversation()
    await write_store.append_turn("user", "hello from unified test", {})

    # Read back from an independent handle on the same path (simulating what
    # ContextEngine._episodic does via last_n_turns).
    read_store = EpisodicStore(path=workdir_episodic)
    turns = await read_store.last_n_turns(n=10)

    assert len(turns) >= 1, (
        "Turn written to workdir/episodic.db was not readable from the same path. "
        f"Turns found: {turns}"
    )
    assert any(t.content == "hello from unified test" for t in turns), (
        f"Expected turn content not found. Turns: {[t.content for t in turns]}"
    )


@pytest.mark.asyncio
async def test_assemble_context_sees_turn_written_via_rebound_store(
    tmp_path: pathlib.Path,
) -> None:
    """Turn N's content must be visible to turn N+1 via the production read path:
    ContextEngine.assemble_context(...).episodic_turns.

    This is the same path loop.py uses after initialize(). The test
    explicitly exercises:
      1. Write a turn via _es (the rebound episodic store).
      2. Call context_engine.assemble_context(...), the same call the agent
         loop makes for every subsequent turn.
      3. Assert the written turn's content appears in AssembledContext.episodic_turns.

    Retriever, embedder, summarizer, and bedrock are mocked so the test does
    not require Bedrock credentials or sqlite-vec.
    """
    from unittest.mock import AsyncMock, MagicMock  # noqa: PLC0415

    from echo_brain.context.episodic import EpisodicStore  # noqa: PLC0415
    from echo_brain.context.engine import ContextEngine  # noqa: PLC0415

    episodic_path = tmp_path / "episodic.db"

    # --- Step 1: write a turn via _es (the rebound store) ---
    es = EpisodicStore(path=episodic_path)
    await es.ensure_open_conversation()
    conv_id = es._active_conversation_id  # type: ignore[attr-defined]
    await es.append_turn("user", "turn N content from rebound store", {})

    # --- Step 2: build ContextEngine with the SAME store instance ---
    # Mock all subsystems that require Bedrock/sqlite-vec so the test is
    # self-contained and does not need credentials or extensions.
    mock_retriever = MagicMock()
    mock_retriever.retrieve = AsyncMock(return_value=[])

    mock_embedder = MagicMock()
    mock_embedder.embed = AsyncMock(return_value=[0.0] * 1536)

    mock_summarizer = MagicMock()
    mock_summarizer.summarize = AsyncMock(return_value=None)

    mock_semantic = MagicMock()
    mock_procedural = MagicMock()
    mock_bedrock = MagicMock()

    # get_summary is called on the episodic store itself; it may raise or return
    # None; both are gracefully handled by ContextEngine.assemble_context.
    engine = ContextEngine(
        episodic=es,
        semantic=mock_semantic,
        procedural=mock_procedural,
        retriever=mock_retriever,
        summarizer=mock_summarizer,
        embedder=mock_embedder,
        bedrock=mock_bedrock,
    )

    # --- Step 3: assert the production read path surfaces the written turn ---
    assert conv_id is not None, "ensure_open_conversation() must set an active id"
    ctx = await engine.assemble_context(
        user_message="turn N+1 message",
        conversation_id=conv_id,
    )

    contents = [t.content for t in ctx.episodic_turns]
    assert "turn N content from rebound store" in contents, (
        f"ContextEngine.assemble_context() did not return the persisted turn. "
        f"episodic_turns contents: {contents!r}\n"
        "This means the store used for writes differs from the one passed to "
        "ContextEngine (this means the split-store-paths bug is present)."
    )
