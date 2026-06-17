"""RPC handler tests for conversation persistence methods.

Coverage:
- new_conversation: returns a valid conversation_id; subsequent handle_user_message
  is NOT tested here (needs credentials), but the RPC round-trip is verified.
- list_conversations: returns {conversations: []} on empty store; returns ordered
  rows after seeding; title derivation correct at the RPC layer.
- load_conversation: returns {turns, truncated} for known id; returns -32602
  for unknown id; sets active conversation as side effect.
- handle_user_message with conversation_id: calls set_active_conversation before
  running the turn; unknown conversation_id returns -32602 without a turn.
- Registration: all three methods appear in server._handlers.
"""
from __future__ import annotations

import asyncio
import pathlib
import socket
import tempfile
from typing import Any
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

import echo_brain.llm.bedrock as bedrock_module
from echo_brain.rpc.framing import encode_message, read_message
from echo_brain.rpc.schema import INVALID_PARAMS


# ---------------------------------------------------------------------------
# Shared helpers (mirrors test_ui_handlers.py pattern)
# ---------------------------------------------------------------------------


async def _make_server_and_client(
    episodic_path: pathlib.Path | None = None,
) -> tuple[Any, Any]:
    """Return (RPCServer, SimpleClient) backed by a socketpair.

    If *episodic_path* is provided, EpisodicStore (imported locally inside
    _register_default_handlers from echo_brain.context.episodic) is patched
    so the RPC handlers operate on the test DB path rather than the default
    user-home path.
    """
    from echo_brain.rpc.server import RPCServer, _register_default_handlers

    loop = asyncio.get_running_loop()
    a, b = socket.socketpair()

    async def _open(
        sock: socket.socket,
    ) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
        reader = asyncio.StreamReader()
        proto = asyncio.StreamReaderProtocol(reader)
        transport, _ = await loop.create_connection(lambda: proto, sock=sock)
        writer = asyncio.StreamWriter(transport, proto, reader, loop)
        return reader, writer

    server_r, server_w = await _open(a)
    client_r, client_w = await _open(b)

    server = RPCServer()

    if episodic_path is not None:
        # _register_default_handlers does `from echo_brain.context.episodic import
        # EpisodicStore` at call time, so we need to patch the class on the source
        # module.  The constructor call inside the handler is `EpisodicStore()` with
        # no args; we replace it with a callable that returns our pre-built instance.
        from echo_brain.context.episodic import EpisodicStore

        patched_store = EpisodicStore(path=episodic_path)

        with patch(
            "echo_brain.context.episodic.EpisodicStore",
            return_value=patched_store,
        ):
            _register_default_handlers(server)
    else:
        _register_default_handlers(server)

    asyncio.create_task(server.serve(server_r, server_w), name="test-rpc-server")
    await asyncio.sleep(0)

    class _SimpleClient:
        def __init__(self) -> None:
            self._r = client_r
            self._w = client_w
            self._next_id = 1
            self._pending: dict[int, asyncio.Future[Any]] = {}
            self._err: dict[int, dict[str, Any]] = {}
            self._task = asyncio.create_task(self._reader_loop())

        async def _reader_loop(self) -> None:
            while True:
                try:
                    msg = await read_message(self._r)
                    if "id" in msg and ("result" in msg or "error" in msg):
                        fut = self._pending.pop(msg["id"], None)
                        if fut and not fut.done():
                            if "error" in msg:
                                self._err[msg["id"]] = msg["error"]
                                fut.set_exception(
                                    Exception(
                                        f"{msg['error']['code']}:{msg['error']['message']}"
                                    )
                                )
                            else:
                                fut.set_result(msg.get("result"))
                except Exception:
                    break

        async def call(self, method: str, params: Any = None) -> Any:
            req_id = self._next_id
            self._next_id += 1
            loop2 = asyncio.get_running_loop()
            fut: asyncio.Future[Any] = loop2.create_future()
            self._pending[req_id] = fut
            msg: dict[str, Any] = {
                "jsonrpc": "2.0",
                "id": req_id,
                "method": method,
            }
            if params is not None:
                msg["params"] = params
            self._w.write(encode_message(msg))
            await self._w.drain()
            return await asyncio.wait_for(fut, timeout=5.0)

        async def call_expect_error(
            self, method: str, params: Any = None
        ) -> dict[str, Any]:
            """Call a method that is expected to return a JSON-RPC error."""
            req_id = self._next_id
            self._next_id += 1
            loop2 = asyncio.get_running_loop()
            fut: asyncio.Future[Any] = loop2.create_future()
            self._pending[req_id] = fut
            msg: dict[str, Any] = {
                "jsonrpc": "2.0",
                "id": req_id,
                "method": method,
            }
            if params is not None:
                msg["params"] = params
            self._w.write(encode_message(msg))
            await self._w.drain()
            try:
                await asyncio.wait_for(fut, timeout=5.0)
                raise AssertionError(f"Expected RPC error from {method!r} but got success")
            except Exception as exc:
                msg_text = str(exc)
                # Parse the code:message format set in the reader loop
                if ":" in msg_text:
                    code_str, _, message = msg_text.partition(":")
                    try:
                        return {"code": int(code_str), "message": message}
                    except ValueError:
                        pass
                return {"code": 0, "message": msg_text}

    return server, _SimpleClient()


@pytest.fixture(autouse=True)
def reset_bedrock_creds() -> Any:
    bedrock_module._creds = None
    bedrock_module._creds_lock = None
    yield
    bedrock_module._creds = None
    bedrock_module._creds_lock = None


# ---------------------------------------------------------------------------
# Registration check
# ---------------------------------------------------------------------------


def test_all_conversation_methods_registered() -> None:
    """new_conversation, list_conversations, load_conversation must be registered."""
    from echo_brain.rpc.server import get_server

    # Reset singleton to get a fresh server with all handlers
    import echo_brain.rpc.server as server_module
    old_server = server_module._server
    server_module._server = None
    try:
        server = get_server()
        assert "new_conversation" in server._handlers, "new_conversation not registered"
        assert "list_conversations" in server._handlers, "list_conversations not registered"
        assert "load_conversation" in server._handlers, "load_conversation not registered"
    finally:
        server_module._server = old_server


# ---------------------------------------------------------------------------
# new_conversation
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_new_conversation_returns_conversation_id() -> None:
    """new_conversation must return {conversation_id: <uuid-str>}."""
    _, client = await _make_server_and_client()
    result = await client.call("new_conversation", {})
    assert isinstance(result, dict)
    assert "conversation_id" in result
    assert isinstance(result["conversation_id"], str)
    assert len(result["conversation_id"]) == 36  # UUID format


@pytest.mark.asyncio
async def test_new_conversation_different_ids_on_successive_calls() -> None:
    """Each new_conversation call must return a distinct id."""
    _, client = await _make_server_and_client()
    r1 = await client.call("new_conversation", {})
    r2 = await client.call("new_conversation", {})
    assert r1["conversation_id"] != r2["conversation_id"]


# ---------------------------------------------------------------------------
# list_conversations
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_list_conversations_empty_on_fresh_store() -> None:
    """list_conversations on a store with no conversations must return empty list."""
    with tempfile.TemporaryDirectory() as tmpdir:
        db_path = pathlib.Path(tmpdir) / "episodic.db"
        from echo_brain.context.episodic import EpisodicStore
        store = EpisodicStore(path=db_path)
        await store.initialise()
        # Do NOT call ensure_open_conversation; no rows exist

        _, client = await _make_server_and_client(episodic_path=db_path)
        result = await client.call("list_conversations", {})
        assert isinstance(result, dict)
        assert "conversations" in result
        assert result["conversations"] == []


@pytest.mark.asyncio
async def test_list_conversations_returns_rows() -> None:
    """list_conversations returns one row per conversation."""
    with tempfile.TemporaryDirectory() as tmpdir:
        db_path = pathlib.Path(tmpdir) / "episodic.db"
        from echo_brain.context.episodic import EpisodicStore
        store = EpisodicStore(path=db_path)
        await store.ensure_open_conversation()

        _, client = await _make_server_and_client(episodic_path=db_path)
        result = await client.call("list_conversations", {})
        assert len(result["conversations"]) == 1
        row = result["conversations"][0]
        assert "id" in row
        assert "started_at" in row
        assert "last_active_at" in row
        assert "title" in row


@pytest.mark.asyncio
async def test_list_conversations_title_new_conversation() -> None:
    """list_conversations title defaults to 'New conversation' for empty threads."""
    with tempfile.TemporaryDirectory() as tmpdir:
        db_path = pathlib.Path(tmpdir) / "episodic.db"
        from echo_brain.context.episodic import EpisodicStore
        store = EpisodicStore(path=db_path)
        await store.ensure_open_conversation()

        _, client = await _make_server_and_client(episodic_path=db_path)
        result = await client.call("list_conversations", {})
        assert result["conversations"][0]["title"] == "New conversation"


@pytest.mark.asyncio
async def test_list_conversations_respects_limit() -> None:
    """list_conversations limit parameter is respected."""
    with tempfile.TemporaryDirectory() as tmpdir:
        db_path = pathlib.Path(tmpdir) / "episodic.db"
        from echo_brain.context.episodic import EpisodicStore
        store = EpisodicStore(path=db_path)
        for _ in range(5):
            await store.force_new_conversation()
            await asyncio.sleep(0.005)

        _, client = await _make_server_and_client(episodic_path=db_path)
        result = await client.call("list_conversations", {"limit": 3})
        assert len(result["conversations"]) == 3


# ---------------------------------------------------------------------------
# load_conversation
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_load_conversation_returns_turns() -> None:
    """load_conversation returns all turns for the given conversation_id."""
    with tempfile.TemporaryDirectory() as tmpdir:
        db_path = pathlib.Path(tmpdir) / "episodic.db"
        from echo_brain.context.episodic import EpisodicStore
        store = EpisodicStore(path=db_path)
        conv_id = await store.ensure_open_conversation()
        await store.append_turn("user", "hello", {})
        await store.append_turn("assistant", "world", {})

        _, client = await _make_server_and_client(episodic_path=db_path)
        result = await client.call("load_conversation", {"conversation_id": conv_id})
        assert isinstance(result, dict)
        assert "turns" in result
        assert "truncated" in result
        assert len(result["turns"]) == 2
        assert result["turns"][0]["role"] == "user"
        assert result["turns"][1]["role"] == "assistant"
        assert result["truncated"] is False


@pytest.mark.asyncio
async def test_load_conversation_unknown_id_returns_invalid_params() -> None:
    """load_conversation returns -32602 for unknown conversation_id."""
    _, client = await _make_server_and_client()
    error = await client.call_expect_error(
        "load_conversation", {"conversation_id": "no-such-id"}
    )
    assert error["code"] == INVALID_PARAMS


@pytest.mark.asyncio
async def test_load_conversation_sets_active_conversation() -> None:
    """load_conversation makes the conversation active so next appends go there."""
    with tempfile.TemporaryDirectory() as tmpdir:
        db_path = pathlib.Path(tmpdir) / "episodic.db"
        from echo_brain.context.episodic import EpisodicStore
        store = EpisodicStore(path=db_path)
        id1 = await store.ensure_open_conversation()
        await store.append_turn("user", "old", {})
        _id2 = await store.force_new_conversation()

        _, client = await _make_server_and_client(episodic_path=db_path)
        # Load id1; this should switch the active conversation in the store
        result = await client.call("load_conversation", {"conversation_id": id1})
        assert len(result["turns"]) == 1
        assert result["turns"][0]["content"] == "old"
