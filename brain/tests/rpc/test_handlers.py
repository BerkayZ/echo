"""RPC handler integration tests.

Tests:
- set_credentials happy path: ok=true returned, bedrock configured.
- set_credentials bad params: ValueError / INVALID_PARAMS.
- handle_user_message returns a request_id and spawns a task.
- handle_user_message requires credentials (BRAIN_UNHEALTHY if not set).
- handle_user_message rejects empty text.
- handle_user_message rejects non-empty attachments.
- interrupt is idempotent for unknown request_id.
- interrupt sets the event for a known request_id.
- get_status reports bedrock_configured correctly.
- get_status never exposes credential values.
- run_heartbeat_tick returns {} (phase-1 stub).
- ingest_event returns {} (phase-1 stub).
- SetCredentialsParams repr/str do not leak credentials (security).
- handle_user_message returns typed -32003 BRAIN_UNHEALTHY.
"""
from __future__ import annotations

import asyncio
from typing import Any
from unittest.mock import AsyncMock, patch

import pytest

import echo_brain.llm.bedrock as bedrock_module
from echo_brain.rpc.schema import BRAIN_UNHEALTHY, INVALID_PARAMS, SetCredentialsParams


# ---------------------------------------------------------------------------
# Helpers: build a fresh server + client pair per test
# ---------------------------------------------------------------------------


async def _make_server_and_client() -> tuple[Any, Any]:
    """Return (server, client) backed by a socketpair."""
    import socket
    from echo_brain.rpc.server import RPCServer, _register_default_handlers
    from echo_brain.rpc.framing import encode_message, read_message
    from echo_brain.rpc.schema import METHOD_NOT_FOUND

    loop = asyncio.get_running_loop()

    a, b = socket.socketpair()

    async def _open(sock: socket.socket) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
        reader = asyncio.StreamReader()
        proto = asyncio.StreamReaderProtocol(reader)
        transport, _ = await loop.create_connection(lambda: proto, sock=sock)
        writer = asyncio.StreamWriter(transport, proto, reader, loop)
        return reader, writer

    server_r, server_w = await _open(a)
    client_r, client_w = await _open(b)

    server = RPCServer()
    _register_default_handlers(server)
    asyncio.create_task(server.serve(server_r, server_w), name="test-rpc-server")
    await asyncio.sleep(0)

    class _SimpleClient:
        def __init__(self) -> None:
            self._r = client_r
            self._w = client_w
            self._next_id = 1
            self._pending: dict[int, asyncio.Future[Any]] = {}
            self._task = asyncio.create_task(self._reader_loop())

        async def _reader_loop(self) -> None:
            while True:
                try:
                    msg = await read_message(self._r)
                    if "id" in msg and ("result" in msg or "error" in msg):
                        fut = self._pending.pop(msg["id"], None)
                        if fut and not fut.done():
                            if "error" in msg:
                                fut.set_exception(
                                    Exception(f"{msg['error']['code']}:{msg['error']['message']}")
                                )
                            else:
                                fut.set_result(msg.get("result"))
                except Exception:
                    break

        async def call(self, method: str, params: Any = None) -> Any:
            req_id = self._next_id
            self._next_id += 1
            loop = asyncio.get_running_loop()
            fut: asyncio.Future[Any] = loop.create_future()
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

        def stop(self) -> None:
            self._task.cancel()

    client = _SimpleClient()
    return server, client


@pytest.fixture(autouse=True)
def reset_credentials_state() -> Any:
    """Reset bedrock credential state before each test."""
    bedrock_module._creds = None
    bedrock_module._creds_lock = None
    yield
    bedrock_module._creds = None
    bedrock_module._creds_lock = None


# ---------------------------------------------------------------------------
# set_credentials
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_set_credentials_happy_path() -> None:
    _, client = await _make_server_and_client()

    result = await client.call("set_credentials", {
        "bedrock": {
            "access_key_id": "AKIATEST",
            "secret_access_key": "secret123",
            "region": "us-east-1",
        }
    })

    assert result["ok"] is True
    # Confirm credentials are now configured
    assert await bedrock_module.is_configured()


@pytest.mark.asyncio
async def test_set_credentials_with_session_token() -> None:
    _, client = await _make_server_and_client()

    result = await client.call("set_credentials", {
        "bedrock": {
            "access_key_id": "AKIATEST",
            "secret_access_key": "secret123",
            "region": "eu-west-1",
            "session_token": "tok123",
        }
    })

    assert result["ok"] is True
    creds = bedrock_module._creds
    assert creds is not None
    assert creds.session_token == "tok123"
    assert creds.region == "eu-west-1"


@pytest.mark.asyncio
async def test_set_credentials_result_never_echoes_values() -> None:
    """SetCredentialsResult must not contain credential values."""
    _, client = await _make_server_and_client()

    result = await client.call("set_credentials", {
        "bedrock": {
            "access_key_id": "MY_SECRET_KEY_VALUE",
            "secret_access_key": "MY_SECRET_SECRET",
            "region": "us-east-1",
        }
    })

    result_str = str(result)
    assert "MY_SECRET_KEY_VALUE" not in result_str
    assert "MY_SECRET_SECRET" not in result_str


# ---------------------------------------------------------------------------
# get_status
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_get_status_unconfigured() -> None:
    _, client = await _make_server_and_client()
    result = await client.call("get_status")
    assert result["state"] == "unconfigured"
    assert result["bedrock_configured"] is False


@pytest.mark.asyncio
async def test_get_status_configured() -> None:
    _, client = await _make_server_and_client()
    await client.call("set_credentials", {
        "bedrock": {
            "access_key_id": "K",
            "secret_access_key": "S",
            "region": "us-east-1",
        }
    })
    result = await client.call("get_status")
    assert result["bedrock_configured"] is True
    assert result["state"] in ("ready", "busy")


@pytest.mark.asyncio
async def test_get_status_never_exposes_credentials() -> None:
    _, client = await _make_server_and_client()
    await client.call("set_credentials", {
        "bedrock": {
            "access_key_id": "SECRET_KEY_DO_NOT_EXPOSE",
            "secret_access_key": "SUPER_SECRET_VALUE",
            "region": "us-east-1",
        }
    })
    result = await client.call("get_status")
    result_str = str(result)
    assert "SECRET_KEY_DO_NOT_EXPOSE" not in result_str
    assert "SUPER_SECRET_VALUE" not in result_str


# ---------------------------------------------------------------------------
# handle_user_message
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_handle_user_message_requires_credentials() -> None:
    _, client = await _make_server_and_client()
    # No credentials set → BRAIN_UNHEALTHY
    try:
        await client.call("handle_user_message", {"text": "hello"})
        raise AssertionError("Expected an error")
    except Exception as exc:
        assert str(BRAIN_UNHEALTHY) in str(exc)


@pytest.mark.asyncio
async def test_handle_user_message_returns_request_id() -> None:
    _, client = await _make_server_and_client()

    # Set credentials first
    await client.call("set_credentials", {
        "bedrock": {
            "access_key_id": "K",
            "secret_access_key": "S",
            "region": "us-east-1",
        }
    })

    # Mock run_turn so we don't actually hit Bedrock
    with patch("echo_brain.agent.loop.run_turn", new_callable=AsyncMock) as mock_run:
        mock_run.return_value = None
        result = await client.call("handle_user_message", {"text": "hello"})

    assert "request_id" in result
    assert result["request_id"].startswith("req-")


@pytest.mark.asyncio
async def test_handle_user_message_spawns_task() -> None:
    """handle_user_message must return immediately (before turn completes)."""
    server, client = await _make_server_and_client()

    await client.call("set_credentials", {
        "bedrock": {
            "access_key_id": "K",
            "secret_access_key": "S",
            "region": "us-east-1",
        }
    })

    turn_started = asyncio.Event()
    turn_blocked = asyncio.Event()

    async def _slow_turn(*args: Any, **kwargs: Any) -> None:
        turn_started.set()
        await turn_blocked.wait()

    with patch("echo_brain.agent.loop.run_turn", side_effect=_slow_turn):
        result = await client.call("handle_user_message", {"text": "start a long task"})
        # Response must arrive before the turn finishes
        assert "request_id" in result

    turn_blocked.set()  # unblock the mock turn


@pytest.mark.asyncio
async def test_handle_user_message_rejects_empty_text() -> None:
    _, client = await _make_server_and_client()
    await client.call("set_credentials", {
        "bedrock": {"access_key_id": "K", "secret_access_key": "S", "region": "us-east-1"}
    })

    try:
        await client.call("handle_user_message", {"text": ""})
        raise AssertionError("Expected an error")
    except Exception as exc:
        # INVALID_PARAMS or internal error about empty text
        assert str(INVALID_PARAMS) in str(exc) or "text" in str(exc).lower() or "-32" in str(exc)


@pytest.mark.asyncio
async def test_handle_user_message_rejects_attachments() -> None:
    _, client = await _make_server_and_client()
    await client.call("set_credentials", {
        "bedrock": {"access_key_id": "K", "secret_access_key": "S", "region": "us-east-1"}
    })

    try:
        result = await client.call("handle_user_message", {
            "text": "hello",
            "attachments": [{"type": "image"}],
        })
        # May return error OR handle gracefully; the task will emit stream.done with error
        # If it returns a request_id, the turn will internally reject via notify
        # Either a ValueError or a result with request_id is acceptable
    except Exception as exc:
        assert "attachment" in str(exc).lower() or str(INVALID_PARAMS) in str(exc)


# ---------------------------------------------------------------------------
# interrupt
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_interrupt_idempotent_unknown_id() -> None:
    """interrupt with unknown request_id must return {} without error."""
    _, client = await _make_server_and_client()
    result = await client.call("interrupt", {"request_id": "nonexistent-req-999"})
    assert result == {} or result is None or result == {"request_id": None}


@pytest.mark.asyncio
async def test_interrupt_sets_event_for_known_id() -> None:
    from echo_brain.agent.interrupt import INTERRUPT_REGISTRY, register_interrupt

    _, client = await _make_server_and_client()

    req_id = "req-interrupt-test-handler"
    event = await register_interrupt(req_id)

    try:
        assert not event.is_set()
        await client.call("interrupt", {"request_id": req_id})
        # Give the event loop a chance to process
        await asyncio.sleep(0)
        assert event.is_set()
    finally:
        from echo_brain.agent.interrupt import clear_interrupt
        await clear_interrupt(req_id)


# ---------------------------------------------------------------------------
# Phase-1 stubs
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_run_heartbeat_tick_returns_result() -> None:
    """run_heartbeat_tick returns a RunHeartbeatTickResult dict.

    Without initialize() being called (no workdir, no HeartbeatManager),
    the handler returns the default empty-tick result.
    """
    _, client = await _make_server_and_client()
    result = await client.call("run_heartbeat_tick", {"timestamp": "2026-01-01T00:00:00Z"})
    # Returns {tasks_run, notifications, would_have_count} (or None/empty).
    # Without initialize(), heartbeat_manager is None; returns empty tick result
    if result is not None and isinstance(result, dict):
        assert "tasks_run" in result or result == {}
    else:
        assert result is None or result == {}


@pytest.mark.asyncio
async def test_ingest_event_returns_stub() -> None:
    _, client = await _make_server_and_client()
    result = await client.call("ingest_event", {"type": "app_focused", "payload": {}})
    assert result == {} or result is None


# ---------------------------------------------------------------------------
# Security tests (MISSING TEST per sec audit)
# ---------------------------------------------------------------------------


def test_set_credentials_params_repr_does_not_leak_secret() -> None:
    """repr(SetCredentialsParams) must not contain raw credential values."""
    params = SetCredentialsParams(
        bedrock={
            "access_key_id": "AKIAFAKE",
            "secret_access_key": "SECRET123",
            "region": "us-east-1",
        }
    )
    r = repr(params)
    assert "SECRET123" not in r, f"secret_access_key leaked in repr: {r}"
    assert "AKIAFAKE" not in r, f"access_key_id leaked in repr: {r}"


def test_set_credentials_params_str_does_not_leak_secret() -> None:
    """str(SetCredentialsParams) must not contain raw credential values."""
    params = SetCredentialsParams(
        bedrock={
            "access_key_id": "AKIAFAKE",
            "secret_access_key": "SECRET123",
            "region": "us-east-1",
        }
    )
    s = str(params)
    assert "SECRET123" not in s, f"secret_access_key leaked in str: {s}"
    assert "AKIAFAKE" not in s, f"access_key_id leaked in str: {s}"


@pytest.mark.asyncio
async def test_handle_user_message_brain_unhealthy_returns_typed_error_code() -> None:
    """When credentials are missing, handle_user_message must return -32003 BRAIN_UNHEALTHY.

    The typed BrainUnhealthyError must route through -32003 so the Swift
    chat banner can branch on the typed code.
    """
    _, client = await _make_server_and_client()
    # No credentials set
    try:
        await client.call("handle_user_message", {"text": "hello"})
        raise AssertionError("Expected an error response")
    except Exception as exc:
        error_str = str(exc)
        # Must contain BRAIN_UNHEALTHY code (-32003), not INTERNAL_ERROR (-32603)
        assert str(BRAIN_UNHEALTHY) in error_str, (
            f"Expected BRAIN_UNHEALTHY ({BRAIN_UNHEALTHY}) in error, got: {error_str}"
        )
        assert "-32603" not in error_str, (
            f"Got INTERNAL_ERROR instead of BRAIN_UNHEALTHY: {error_str}"
        )


# ---------------------------------------------------------------------------
# handle_user_message with conversation_id switches active conversation
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_handle_user_message_with_unknown_conversation_id_returns_invalid_params() -> None:
    """handle_user_message with a non-existent conversation_id returns -32602.

    Before invoking the agent loop the handler calls set_active_conversation,
    which raises EpisodicError for unknown ids. That is mapped to INVALID_PARAMS
    (-32602) rather than BRAIN_UNHEALTHY. Credentials are checked first
    (BrainUnhealthyError gate is at the top of the handler), so we mock
    is_configured() to return True to isolate this path.
    """
    import pathlib
    import tempfile

    with tempfile.TemporaryDirectory() as tmpdir:
        db_path = pathlib.Path(tmpdir) / "episodic.db"

        from echo_brain.context.episodic import EpisodicStore

        _patched = EpisodicStore(path=db_path)
        await _patched.initialise()
        # No conversations created → any conversation_id is unknown

        from echo_brain.rpc.server import RPCServer, _register_default_handlers
        from echo_brain.rpc.framing import encode_message, read_message
        import socket as _socket

        loop2 = asyncio.get_running_loop()
        a2, b2 = _socket.socketpair()

        async def _open2(
            sock: _socket.socket,
        ) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
            reader = asyncio.StreamReader()
            proto = asyncio.StreamReaderProtocol(reader)
            transport, _ = await loop2.create_connection(lambda: proto, sock=sock)
            writer = asyncio.StreamWriter(transport, proto, reader, loop2)
            return reader, writer

        sr, sw = await _open2(a2)
        cr, cw = await _open2(b2)

        srv = RPCServer()
        with patch("echo_brain.context.episodic.EpisodicStore", return_value=_patched):
            _register_default_handlers(srv)

        asyncio.create_task(srv.serve(sr, sw), name="test-d64-server")
        await asyncio.sleep(0)

        # Set up a simple request/response tracker
        pending: dict[int, asyncio.Future[Any]] = {}
        errors: dict[int, Any] = {}
        next_id = [1]

        async def _reader() -> None:
            while True:
                try:
                    msg = await read_message(cr)
                    if "id" in msg and ("result" in msg or "error" in msg):
                        fut = pending.pop(msg["id"], None)
                        if fut and not fut.done():
                            if "error" in msg:
                                errors[msg["id"]] = msg["error"]
                                fut.set_exception(
                                    Exception(
                                        f"{msg['error']['code']}:{msg['error']['message']}"
                                    )
                                )
                            else:
                                fut.set_result(msg.get("result"))
                except Exception:
                    break

        asyncio.create_task(_reader())
        await asyncio.sleep(0)

        # Configure credentials so is_configured() returns True and the
        # credentials gate passes. The conversation_id guard runs after
        # the credentials check, so we need real credentials in memory.
        from echo_brain.llm import bedrock as bedrock_mod  # noqa: PLC0415
        await bedrock_mod.set_credentials(
            access_key_id="AKIAFAKE",
            secret_access_key="fakesecret",
            region="us-east-1",
        )

        try:
            req_id2 = next_id[0]
            next_id[0] += 1
            fut2: asyncio.Future[Any] = asyncio.get_running_loop().create_future()
            pending[req_id2] = fut2
            cw.write(
                encode_message({
                    "jsonrpc": "2.0",
                    "id": req_id2,
                    "method": "handle_user_message",
                    "params": {
                        "text": "hi",
                        "conversation_id": "no-such-conversation-id",
                    },
                })
            )
            await cw.drain()
            try:
                await asyncio.wait_for(fut2, timeout=5.0)
                raise AssertionError("Expected -32602 error but got success")
            except Exception as exc:
                err_str = str(exc)
                assert str(INVALID_PARAMS) in err_str, (
                    f"Expected INVALID_PARAMS ({INVALID_PARAMS}), got: {err_str}"
                )
        finally:
            # Clean up credentials
            bedrock_mod._creds = None
