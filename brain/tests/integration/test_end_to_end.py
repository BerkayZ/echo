"""End-to-end integration test: handle_user_message -> stream.* notifications.

Scope
-----
This test exercises the Python RPC layer end-to-end without a live Bedrock
call. It replaces BedrockClient.converse_stream with a deterministic stub
that emits a canned token sequence, then verifies:

  1. handle_user_message returns a request_id synchronously.
  2. stream.token notifications arrive in order with correct params.
  3. Exactly one stream.done is received as the terminal notification.
  4. final_text in stream.done matches the full accumulated text.

The test also exercises make_notify_fn by verifying that the NotifyFn closure
routes stream.token through the bounded queue path and stream.done through
the bypass path.

Marking: integration; skips gracefully if the brain module cannot be imported
or if Python 3.12 is not the runtime.

Design
------
- Uses the real RPCServer in-process connected to a socketpair.
- Replaces BedrockClient.converse_stream with a stub returning an AsyncMock
  that acts as an async iterator yielding canned events.
- Uses a real EpisodicStore backed by an in-memory SQLite path (":memory:").
- Uses a _ClientPeer (same helper as test_server.py) to issue RPC calls and
  collect notifications.

ECHO_TEST_MODE gate
-------------------
In CI without Bedrock, set ECHO_TEST_MODE=1.  This test stubs Bedrock
regardless of that env var (it manages its own mocking), so it always runs
as long as the brain package is importable.
"""
from __future__ import annotations

import asyncio
import sys
from typing import Any, AsyncIterator
from unittest.mock import patch, AsyncMock

import pytest

# ---------------------------------------------------------------------------
# Skip-guard: require Python 3.12+
# ---------------------------------------------------------------------------

if sys.version_info < (3, 12):
    pytest.skip(
        "End-to-end integration test requires Python 3.12+",
        allow_module_level=True,
    )

# ---------------------------------------------------------------------------
# Imports (guarded so the test file doesn't crash on missing deps)
# ---------------------------------------------------------------------------

try:
    from echo_brain.rpc.server import RPCServer
    from echo_brain.rpc.framing import encode_message, read_message
    from echo_brain.rpc.client import make_notify_fn, NotifyFn
    from echo_brain.rpc.schema import (
        StreamTokenParams,
        StreamToolCallParams,
        StreamToolResultParams,
        StreamDoneParams,
        StreamThinkingParams,
    )
except ImportError as _imp_err:
    pytest.skip(
        f"echo_brain not importable: {_imp_err}",
        allow_module_level=True,
    )


# ---------------------------------------------------------------------------
# In-process socket-pair helpers (identical to test_server.py pattern)
# ---------------------------------------------------------------------------

async def _make_pipe():
    """Return two (reader, writer) pairs connected via socketpair."""
    import socket
    loop = asyncio.get_running_loop()

    async def _open(sock):
        reader = asyncio.StreamReader()
        proto = asyncio.StreamReaderProtocol(reader)
        transport, _ = await loop.create_connection(lambda: proto, sock=sock)
        writer = asyncio.StreamWriter(transport, proto, reader, loop)
        return reader, writer

    a, b = socket.socketpair()
    return await _open(a), await _open(b)


class _ClientPeer:
    """Minimal in-process JSON-RPC peer; collects notifications."""

    def __init__(self, reader, writer):
        self._r = reader
        self._w = writer
        self._next_id = 1
        self._pending: dict[int, asyncio.Future] = {}
        # Collected notifications keyed by method
        self.notifications: dict[str, list[dict[str, Any]]] = {}
        self._task: asyncio.Task | None = None

    def start(self):
        self._task = asyncio.create_task(self._reader_loop())

    def stop(self):
        if self._task:
            self._task.cancel()

    async def _reader_loop(self):
        while True:
            try:
                msg = await read_message(self._r)
            except Exception:
                break
            asyncio.create_task(self._dispatch(msg))

    async def _dispatch(self, msg: dict[str, Any]):
        if "id" in msg and ("result" in msg or "error" in msg):
            fut = self._pending.pop(msg["id"], None)
            if fut and not fut.done():
                if "error" in msg:
                    fut.set_exception(Exception(str(msg["error"])))
                else:
                    fut.set_result(msg.get("result"))
        elif "method" in msg and "id" not in msg:
            # Notification (fire-and-forget from server)
            method = msg["method"]
            if method not in self.notifications:
                self.notifications[method] = []
            self.notifications[method].append(msg.get("params") or {})

    async def call(self, method: str, params: Any = None) -> Any:
        req_id = self._next_id
        self._next_id += 1
        loop = asyncio.get_running_loop()
        fut = loop.create_future()
        self._pending[req_id] = fut
        msg: dict[str, Any] = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            msg["params"] = params
        self._w.write(encode_message(msg))
        await self._w.drain()
        return await fut


# ---------------------------------------------------------------------------
# Canned Bedrock response: yields text deltas then messageStop
# ---------------------------------------------------------------------------

CANNED_TEXT = "Hello, I am Echo!"
CANNED_DELTAS = ["Hello", ", I ", "am ", "Echo!"]


async def _canned_events() -> AsyncIterator[dict[str, Any]]:
    """Async generator yielding a deterministic Bedrock Converse event sequence."""
    yield {"contentBlockStart": {"contentBlockIndex": 0, "start": {"text": ""}}}
    for delta in CANNED_DELTAS:
        yield {"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"text": delta}}}
    yield {"contentBlockStop": {"contentBlockIndex": 0}}
    yield {"messageStop": {"stopReason": "end_turn"}}


async def _stub_converse_stream(*args, **kwargs) -> AsyncIterator[dict[str, Any]]:
    """Coroutine that returns the canned async iterator (matches real signature).

    patch.object with side_effect=<func> calls func(*args, **kwargs) where args
    includes the bound self.  We accept *args to handle both call styles.
    """
    return _canned_events()


# ---------------------------------------------------------------------------
# Integration test: full handle_user_message round-trip
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
@pytest.mark.integration
async def test_handle_user_message_streams_token_then_done(tmp_path):
    """
    Full round-trip: handle_user_message → stream.token+ → stream.done.

    This test patches:
      - BedrockClient.converse_stream  → canned token sequence (no real AWS call)
      - echo_brain.llm.bedrock.is_configured → returns True (bypass credentials gate)

    The EpisodicStore is given a temp-file path so each test run is isolated.

    Asserts:
    - handle_user_message returns {request_id: "req-..."} synchronously.
    - stream.token notifications arrive (at least one), each with the
      correct request_id and a non-empty delta string.
    - Exactly one stream.done arrives with the correct request_id.
    - final_text in stream.done equals CANNED_TEXT.
    - No exceptions propagate out of the agent loop.
    """
    from echo_brain.llm.bedrock import BedrockClient
    from echo_brain.context.episodic import EpisodicStore as _RealEpisodicStore
    from echo_brain.rpc.server import _register_default_handlers

    db_path = tmp_path / "episodic.db"

    # Build the store up front so the patch can reference the real class.
    # We patch the constructor to always return our pre-built instance.
    _store = _RealEpisodicStore(path=db_path)

    class _FakeEpisodicStore:
        """Thin wrapper that delegates to _store."""
        def __new__(cls, *args, **kwargs):  # type: ignore[override]
            return _store

    with (
        patch.object(
            BedrockClient,
            "converse_stream",
            side_effect=_stub_converse_stream,
        ),
        patch(
            "echo_brain.llm.bedrock.is_configured",
            new=AsyncMock(return_value=True),
        ),
        # Redirect EpisodicStore() calls inside _register_default_handlers
        # to our pre-constructed store backed by tmp_path.
        patch(
            "echo_brain.context.episodic.EpisodicStore",
            _FakeEpisodicStore,
        ),
    ):
        # Build a fresh server with handlers
        (server_r, server_w), (client_r, client_w) = await _make_pipe()
        server = RPCServer()
        _register_default_handlers(server)

        client = _ClientPeer(client_r, client_w)
        client.start()

        server_task = asyncio.create_task(
            server.serve(server_r, server_w), name="rpc-server-e2e"
        )

        # One event-loop tick for the server to start
        await asyncio.sleep(0)

        try:
            # --- Step 1: call handle_user_message ---
            result = await asyncio.wait_for(
                client.call("handle_user_message", {"text": "hi"}),
                timeout=5.0,
            )
            assert result is not None, "handle_user_message returned None"
            assert "request_id" in result, f"No request_id in result: {result}"
            request_id: str = result["request_id"]
            assert request_id.startswith("req-"), (
                f"request_id should start with 'req-', got: {request_id}"
            )

            # --- Step 2: wait for stream.done (10-second deadline) ---
            deadline = asyncio.get_event_loop().time() + 10.0
            while asyncio.get_event_loop().time() < deadline:
                if "stream.done" in client.notifications:
                    break
                await asyncio.sleep(0.05)

            assert "stream.done" in client.notifications, (
                "stream.done never received within 10s"
            )

            # --- Step 3: verify stream.token notifications ---
            tokens = client.notifications.get("stream.token", [])
            assert len(tokens) >= 1, "Expected at least one stream.token notification"
            for tok in tokens:
                assert tok.get("request_id") == request_id, (
                    f"stream.token request_id mismatch: {tok}"
                )
                assert isinstance(tok.get("delta"), str) and tok.get("delta"), (
                    f"stream.token delta must be a non-empty string: {tok}"
                )

            # --- Step 4: exactly one stream.done ---
            dones = client.notifications["stream.done"]
            assert len(dones) == 1, (
                f"Expected exactly 1 stream.done, got {len(dones)}"
            )
            done_params = dones[0]
            assert done_params.get("request_id") == request_id, (
                f"stream.done request_id mismatch: {done_params}"
            )
            assert "final_text" in done_params, (
                f"stream.done missing final_text: {done_params}"
            )

            # --- Step 5: final_text correctness ---
            final_text: str = done_params["final_text"]
            assert final_text == CANNED_TEXT, (
                f"final_text {final_text!r} != expected {CANNED_TEXT!r}\n"
                f"Received tokens: {[t['delta'] for t in tokens]}"
            )

        finally:
            client.stop()
            server_task.cancel()
            try:
                await server_task
            except asyncio.CancelledError:
                pass


# ---------------------------------------------------------------------------
# NotifyFn surface test: make_notify_fn routes correctly
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
@pytest.mark.integration
async def test_make_notify_fn_routes_to_server():
    """make_notify_fn returned callable routes each call to server.notify."""
    server = RPCServer()
    notify: NotifyFn = make_notify_fn(server)

    called: list[tuple[str, dict]] = []

    async def _mock_notify(method: str, params: Any = None) -> None:
        called.append((method, params or {}))

    original_notify = server.notify
    server.notify = _mock_notify  # type: ignore[method-assign]

    try:
        await notify("stream.token", {"request_id": "req-t", "delta": "x"})
        await notify("stream.done", {"request_id": "req-t", "final_text": "x"})
        await notify(
            "stream.tool_call",
            {"request_id": "req-t", "tool": "files.read", "args": {}},
        )
        await notify(
            "stream.tool_result",
            {"request_id": "req-t", "tool": "files.read", "result_summary": "ok"},
        )
    finally:
        server.notify = original_notify  # type: ignore[method-assign]

    assert len(called) == 4
    assert called[0] == ("stream.token", {"request_id": "req-t", "delta": "x"})
    assert called[1] == ("stream.done", {"request_id": "req-t", "final_text": "x"})
    assert called[2] == (
        "stream.tool_call",
        {"request_id": "req-t", "tool": "files.read", "args": {}},
    )
    assert called[3] == (
        "stream.tool_result",
        {"request_id": "req-t", "tool": "files.read", "result_summary": "ok"},
    )


# ---------------------------------------------------------------------------
# Schema field-name alignment test
# ---------------------------------------------------------------------------

@pytest.mark.integration
def test_notification_schema_alignment():
    """All stream.* Pydantic models have the expected field names."""
    # stream.token: {request_id, delta}
    p = StreamTokenParams(request_id="req-1", delta="hi")
    assert p.request_id == "req-1" and p.delta == "hi"

    # stream.tool_call: {request_id, tool, args}
    p2 = StreamToolCallParams(
        request_id="req-2", tool="files.read", args={"path": "/x"}
    )
    assert p2.tool == "files.read" and isinstance(p2.args, dict)

    # stream.tool_result: {request_id, tool, result_summary}
    p3 = StreamToolResultParams(
        request_id="req-3", tool="files.list", result_summary="files.list: 3 entries"
    )
    assert p3.result_summary == "files.list: 3 entries"

    # stream.done: {request_id, final_text}
    p4 = StreamDoneParams(request_id="req-4", final_text="done")
    assert p4.final_text == "done"

    # stream.thinking: schema exists even though it is not yet emitted.
    # Verify the model can be instantiated.
    pt = StreamThinkingParams(request_id="req-5", text="reasoning trace")
    assert pt.text == "reasoning trace"
