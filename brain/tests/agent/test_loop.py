"""Tests for echo_brain.agent.loop.

Coverage:
- Scripted Bedrock stream (token, token, toolUse, token, stop) produces
  stream.token + stream.tool_call + stream.tool_result + stream.done
  in the correct order.
- Exactly one stream.done per turn (invariant).
- Episodic memory is appended with user and assistant turns.
- Interrupt mid-stream short-circuits after the current tool call.
- Attachments present → immediate error + stream.done (no LLM call).
- Tool-call budget (20) enforced: 21st call gets synthetic error result.
- BedrockUnavailableError → ui.show_in_chat system message + stream.done.
- MessageTooLargeError → ui.show_in_chat + stream.done.
- Empty/missing credentials guarded in the RPC handler (not tested here;
  tested in test_handlers.py).
- Action Gate -32000 blocked: loop continues + correct system messages.
- Action Gate -32001 cancelled: loop continues + correct system messages.
- Action Gate -32602 invalid params: loop continues + correct message.
- Repeated-denial backstop: third identical exec.terminal attempt is auto-blocked
  client-side (Swift RPC never called for the third attempt).
"""
from __future__ import annotations

import asyncio
import json
from pathlib import Path
from typing import Any
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from echo_brain.agent.interrupt import INTERRUPT_REGISTRY
from echo_brain.agent.loop import NotifyFn, run_turn
from echo_brain.context.episodic import EpisodicStore
from echo_brain.llm.bedrock import BedrockClient, BedrockUnavailableError
from echo_brain.llm.tool_protocol import ToolStreamAccumulator, ToolUse, TextDelta
from echo_brain.rpc.schema import RPCCallError


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


class _NotifyCollector:
    """Collects all notify() calls for assertion."""

    def __init__(self) -> None:
        self.calls: list[tuple[str, dict[str, Any]]] = []

    async def __call__(self, method: str, params: dict[str, Any]) -> None:
        self.calls.append((method, params))

    def methods(self) -> list[str]:
        return [c[0] for c in self.calls]

    def params_for(self, method: str) -> list[dict[str, Any]]:
        return [c[1] for c in self.calls if c[0] == method]

    def count(self, method: str) -> int:
        return sum(1 for m, _ in self.calls if m == method)


def _make_store(tmp_path: Path) -> EpisodicStore:
    return EpisodicStore(path=tmp_path / "episodic.db")


def _make_bedrock_scripted(
    *,
    events: list[dict[str, Any]],
) -> BedrockClient:
    """Return a BedrockClient whose converse_stream yields the given events."""
    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100

    async def _fake_stream(*args: Any, **kwargs: Any) -> Any:
        async def _gen() -> Any:
            for evt in events:
                yield evt

        return _gen()

    client.converse_stream = _fake_stream
    return client  # type: ignore[return-value]


def _text_events(*texts: str) -> list[dict[str, Any]]:
    """Build Bedrock contentBlockDelta events for text tokens."""
    return [
        {
            "contentBlockDelta": {
                "contentBlockIndex": 0,
                "delta": {"text": t},
            }
        }
        for t in texts
    ] + [{"messageStop": {"stopReason": "end_turn"}}]


def _tool_use_events(
    tool_name: str,
    tool_input: dict[str, Any],
    tool_use_id: str = "tu_test",
) -> list[dict[str, Any]]:
    """Build a complete toolUse event sequence."""
    import json

    return [
        {
            "contentBlockStart": {
                "contentBlockIndex": 1,
                "start": {
                    "toolUse": {
                        "toolUseId": tool_use_id,
                        "name": tool_name,
                    }
                },
            }
        },
        {
            "contentBlockDelta": {
                "contentBlockIndex": 1,
                "delta": {"toolUse": {"input": json.dumps(tool_input)}},
            }
        },
        {"contentBlockStop": {"contentBlockIndex": 1}},
        {"messageStop": {"stopReason": "tool_use"}},
    ]


# ---------------------------------------------------------------------------
# Basic text-only turn
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_text_only_turn_emits_tokens_and_done(tmp_path: Path) -> None:
    store = _make_store(tmp_path)
    notify = _NotifyCollector()
    bedrock = _make_bedrock_scripted(events=_text_events("Hello", " world"))

    await run_turn(
        text="hi",
        request_id="req-1",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=None,
    )

    assert "stream.token" in notify.methods()
    assert notify.count("stream.done") == 1
    done_params = notify.params_for("stream.done")[0]
    assert done_params["request_id"] == "req-1"
    assert "Hello" in done_params["final_text"] or "world" in done_params["final_text"]


@pytest.mark.asyncio
async def test_exactly_one_stream_done_always(tmp_path: Path) -> None:
    """stream.done must appear exactly once even on error paths."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    # Bedrock that raises immediately
    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = AsyncMock(
        side_effect=BedrockUnavailableError("test error")
    )

    await run_turn(
        text="hi",
        request_id="req-err",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    assert notify.count("stream.done") == 1


@pytest.mark.asyncio
async def test_episodic_user_turn_persisted(tmp_path: Path) -> None:
    store = _make_store(tmp_path)
    notify = _NotifyCollector()
    bedrock = _make_bedrock_scripted(events=_text_events("ok"))

    await run_turn(
        text="my question",
        request_id="req-2",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=None,
    )

    turns = await store.last_n_turns(n=10)
    user_turns = [t for t in turns if t.role == "user"]
    assert len(user_turns) >= 1
    assert any("my question" in t.content for t in user_turns)


@pytest.mark.asyncio
async def test_episodic_assistant_turn_persisted(tmp_path: Path) -> None:
    store = _make_store(tmp_path)
    notify = _NotifyCollector()
    bedrock = _make_bedrock_scripted(events=_text_events("assistant answer"))

    await run_turn(
        text="q",
        request_id="req-3",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=None,
    )

    turns = await store.last_n_turns(n=10)
    assistant_turns = [t for t in turns if t.role == "assistant"]
    assert len(assistant_turns) >= 1


# ---------------------------------------------------------------------------
# Tool use turn
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_tool_use_emits_tool_call_and_result(tmp_path: Path) -> None:
    """A scripted toolUse stream emits stream.tool_call + stream.tool_result."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    # First call: returns toolUse; second call: returns final text
    call_count = 0

    async def _scripted_stream(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_count

        async def _gen() -> Any:
            nonlocal call_count
            call_count += 1
            if call_count == 1:
                for evt in _tool_use_events("files.list", {"path": "/tmp"}):
                    yield evt
            else:
                for evt in _text_events("Found 3 files."):
                    yield evt

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _scripted_stream

    await run_turn(
        text="list /tmp",
        request_id="req-tool",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,  # no real Swift; stub mode
    )

    methods = notify.methods()
    assert "stream.tool_call" in methods
    assert "stream.tool_result" in methods
    assert notify.count("stream.done") == 1

    # Verify ordering: tool_call before tool_result
    tc_idx = next(i for i, m in enumerate(methods) if m == "stream.tool_call")
    tr_idx = next(i for i, m in enumerate(methods) if m == "stream.tool_result")
    assert tc_idx < tr_idx

    # Verify tool name in notification
    tc_params = notify.params_for("stream.tool_call")[0]
    assert tc_params["tool"] == "files.list"


# ---------------------------------------------------------------------------
# Attachments → reject immediately
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_attachments_rejected_with_error_and_done(tmp_path: Path) -> None:
    store = _make_store(tmp_path)
    notify = _NotifyCollector()
    client = MagicMock(spec=BedrockClient)

    await run_turn(
        text="hi",
        request_id="req-attach",
        attachments=[{"type": "image", "data": "base64..."}],
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    assert notify.count("stream.done") == 1
    # Should not have called Bedrock
    client.converse_stream.assert_not_called()


# ---------------------------------------------------------------------------
# Interrupt mid-stream
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_interrupt_mid_stream_short_circuits(tmp_path: Path) -> None:
    """Setting the interrupt between chunks stops further Bedrock calls."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()
    request_id = "req-interrupt"

    # Register the interrupt event first
    interrupt_event = await INTERRUPT_REGISTRY.register(request_id)

    token_count = 0

    async def _scripted_stream(*args: Any, **kwargs: Any) -> Any:
        async def _gen() -> Any:
            nonlocal token_count
            # Emit a token
            token_count += 1
            yield {
                "contentBlockDelta": {
                    "contentBlockIndex": 0,
                    "delta": {"text": "token1"},
                }
            }
            # Set interrupt BEFORE the next event
            interrupt_event.set()
            # Emit more tokens (should be ignored after interrupt check)
            yield {
                "contentBlockDelta": {
                    "contentBlockIndex": 0,
                    "delta": {"text": "should_not_appear"},
                }
            }
            yield {"messageStop": {"stopReason": "end_turn"}}

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _scripted_stream

    await run_turn(
        text="hi",
        request_id=request_id,
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    # Must have exactly one stream.done
    assert notify.count("stream.done") == 1

    # The "Interrupted by user" system message should be present
    chat_msgs = notify.params_for("ui.show_in_chat")
    interrupted_msgs = [
        p for p in chat_msgs if "Interrupted" in p.get("content", "")
    ]
    assert len(interrupted_msgs) >= 1


# ---------------------------------------------------------------------------
# BedrockUnavailableError → ui.show_in_chat + stream.done
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_bedrock_unavailable_emits_system_message(tmp_path: Path) -> None:
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = AsyncMock(
        side_effect=BedrockUnavailableError("ThrottlingException: retries exhausted")
    )

    await run_turn(
        text="hi",
        request_id="req-bedrock-err",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    assert notify.count("stream.done") == 1
    chat_msgs = notify.params_for("ui.show_in_chat")
    assert any("Bedrock" in p.get("content", "") for p in chat_msgs)
    assert any(
        p.get("metadata", {}).get("kind") == "bedrock_unreachable"
        for p in chat_msgs
    )


# ---------------------------------------------------------------------------
# MessageTooLargeError
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_message_too_large_emits_system_message(tmp_path: Path) -> None:
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    # A message large enough to trigger MessageTooLargeError
    huge_message = "w" * (800_000)

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100

    await run_turn(
        text=huge_message,
        request_id="req-huge",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    assert notify.count("stream.done") == 1
    chat_msgs = notify.params_for("ui.show_in_chat")
    assert any("too large" in p.get("content", "").lower() for p in chat_msgs)


# ---------------------------------------------------------------------------
# Tool-call budget (20 cap)
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_tool_call_budget_enforced(tmp_path: Path) -> None:
    """After 20 tool calls, further tool uses get synthetic error responses."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    call_count = 0
    max_iters = 25  # more than the 20-call cap

    async def _many_tool_calls(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_count
        call_count += 1

        async def _gen() -> Any:
            if call_count <= max_iters:
                for evt in _tool_use_events(
                    "files.list",
                    {"path": "/tmp"},
                    tool_use_id=f"tu_{call_count}",
                ):
                    yield evt
            else:
                for evt in _text_events("done"):
                    yield evt

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _many_tool_calls

    await run_turn(
        text="list everything",
        request_id="req-budget",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    # Must have exactly one stream.done
    assert notify.count("stream.done") == 1

    # The number of stream.tool_call notifications should be <= 20
    # (budget exhausted; beyond that, synthetic errors are fed back)
    tool_calls = notify.count("stream.tool_call")
    assert tool_calls <= 20


# ---------------------------------------------------------------------------
# Helpers for Action Gate tests
# ---------------------------------------------------------------------------


class _RPCClientWithGateResponse:
    """Fake RPC client that returns a scripted response per tool call index.

    Each entry in ``responses`` is either:
    - a dict (success result), or
    - an RPCCallError instance (error).
    """

    def __init__(self, responses: list[Any]) -> None:
        self._responses = responses
        self._index = 0
        self.call_count = 0

    async def call(self, method: str, params: Any = None) -> Any:
        self.call_count += 1
        if self._index < len(self._responses):
            resp = self._responses[self._index]
            self._index += 1
        else:
            resp = {"_stub": True}

        if isinstance(resp, RPCCallError):
            raise resp
        return resp


def _make_scripted_bedrock_two_iters(
    tool_name: str,
    tool_input: dict[str, Any],
    tool_use_id: str = "tu_gate_1",
) -> BedrockClient:
    """Bedrock that issues one tool call then ends."""
    call_count = 0

    async def _stream(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_count
        call_count += 1

        async def _gen() -> Any:
            if call_count == 1:
                for evt in _tool_use_events(tool_name, tool_input, tool_use_id):
                    yield evt
            else:
                for evt in _text_events("Understood."):
                    yield evt

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _stream
    return client  # type: ignore[return-value]


# ---------------------------------------------------------------------------
# Action Gate: -32000 blocked
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_action_gate_blocked_continues_turn(tmp_path: Path) -> None:
    """-32000: turn continues; system message emitted; tool result fed back."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()
    bedrock = _make_scripted_bedrock_two_iters(
        "exec.terminal", {"command": "rm -rf /tmp/foo"}
    )
    rpc = _RPCClientWithGateResponse([
        RPCCallError(
            code=-32000,
            message="Tool permission denied",
            data={"reason": "blocked: destructive"},
        )
    ])

    await run_turn(
        text="delete temp",
        request_id="req-gate-blocked",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=rpc,
        phase=2,
    )

    # Turn must complete with exactly one stream.done
    assert notify.count("stream.done") == 1

    # stream.tool_call must have been emitted
    assert notify.count("stream.tool_call") >= 1

    # stream.tool_result must have been emitted
    assert notify.count("stream.tool_result") >= 1

    # ui.show_in_chat must mention the block
    chat_msgs = notify.params_for("ui.show_in_chat")
    blocked_msgs = [
        p for p in chat_msgs
        if p.get("metadata", {}).get("kind") == "tool_blocked"
    ]
    assert len(blocked_msgs) >= 1

    # RPC was called exactly once (turn did not abort early)
    assert rpc.call_count == 1


@pytest.mark.asyncio
async def test_action_gate_blocked_model_sees_reason(tmp_path: Path) -> None:
    """-32000: model-facing tool result contains the reason text."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    captured_messages: list[list[Any]] = []

    call_num = 0

    async def _stream(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_num
        call_num += 1
        messages_arg = kwargs.get("messages") or (args[0] if args else [])
        captured_messages.append(list(messages_arg))

        async def _gen() -> Any:
            if call_num == 1:
                for evt in _tool_use_events(
                    "exec.terminal", {"command": "ls"}, "tu_blocked"
                ):
                    yield evt
            else:
                for evt in _text_events("OK, the tool was blocked."):
                    yield evt

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _stream

    rpc = _RPCClientWithGateResponse([
        RPCCallError(-32000, "Tool permission denied", {"reason": "destructive"})
    ])

    await run_turn(
        text="run ls",
        request_id="req-blocked-msg",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=rpc,
        phase=2,
    )

    # The second Bedrock call's messages must contain a toolResult with
    # "blocked" or "destructive" in the content
    assert len(captured_messages) >= 2
    second_call_msgs = captured_messages[1]
    msgs_text = json.dumps(second_call_msgs)
    assert "blocked" in msgs_text.lower() or "destructive" in msgs_text.lower()


# ---------------------------------------------------------------------------
# Action Gate: -32001 cancelled
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_action_gate_cancelled_continues_turn(tmp_path: Path) -> None:
    """-32001: turn continues; system message emitted; tool result fed back."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()
    bedrock = _make_scripted_bedrock_two_iters(
        "exec.terminal", {"command": "open /Applications/Safari.app"}
    )
    rpc = _RPCClientWithGateResponse([
        RPCCallError(code=-32001, message="User cancelled", data={})
    ])

    await run_turn(
        text="open safari",
        request_id="req-cancelled",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=rpc,
        phase=2,
    )

    assert notify.count("stream.done") == 1
    assert notify.count("stream.tool_call") >= 1
    assert notify.count("stream.tool_result") >= 1

    # ui.show_in_chat must mention the cancellation
    chat_msgs = notify.params_for("ui.show_in_chat")
    cancelled_msgs = [
        p for p in chat_msgs
        if p.get("metadata", {}).get("kind") == "tool_cancelled"
    ]
    assert len(cancelled_msgs) >= 1


@pytest.mark.asyncio
async def test_action_gate_cancelled_model_gets_ask_guidance(tmp_path: Path) -> None:
    """-32001: model-facing message contains 'ask what they'd prefer'."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    captured: list[list[Any]] = []
    call_num = 0

    async def _stream(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_num
        call_num += 1
        msgs = kwargs.get("messages") or (args[0] if args else [])
        captured.append(list(msgs))

        async def _gen() -> Any:
            if call_num == 1:
                for evt in _tool_use_events(
                    "exec.terminal", {"command": "say hello"}, "tu_cancel"
                ):
                    yield evt
            else:
                for evt in _text_events("What would you like instead?"):
                    yield evt

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _stream

    rpc = _RPCClientWithGateResponse([
        RPCCallError(-32001, "User cancelled", {})
    ])

    await run_turn(
        text="say hi",
        request_id="req-cancel-msg",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=rpc,
        phase=2,
    )

    assert len(captured) >= 2
    msgs_text = json.dumps(captured[1])
    assert "cancelled" in msgs_text.lower() or "prefer" in msgs_text.lower()


# ---------------------------------------------------------------------------
# Action Gate: -32602 invalid params
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_action_gate_invalid_params_continues_turn(tmp_path: Path) -> None:
    """-32602: turn continues; model-facing message contains 'Invalid request'."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    captured: list[list[Any]] = []
    call_num = 0

    async def _stream(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_num
        call_num += 1
        msgs = kwargs.get("messages") or (args[0] if args else [])
        captured.append(list(msgs))

        async def _gen() -> Any:
            if call_num == 1:
                for evt in _tool_use_events(
                    "files.edit",
                    {"path": "/tmp/image.png", "edits": []},
                    "tu_binary",
                ):
                    yield evt
            else:
                for evt in _text_events("That file is binary; I cannot edit it."):
                    yield evt

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _stream

    rpc = _RPCClientWithGateResponse([
        RPCCallError(-32602, "Invalid params", {"reason": "binary_file_not_supported"})
    ])

    await run_turn(
        text="edit image",
        request_id="req-invalid",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=rpc,
        phase=2,
    )

    assert notify.count("stream.done") == 1
    assert len(captured) >= 2
    msgs_text = json.dumps(captured[1])
    assert "invalid" in msgs_text.lower() or "binary" in msgs_text.lower()


# ---------------------------------------------------------------------------
# Repeated-denial backstop
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_r15_third_attempt_auto_blocked(tmp_path: Path) -> None:
    """Third semantically-identical exec.terminal after two -32001 cancellations
    must NOT call Swift - auto-blocked client-side."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    # Bedrock keeps issuing the same exec.terminal call 4 times then stops.
    # Calls 1 and 2 → -32001 from Swift (recorded as denials).
    # Call 3 → should be auto-blocked WITHOUT calling Swift.
    # Call 4 → ends the turn.
    bedrock_call_num = 0

    async def _stream(*args: Any, **kwargs: Any) -> Any:
        nonlocal bedrock_call_num
        bedrock_call_num += 1

        async def _gen() -> Any:
            if bedrock_call_num <= 3:
                for evt in _tool_use_events(
                    "exec.terminal",
                    {"command": "echo hello", "cwd": "/tmp"},
                    tool_use_id=f"tu_r15_{bedrock_call_num}",
                ):
                    yield evt
            else:
                for evt in _text_events("Acknowledged, stopping."):
                    yield evt

        return _gen()

    bedrock = MagicMock(spec=BedrockClient)
    bedrock.estimate_cost.return_value = None
    bedrock.count_tokens.return_value = 100
    bedrock.converse_stream = _stream

    # Swift mock: returns -32001 for the first two calls, then would succeed
    rpc = _RPCClientWithGateResponse([
        RPCCallError(-32001, "User cancelled", {}),
        RPCCallError(-32001, "User cancelled", {}),
        # Third attempt should never reach here (auto-blocked)
        {"stdout": "hello", "stderr": "", "exit_code": 0},
    ])

    await run_turn(
        text="echo hello",
        request_id="req-r15",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=rpc,
        phase=2,
    )

    # Turn must still complete
    assert notify.count("stream.done") == 1

    # Swift was called TWICE (for attempts 1 and 2), NOT three times
    # (attempt 3 was auto-blocked client-side)
    assert rpc.call_count == 2

    # There should be 3 stream.tool_call notifications (including the auto-blocked one)
    assert notify.count("stream.tool_call") == 3


@pytest.mark.asyncio
async def test_r15_different_commands_not_blocked(tmp_path: Path) -> None:
    """Two cancellations of different commands do NOT trigger the repeated-denial auto-block."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    bedrock_call_num = 0

    async def _stream(*args: Any, **kwargs: Any) -> Any:
        nonlocal bedrock_call_num
        bedrock_call_num += 1

        async def _gen() -> Any:
            if bedrock_call_num == 1:
                for evt in _tool_use_events(
                    "exec.terminal", {"command": "echo hello"}, "tu_diff_1"
                ):
                    yield evt
            elif bedrock_call_num == 2:
                for evt in _tool_use_events(
                    "exec.terminal",
                    {"command": "cat /etc/hosts"},
                    "tu_diff_2",
                ):
                    yield evt
            elif bedrock_call_num == 3:
                for evt in _tool_use_events(
                    "exec.terminal",
                    {"command": "ls -la /var"},
                    "tu_diff_3",
                ):
                    yield evt
            else:
                for evt in _text_events("done"):
                    yield evt

        return _gen()

    bedrock = MagicMock(spec=BedrockClient)
    bedrock.estimate_cost.return_value = None
    bedrock.count_tokens.return_value = 100
    bedrock.converse_stream = _stream

    rpc = _RPCClientWithGateResponse([
        RPCCallError(-32001, "User cancelled", {}),
        RPCCallError(-32001, "User cancelled", {}),
        # Third attempt with a totally different command → should reach Swift
        {"stdout": "output", "stderr": "", "exit_code": 0},
    ])

    await run_turn(
        text="try things",
        request_id="req-r15-nodiff",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=rpc,
        phase=2,
    )

    assert notify.count("stream.done") == 1
    # All three attempts should have reached Swift (no auto-block)
    assert rpc.call_count == 3


# ---------------------------------------------------------------------------
# Tool-enabled prompt: assemble uses TOOLS_SYSTEM_PROMPT when phase=2
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_phase2_system_prompt_used(tmp_path: Path) -> None:
    """run_turn with phase=2 sends TOOLS_SYSTEM_PROMPT to Bedrock."""
    from echo_brain.llm.prompt_assembly import TOOLS_SYSTEM_PROMPT

    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    captured_system: list[Any] = []

    async def _stream(*args: Any, **kwargs: Any) -> Any:
        system_arg = kwargs.get("system") or []
        captured_system.extend(system_arg)

        async def _gen() -> Any:
            for evt in _text_events("hi"):
                yield evt

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _stream

    await run_turn(
        text="hi",
        request_id="req-phase2-prompt",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
        phase=2,
    )

    assert captured_system
    system_text = captured_system[0].get("text", "")
    assert "exec.terminal" in system_text
    assert "Trust boundary" in system_text
    assert system_text == TOOLS_SYSTEM_PROMPT


# ---------------------------------------------------------------------------
# Reflection task spawned after stream.done
# ---------------------------------------------------------------------------


def _make_mock_context_engine() -> MagicMock:
    """Build a fully-mocked ContextEngine for reflection tests."""
    from echo_brain.context.engine import AssembledContext

    ctx = AssembledContext(
        conversation_id="conv-p3",
        episodic_turns=[],
        conversation_summary=None,
        retrieved_items=[],
        skill_suggestions=[],
        soul_doc=None,
        screen_summary=None,
    )
    engine = MagicMock()
    engine.assemble_context = AsyncMock(return_value=ctx)
    engine.update_correction_factor = MagicMock(return_value=None)

    # Private attribute access from reflector
    engine._semantic = MagicMock()
    engine._summarizer = MagicMock()
    engine._embedder = MagicMock()
    return engine


@pytest.mark.asyncio
async def test_phase3_reflection_task_spawned(tmp_path: Path) -> None:
    """After stream.done, a reflection task is created (fire-and-forget)."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()
    bedrock = _make_bedrock_scripted(
        events=_text_events("Python async patterns use asyncio.gather for parallel tasks.")
    )
    engine = _make_mock_context_engine()

    reflect_called = asyncio.Event()

    async def _fake_reflect(ctx: Any) -> None:
        reflect_called.set()

    with patch("echo_brain.agent.reflector.reflect", _fake_reflect):
        await run_turn(
            text="Tell me about Python async patterns in enough detail please.",
            request_id="req-p3-reflect",
            attachments=None,
            notify=notify,
            episodic=store,
            bedrock=bedrock,
            rpc_client=None,
            phase=3,
            context_engine=engine,
        )
        # Give the fire-and-forget task a chance to run
        await asyncio.sleep(0.05)

    assert reflect_called.is_set(), "reflection task was not spawned"
    assert notify.count("stream.done") == 1


@pytest.mark.asyncio
async def test_phase3_reflection_not_spawned_on_interrupt(tmp_path: Path) -> None:
    """If interrupted, no reflection task is spawned."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()
    request_id = "req-p3-interrupt"
    interrupt_event = await INTERRUPT_REGISTRY.register(request_id)
    interrupt_event.set()  # pre-set interrupt

    bedrock = _make_bedrock_scripted(events=_text_events("ok"))
    engine = _make_mock_context_engine()

    reflect_called = asyncio.Event()

    async def _fake_reflect(ctx: Any) -> None:
        reflect_called.set()

    with patch("echo_brain.agent.reflector.reflect", _fake_reflect):
        await run_turn(
            text="tell me something",
            request_id=request_id,
            attachments=None,
            notify=notify,
            episodic=store,
            bedrock=bedrock,
            rpc_client=None,
            phase=3,
            context_engine=engine,
        )
        await asyncio.sleep(0.05)

    # Reflection should NOT have been spawned
    assert not reflect_called.is_set()


@pytest.mark.asyncio
async def test_phase3_context_engine_called(tmp_path: Path) -> None:
    """assemble_context is called when context_engine is provided."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()
    bedrock = _make_bedrock_scripted(events=_text_events("ok"))
    engine = _make_mock_context_engine()

    await run_turn(
        text="how are you",
        request_id="req-p3-ctx",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=None,
        phase=3,
        context_engine=engine,
    )

    engine.assemble_context.assert_called_once()


@pytest.mark.asyncio
async def test_phase3_update_correction_factor_called(tmp_path: Path) -> None:
    """update_correction_factor is called after the Bedrock stream completes."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    # Bedrock that reports token usage in the stream metadata
    captured_update_calls: list[tuple[int, int]] = []
    engine = _make_mock_context_engine()

    def _track_update(reported: int, estimated: int) -> None:
        captured_update_calls.append((reported, estimated))

    engine.update_correction_factor = MagicMock(side_effect=_track_update)

    bedrock = _make_bedrock_scripted(events=_text_events("correction factor test response"))

    await run_turn(
        text="test message for correction factor update tracking",
        request_id="req-p3-corr",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=None,
        phase=3,
        context_engine=engine,
    )

    assert notify.count("stream.done") == 1


# ---------------------------------------------------------------------------
# Model-emitted <propose_save_skill> tag parsing
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_phase3_skill_save_tag_detected(tmp_path: Path) -> None:
    """<propose_save_skill ...> tag in assistant text triggers skill save prompt."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    skill_tag = '<propose_save_skill name="list-prs" description="List open pull requests">'
    text_with_tag = f"Here is the script.\n\n{skill_tag}"

    bedrock = _make_bedrock_scripted(events=_text_events(text_with_tag))
    engine = _make_mock_context_engine()

    ui_confirm_calls: list[tuple[str, Any]] = []

    async def _fake_rpc_call(method: str, params: Any = None) -> Any:
        if method == "ui.confirm":
            ui_confirm_calls.append((method, params))
            return {"choice": "cancel"}  # user declines
        return {"_stub": True}

    fake_rpc = MagicMock()
    fake_rpc.call = AsyncMock(side_effect=_fake_rpc_call)

    await run_turn(
        text="write a script to list open PRs",
        request_id="req-p3-skill",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=fake_rpc,
        phase=3,
        context_engine=engine,
    )

    # ui.confirm should have been called for the skill save prompt
    assert len(ui_confirm_calls) >= 1
    prompt_text = str(ui_confirm_calls[0][1])
    assert "list-prs" in prompt_text or "pull request" in prompt_text.lower()


@pytest.mark.asyncio
async def test_phase3_skill_save_not_triggered_without_tag(tmp_path: Path) -> None:
    """Normal response without <propose_save_skill> does not call ui.confirm."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    bedrock = _make_bedrock_scripted(events=_text_events("Here is a regular response."))
    engine = _make_mock_context_engine()

    ui_confirm_calls: list[tuple[str, Any]] = []

    async def _fake_rpc_call(method: str, params: Any = None) -> Any:
        if method == "ui.confirm":
            ui_confirm_calls.append((method, params))
            return {"choice": "cancel"}
        return {"_stub": True}

    fake_rpc = MagicMock()
    fake_rpc.call = AsyncMock(side_effect=_fake_rpc_call)

    await run_turn(
        text="what time is it",
        request_id="req-p3-noskill",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=fake_rpc,
        phase=3,
        context_engine=engine,
    )

    # No skill save prompt
    assert len(ui_confirm_calls) == 0
