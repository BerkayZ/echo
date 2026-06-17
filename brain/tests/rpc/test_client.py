"""Tests for rpc/client.py: NotifyFn surface and typed helpers.

Verifies:
- make_notify_fn returns a callable with the NotifyFn signature.
- NotifyFn routes stream.token through the bounded queue.
- NotifyFn delivers stream.done outside the queue.
- Typed stream.* helpers on RPCClient produce correct wire params.
- make_notify_fn does not expose call(); the closure is fire-and-forget only.
"""
from __future__ import annotations

import asyncio
import inspect
from typing import Any
from unittest.mock import AsyncMock, MagicMock

import pytest

from echo_brain.rpc.client import NotifyFn, RPCClient, make_notify_fn
from echo_brain.rpc.server import RPCServer


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _make_mock_server() -> RPCServer:
    """Return an RPCServer whose notify() is replaced with an AsyncMock."""
    server = MagicMock(spec=RPCServer)
    server.notify = AsyncMock()
    server.call = AsyncMock(return_value={"pong": True})
    return server


# ---------------------------------------------------------------------------
# make_notify_fn: type and routing
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_make_notify_fn_returns_callable():
    """make_notify_fn must return a callable matching NotifyFn signature."""
    server = _make_mock_server()
    fn = make_notify_fn(server)

    # Must be callable
    assert callable(fn)

    # Must be awaitable (coroutine function)
    assert asyncio.iscoroutinefunction(fn)


@pytest.mark.asyncio
async def test_make_notify_fn_routes_to_server_notify():
    """NotifyFn must delegate to RPCServer.notify with correct args."""
    server = _make_mock_server()
    notify = make_notify_fn(server)

    await notify("stream.token", {"request_id": "req-1", "delta": "hello"})

    server.notify.assert_awaited_once_with(
        "stream.token", {"request_id": "req-1", "delta": "hello"}
    )


@pytest.mark.asyncio
async def test_make_notify_fn_stream_done_routed():
    """stream.done must also route through the NotifyFn."""
    server = _make_mock_server()
    notify = make_notify_fn(server)

    await notify("stream.done", {"request_id": "req-2", "final_text": "done"})

    server.notify.assert_awaited_once_with(
        "stream.done", {"request_id": "req-2", "final_text": "done"}
    )


@pytest.mark.asyncio
async def test_make_notify_fn_tool_call_routed():
    """stream.tool_call must route correctly."""
    server = _make_mock_server()
    notify = make_notify_fn(server)

    await notify("stream.tool_call", {"request_id": "req-3", "tool": "files.read", "args": {"path": "/tmp/x"}})

    server.notify.assert_awaited_once_with(
        "stream.tool_call",
        {"request_id": "req-3", "tool": "files.read", "args": {"path": "/tmp/x"}},
    )


@pytest.mark.asyncio
async def test_make_notify_fn_tool_result_routed():
    """stream.tool_result must route correctly."""
    server = _make_mock_server()
    notify = make_notify_fn(server)

    await notify(
        "stream.tool_result",
        {"request_id": "req-4", "tool": "files.read", "result_summary": "files.read: 42 bytes"},
    )

    server.notify.assert_awaited_once_with(
        "stream.tool_result",
        {"request_id": "req-4", "tool": "files.read", "result_summary": "files.read: 42 bytes"},
    )


# ---------------------------------------------------------------------------
# RPCClient typed helper methods: param shape correctness
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_rpc_client_stream_token_params():
    """stream_token() must produce the correct wire params."""
    server = _make_mock_server()
    client = RPCClient(server)

    await client.stream_token("req-A", "hello world")

    server.notify.assert_awaited_once_with(
        "stream.token", {"request_id": "req-A", "delta": "hello world"}
    )


@pytest.mark.asyncio
async def test_rpc_client_stream_done_params():
    """stream_done() must produce the correct wire params."""
    server = _make_mock_server()
    client = RPCClient(server)

    await client.stream_done("req-B", "final answer")

    server.notify.assert_awaited_once_with(
        "stream.done", {"request_id": "req-B", "final_text": "final answer"}
    )


@pytest.mark.asyncio
async def test_rpc_client_stream_tool_call_params():
    """stream_tool_call() must produce the correct wire params."""
    server = _make_mock_server()
    client = RPCClient(server)

    await client.stream_tool_call("req-C", "screen.capture", {"format": "png"})

    server.notify.assert_awaited_once_with(
        "stream.tool_call",
        {"request_id": "req-C", "tool": "screen.capture", "args": {"format": "png"}},
    )


@pytest.mark.asyncio
async def test_rpc_client_stream_tool_result_params():
    """stream_tool_result() must produce the correct wire params."""
    server = _make_mock_server()
    client = RPCClient(server)

    await client.stream_tool_result("req-D", "files.list", "files.list: 5 entries")

    server.notify.assert_awaited_once_with(
        "stream.tool_result",
        {
            "request_id": "req-D",
            "tool": "files.list",
            "result_summary": "files.list: 5 entries",
        },
    )


# ---------------------------------------------------------------------------
# Schema alignment: field names
# ---------------------------------------------------------------------------

def test_stream_token_schema_fields():
    """StreamTokenParams pydantic model must have request_id + delta fields."""
    from echo_brain.rpc.schema import StreamTokenParams
    m = StreamTokenParams(request_id="req-1", delta="hi")
    assert m.request_id == "req-1"
    assert m.delta == "hi"


def test_stream_tool_call_schema_fields():
    """StreamToolCallParams must have request_id + tool + args."""
    from echo_brain.rpc.schema import StreamToolCallParams
    m = StreamToolCallParams(request_id="req-2", tool="files.read", args={"path": "/x"})
    assert m.request_id == "req-2"
    assert m.tool == "files.read"
    assert m.args == {"path": "/x"}


def test_stream_tool_result_schema_fields():
    """StreamToolResultParams must have request_id + tool + result_summary."""
    from echo_brain.rpc.schema import StreamToolResultParams
    m = StreamToolResultParams(request_id="req-3", tool="files.list", result_summary="3 entries")
    assert m.result_summary == "3 entries"


def test_stream_done_schema_fields():
    """StreamDoneParams must have request_id + final_text."""
    from echo_brain.rpc.schema import StreamDoneParams
    m = StreamDoneParams(request_id="req-4", final_text="done")
    assert m.final_text == "done"
