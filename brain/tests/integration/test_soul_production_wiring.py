"""Integration tests for production handle_user_message wiring of phase=4,
soul_manager, and context_engine.

These tests exercise the production path (handle_user_message → _turn_task →
run_turn) via the RPC server, NOT run_turn directly.

Scope
-----
test_handle_user_message_includes_soul_in_system_prompt
  - Drives handle_user_message through the RPC server with a mock Bedrock that
    records the system prompt passed to converse_stream.
  - After initialize(workdir=...) is called, asserts the system prompt contains
    the rendered soul block (Operating Principles header present).

test_handle_user_message_soul_edit_tool_bumps_version
  - Drives handle_user_message with a mock Bedrock that emits a soul.edit
    tool call (append_item on known_preferences), then a plain text response.
  - Asserts soul.md on disk was updated (version bumped to v2) and the new
    preference is present in the file. Also asserts soul.changed emitted.

Both tests call handle_user_message and wait for stream.done - they NEVER call
run_turn directly.
"""
from __future__ import annotations

import asyncio
import json
import sys
from typing import Any, AsyncIterator
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

if sys.version_info < (3, 12):
    pytest.skip(
        "Integration test requires Python 3.12+",
        allow_module_level=True,
    )

try:
    from echo_brain.rpc.server import RPCServer, _register_default_handlers
    from echo_brain.rpc.framing import encode_message, read_message
    from echo_brain.soul.loader import parse_soul
except ImportError as _imp_err:
    pytest.skip(
        f"echo_brain not importable: {_imp_err}",
        allow_module_level=True,
    )


# ---------------------------------------------------------------------------
# In-process socket-pair helper (same pattern as test_end_to_end.py)
# ---------------------------------------------------------------------------


async def _make_pipe() -> tuple[tuple[Any, Any], tuple[Any, Any]]:
    import socket
    loop = asyncio.get_running_loop()

    async def _open(sock: Any) -> tuple[Any, Any]:
        reader = asyncio.StreamReader()
        proto = asyncio.StreamReaderProtocol(reader)
        transport, _ = await loop.create_connection(lambda: proto, sock=sock)
        writer = asyncio.StreamWriter(transport, proto, reader, loop)
        return reader, writer

    a, b = socket.socketpair()
    return await _open(a), await _open(b)


class _ClientPeer:
    """Minimal in-process JSON-RPC peer; collects notifications."""

    def __init__(self, reader: Any, writer: Any) -> None:
        self._r = reader
        self._w = writer
        self._next_id = 1
        self._pending: dict[int, asyncio.Future[Any]] = {}
        self.notifications: dict[str, list[dict[str, Any]]] = {}
        self._task: asyncio.Task[None] | None = None

    def start(self) -> None:
        self._task = asyncio.create_task(self._reader_loop())

    def stop(self) -> None:
        if self._task:
            self._task.cancel()

    async def _reader_loop(self) -> None:
        while True:
            try:
                msg = await read_message(self._r)
            except Exception:
                break
            asyncio.create_task(self._dispatch(msg))

    async def _dispatch(self, msg: dict[str, Any]) -> None:
        if "id" in msg and ("result" in msg or "error" in msg):
            fut = self._pending.pop(msg["id"], None)
            if fut and not fut.done():
                if "error" in msg:
                    fut.set_exception(Exception(str(msg["error"])))
                else:
                    fut.set_result(msg.get("result"))
        elif "method" in msg and "id" not in msg:
            method = msg["method"]
            if method not in self.notifications:
                self.notifications[method] = []
            self.notifications[method].append(msg.get("params") or {})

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
        return await fut


# ---------------------------------------------------------------------------
# Helpers: canned Bedrock responses
# ---------------------------------------------------------------------------


async def _text_only_events(text: str = "Hi there!") -> AsyncIterator[dict[str, Any]]:
    """Yield a simple text-only Bedrock response."""
    yield {"contentBlockStart": {"contentBlockIndex": 0, "start": {"text": ""}}}
    yield {"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"text": text}}}
    yield {"contentBlockStop": {"contentBlockIndex": 0}}
    yield {"messageStop": {"stopReason": "end_turn"}}


async def _soul_edit_call_events() -> AsyncIterator[dict[str, Any]]:
    """Yield: toolUse(soul.edit append_item) → messageStop(tool_use)."""
    soul_edit_input = json.dumps({
        "section": "known_preferences",
        "operation": "append_item",
        "content": "Prefers concise bullet-point answers",
        "reason": "User stated preference explicitly",
    })
    yield {"contentBlockStart": {
        "contentBlockIndex": 0,
        "start": {"toolUse": {"toolUseId": "tool-soul-1", "name": "soul.edit"}},
    }}
    yield {"contentBlockDelta": {
        "contentBlockIndex": 0,
        "delta": {"toolUse": {"input": soul_edit_input}},
    }}
    yield {"contentBlockStop": {"contentBlockIndex": 0}}
    yield {"messageStop": {"stopReason": "tool_use"}}


async def _after_tool_text_events() -> AsyncIterator[dict[str, Any]]:
    """Second Bedrock call: plain text after the tool result is fed back."""
    yield {"contentBlockStart": {"contentBlockIndex": 0, "start": {"text": ""}}}
    yield {"contentBlockDelta": {
        "contentBlockIndex": 0,
        "delta": {"text": "Noted your preference!"},
    }}
    yield {"contentBlockStop": {"contentBlockIndex": 0}}
    yield {"messageStop": {"stopReason": "end_turn"}}


# ---------------------------------------------------------------------------
# Helper: wait for stream.done
# ---------------------------------------------------------------------------


async def _wait_for_done(client: _ClientPeer, timeout: float = 15.0) -> None:
    deadline = asyncio.get_event_loop().time() + timeout
    while asyncio.get_event_loop().time() < deadline:
        if "stream.done" in client.notifications:
            return
        await asyncio.sleep(0.05)
    pytest.fail("stream.done never received within timeout")


# ---------------------------------------------------------------------------
# Shared server-setup helper
# ---------------------------------------------------------------------------


async def _build_server_and_client(
    tmp_path: Any,
    converse_side_effect: Any,
) -> tuple[RPCServer, _ClientPeer, asyncio.Task[None]]:
    """Build a wired-up RPC server + client peer backed by tmp_path.

    Returns (server, client, server_task).  Caller is responsible for teardown.
    """
    from echo_brain.llm.bedrock import BedrockClient
    from echo_brain.context.episodic import EpisodicStore

    # Use a real EpisodicStore backed by tmp_path so the turn loop works.
    real_es = EpisodicStore(path=tmp_path / "episodic.db")

    # Patch BedrockClient.converse_stream + is_configured
    with (
        patch.object(
            BedrockClient,
            "converse_stream",
            side_effect=converse_side_effect,
        ),
        patch(
            "echo_brain.llm.bedrock.is_configured",
            new=AsyncMock(return_value=True),
        ),
        # Redirect EpisodicStore() in _register_default_handlers to our real store.
        patch(
            "echo_brain.rpc.server.EpisodicStore",
            return_value=real_es,
        ),
    ):
        (server_r, server_w), (client_r, client_w) = await _make_pipe()
        server = RPCServer()
        _register_default_handlers(server)

        client = _ClientPeer(client_r, client_w)
        client.start()
        server_task = asyncio.create_task(
            server.serve(server_r, server_w), name="rpc-server-f1-test"
        )
        await asyncio.sleep(0)
        return server, client, server_task


# ---------------------------------------------------------------------------
# Test 1: soul block appears in system prompt
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
@pytest.mark.integration
async def test_handle_user_message_includes_soul_in_system_prompt(
    tmp_path: Any,
) -> None:
    """Production handle_user_message injects soul block into system prompt.

    Goes through handle_user_message via the RPC server (NOT run_turn directly).
    The mock Bedrock records the system prompt; we assert it contains the
    Operating Principles header from render_soul_for_prompt().
    """
    from echo_brain.llm.bedrock import BedrockClient
    from echo_brain.context.episodic import EpisodicStore

    recorded_system: list[str] = []

    async def _recording_stub(
        messages: Any,
        system: Any = None,
        tools: Any = None,
        model_id: Any = None,
    ) -> AsyncIterator[dict[str, Any]]:
        # patch.object replaces the method; side_effect is called WITHOUT self.
        actual_system = system if system is not None else []
        for block in actual_system:
            if isinstance(block, dict) and "text" in block:
                recorded_system.append(block["text"])
        return _text_only_events()

    real_es = EpisodicStore(path=tmp_path / "episodic.db")

    with (
        patch.object(BedrockClient, "converse_stream", side_effect=_recording_stub),
        patch("echo_brain.llm.bedrock.is_configured", new=AsyncMock(return_value=True)),
        patch("echo_brain.context.episodic.EpisodicStore", return_value=real_es),
    ):
        (server_r, server_w), (client_r, client_w) = await _make_pipe()
        server = RPCServer()
        _register_default_handlers(server)

        client = _ClientPeer(client_r, client_w)
        client.start()
        server_task = asyncio.create_task(
            server.serve(server_r, server_w), name="server-soul-prompt-test"
        )
        await asyncio.sleep(0)

        try:
            # initialize builds soul_manager + context_engine
            init_result = await asyncio.wait_for(
                client.call("initialize", {"workdir": str(tmp_path)}),
                timeout=10.0,
            )
            assert init_result is not None
            assert init_result.get("soul_version", 0) >= 1, (
                f"Soul not loaded during initialize: {init_result}"
            )

            # send a user message through the RPC server
            result = await asyncio.wait_for(
                client.call("handle_user_message", {"text": "Hello Echo"}),
                timeout=10.0,
            )
            assert "request_id" in result

            await _wait_for_done(client, timeout=15.0)

        finally:
            client.stop()
            server_task.cancel()
            try:
                await server_task
            except asyncio.CancelledError:
                pass

    # Verify soul block present in system prompt
    assert recorded_system, "converse_stream was never called - turn did not execute"
    full_prompt = "\n".join(recorded_system)

    assert "Operating Principles" in full_prompt, (
        "Soul block NOT found in system prompt.\n"
        f"System prompt (first 600 chars): {full_prompt[:600]!r}"
    )
    assert "Echo" in full_prompt, (
        f"Identity section not in system prompt: {full_prompt[:300]!r}"
    )


# ---------------------------------------------------------------------------
# Test 2: soul.edit tool use bumps soul.md to v2
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
@pytest.mark.integration
async def test_handle_user_message_soul_edit_bumps_version(
    tmp_path: Any,
) -> None:
    """soul.edit tool use via handle_user_message bumps soul.md to v2.

    Goes through handle_user_message via the RPC server (NOT run_turn directly).
    Mock Bedrock first emits a soul.edit toolUse (append_item), then on the
    second call (after the tool result is fed back) emits a plain text response.

    Asserts:
    - soul.md on disk has version == 2.
    - The new preference text appears in the file.
    - soul.changed notification was emitted.
    """
    from echo_brain.llm.bedrock import BedrockClient
    from echo_brain.context.episodic import EpisodicStore

    call_count: list[int] = [0]

    async def _alternating_stub(*args: Any, **kwargs: Any) -> AsyncIterator[dict[str, Any]]:
        call_count[0] += 1
        if call_count[0] == 1:
            return _soul_edit_call_events()
        return _after_tool_text_events()

    real_es = EpisodicStore(path=tmp_path / "episodic.db")

    with (
        patch.object(BedrockClient, "converse_stream", side_effect=_alternating_stub),
        patch("echo_brain.llm.bedrock.is_configured", new=AsyncMock(return_value=True)),
        patch("echo_brain.context.episodic.EpisodicStore", return_value=real_es),
    ):
        (server_r, server_w), (client_r, client_w) = await _make_pipe()
        server = RPCServer()
        _register_default_handlers(server)

        client = _ClientPeer(client_r, client_w)
        client.start()
        server_task = asyncio.create_task(
            server.serve(server_r, server_w), name="server-soul-edit-test"
        )
        await asyncio.sleep(0)

        try:
            init_result = await asyncio.wait_for(
                client.call("initialize", {"workdir": str(tmp_path)}),
                timeout=10.0,
            )
            assert init_result.get("soul_version", 0) >= 1, (
                f"Soul not loaded: {init_result}"
            )

            result = await asyncio.wait_for(
                client.call(
                    "handle_user_message",
                    {"text": "Please always give me concise bullet-point answers"},
                ),
                timeout=10.0,
            )
            assert "request_id" in result

            await _wait_for_done(client, timeout=20.0)

        finally:
            client.stop()
            server_task.cancel()
            try:
                await server_task
            except asyncio.CancelledError:
                pass

    # Verify soul.md was updated
    soul_path = tmp_path / "soul.md"
    assert soul_path.exists(), "soul.md does not exist"
    soul_text = soul_path.read_text(encoding="utf-8")
    updated_soul = parse_soul(soul_text)

    assert updated_soul.frontmatter.version == 2, (
        f"soul.md was NOT bumped to v2 (version={updated_soul.frontmatter.version}). "
        f"soul.md:\n{soul_text[:500]}"
    )
    assert "concise bullet-point" in soul_text, (
        "Appended preference not found in soul.md. "
        f"Known Preferences: {updated_soul.known_preferences!r}"
    )

    # soul.changed must be emitted
    soul_changed = client.notifications.get("soul.changed", [])
    assert len(soul_changed) >= 1, (
        "soul.changed NOT emitted. "
        "The notify callable must be threaded through handle_soul_edit."
    )
    assert soul_changed[0].get("version") == 2, (
        f"soul.changed version mismatch: {soul_changed[0]}"
    )


# ---------------------------------------------------------------------------
# Test 3: soul.audit turn_id propagation
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
@pytest.mark.integration
async def test_soul_edit_audit_carries_turn_id(
    tmp_path: Any,
) -> None:
    """soul.audit payload carries the originating turn's request_id.

    The soul.audit notification payload must contain a non-empty turn_id that
    matches the request_id returned by handle_user_message.
    """
    from echo_brain.llm.bedrock import BedrockClient
    from echo_brain.context.episodic import EpisodicStore

    call_count: list[int] = [0]

    async def _alternating_stub(*args: Any, **kwargs: Any) -> AsyncIterator[dict[str, Any]]:
        call_count[0] += 1
        if call_count[0] == 1:
            return _soul_edit_call_events()
        return _after_tool_text_events()

    real_es = EpisodicStore(path=tmp_path / "episodic.db")

    with (
        patch.object(BedrockClient, "converse_stream", side_effect=_alternating_stub),
        patch("echo_brain.llm.bedrock.is_configured", new=AsyncMock(return_value=True)),
        patch("echo_brain.context.episodic.EpisodicStore", return_value=real_es),
    ):
        (server_r, server_w), (client_r, client_w) = await _make_pipe()
        server = RPCServer()
        _register_default_handlers(server)

        client = _ClientPeer(client_r, client_w)
        client.start()
        server_task = asyncio.create_task(
            server.serve(server_r, server_w), name="server-soul-audit-turn-id-test"
        )
        await asyncio.sleep(0)

        try:
            init_result = await asyncio.wait_for(
                client.call("initialize", {"workdir": str(tmp_path)}),
                timeout=10.0,
            )
            assert init_result.get("soul_version", 0) >= 1, (
                f"Soul not loaded: {init_result}"
            )

            result = await asyncio.wait_for(
                client.call(
                    "handle_user_message",
                    {"text": "Please always give me concise bullet-point answers"},
                ),
                timeout=10.0,
            )
            assert "request_id" in result
            expected_request_id: str = result["request_id"]

            await _wait_for_done(client, timeout=20.0)

        finally:
            client.stop()
            server_task.cancel()
            try:
                await server_task
            except asyncio.CancelledError:
                pass

    # soul.audit must be emitted with a non-empty turn_id
    soul_audits = client.notifications.get("soul.audit", [])
    assert soul_audits, (
        "soul.audit NOT emitted - the edit pipeline did not fire or notify is not wired."
    )

    # Find the success audit for our soul.edit
    success_audits = [a for a in soul_audits if a.get("outcome") == "success"]
    assert success_audits, (
        f"No soul.audit with outcome='success' found. All audits: {soul_audits}"
    )

    audit = success_audits[0]
    actual_turn_id: str = audit.get("turn_id", "")
    assert actual_turn_id != "", (
        "soul.audit turn_id is empty string - turn_id was NOT propagated into handle_soul_edit."
    )
    assert actual_turn_id == expected_request_id, (
        f"soul.audit turn_id={actual_turn_id!r} does not match "
        f"request_id={expected_request_id!r}."
    )
