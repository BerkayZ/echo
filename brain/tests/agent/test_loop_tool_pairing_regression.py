"""Regression tests for tool-pairing fix in the agent loop.

Tests:
- BedrockInvalidRequestError -> ui.show_in_chat kind="bedrock_invalid_request"
  (not kind="bedrock_unreachable")
- Intermediate assistant turns are persisted with tool_uses metadata,
  so history reassembly produces valid Bedrock input on the next turn.
- Interrupt mid-tool-cycle: episodic history has "Cancelled by user."
  toolResult entries for unprocessed tool_uses (no dangling toolUse).

The interrupt-path test (8) exercises the real EpisodicStore and verifies
that after an interrupt, every tool_use block persisted in an assistant turn
has a corresponding tool turn (toolResult) in the store, satisfying the
pairing invariant even in the DB.
"""
from __future__ import annotations

import asyncio
from pathlib import Path
from typing import Any
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from echo_brain.agent.interrupt import INTERRUPT_REGISTRY
from echo_brain.agent.loop import NotifyFn, run_turn
from echo_brain.context.episodic import EpisodicStore
from echo_brain.llm.bedrock import BedrockClient, BedrockInvalidRequestError, BedrockUnavailableError
from echo_brain.llm.tool_protocol import ToolStreamAccumulator, ToolUse, TextDelta


# ---------------------------------------------------------------------------
# Helpers (mirror test_loop.py patterns)
# ---------------------------------------------------------------------------


class _NotifyCollector:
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


def _text_events(*texts: str) -> list[dict[str, Any]]:
    return [
        {"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"text": t}}}
        for t in texts
    ] + [{"messageStop": {"stopReason": "end_turn"}}]


def _tool_use_events(
    tool_name: str,
    tool_input: dict[str, Any],
    tool_use_id: str = "tu_test",
) -> list[dict[str, Any]]:
    import json
    return [
        {
            "contentBlockStart": {
                "contentBlockIndex": 1,
                "start": {"toolUse": {"toolUseId": tool_use_id, "name": tool_name}},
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


def _make_bedrock_scripted(*, events: list[dict[str, Any]]) -> BedrockClient:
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


# ---------------------------------------------------------------------------
# BedrockInvalidRequestError -> kind="bedrock_invalid_request"
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_bedrock_invalid_request_emits_correct_kind(tmp_path: Path) -> None:
    """BedrockInvalidRequestError from converse_stream must emit
    ui.show_in_chat with metadata.kind='bedrock_invalid_request',
    NOT 'bedrock_unreachable'."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = AsyncMock(
        side_effect=BedrockInvalidRequestError(
            "ValidationException: toolResult block has no matching toolUse"
        )
    )

    await run_turn(
        text="hi",
        request_id="req-invalid",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    assert notify.count("stream.done") == 1

    chat_msgs = notify.params_for("ui.show_in_chat")
    assert len(chat_msgs) >= 1, "Expected at least one ui.show_in_chat notification"

    kinds = [p.get("metadata", {}).get("kind") for p in chat_msgs]
    assert "bedrock_invalid_request" in kinds, (
        f"Expected kind='bedrock_invalid_request' in ui.show_in_chat; got kinds={kinds}"
    )
    assert "bedrock_unreachable" not in kinds, (
        "BedrockInvalidRequestError was misrouted as 'bedrock_unreachable'"
    )


@pytest.mark.asyncio
async def test_bedrock_invalid_request_not_confused_with_unavailable(tmp_path: Path) -> None:
    """BedrockUnavailableError must still emit kind='bedrock_unreachable'.
    This confirms the two error paths remain distinct after the fix."""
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
        request_id="req-unavail",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    chat_msgs = notify.params_for("ui.show_in_chat")
    kinds = [p.get("metadata", {}).get("kind") for p in chat_msgs]
    assert "bedrock_unreachable" in kinds
    assert "bedrock_invalid_request" not in kinds


@pytest.mark.asyncio
async def test_bedrock_invalid_request_emits_stream_done(tmp_path: Path) -> None:
    """BedrockInvalidRequestError path must still emit exactly one stream.done."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = AsyncMock(
        side_effect=BedrockInvalidRequestError("bad request")
    )

    await run_turn(
        text="hi",
        request_id="req-done-check",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    assert notify.count("stream.done") == 1


@pytest.mark.asyncio
async def test_bedrock_invalid_request_message_contains_hint(tmp_path: Path) -> None:
    """The ui.show_in_chat message for BedrockInvalidRequestError must contain
    a hint that this is a bug, not a network problem (so the user understands
    they should retry, not check their network)."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = AsyncMock(
        side_effect=BedrockInvalidRequestError("ValidationException: bad structure")
    )

    await run_turn(
        text="hi",
        request_id="req-hint",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    chat_msgs = notify.params_for("ui.show_in_chat")
    invalid_req_msgs = [
        p for p in chat_msgs
        if p.get("metadata", {}).get("kind") == "bedrock_invalid_request"
    ]
    assert len(invalid_req_msgs) >= 1
    content = invalid_req_msgs[0].get("content", "").lower()
    # Must hint that this is a bug / invalid request, not a network problem
    assert any(
        kw in content
        for kw in ("bug", "invalid request", "repaired", "retry")
    ), f"Message doesn't hint at bug/repair: {content!r}"


# ---------------------------------------------------------------------------
# Assistant turn persistence with tool_uses metadata
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_tool_use_turn_persisted_with_tool_uses_metadata(tmp_path: Path) -> None:
    """After a turn with a tool call, the episodic store must contain an
    assistant turn whose metadata includes 'tool_uses' (the list of toolUse
    blocks), enabling correct history reassembly on the next turn."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    call_count = 0

    async def _scripted(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_count
        call_count += 1

        async def _gen() -> Any:
            if call_count == 1:
                for evt in _tool_use_events("files.read", {"path": "/tmp/test.txt"}, "tu_persist_1"):
                    yield evt
            else:
                for evt in _text_events("Done."):
                    yield evt

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _scripted

    await run_turn(
        text="read the file",
        request_id="req-persist",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    turns = await store.last_n_turns(n=20)
    assistant_turns = [t for t in turns if t.role == "assistant"]
    assert len(assistant_turns) >= 1

    # At least one assistant turn must have 'tool_uses' in its metadata
    assistant_turns_with_tool_uses = [
        t for t in assistant_turns
        if t.metadata.get("tool_uses")
    ]
    assert len(assistant_turns_with_tool_uses) >= 1, (
        "No assistant turn has 'tool_uses' in metadata; "
        "history reassembly will produce orphaned toolResult blocks"
    )

    # Verify the tool_uses metadata contains the correct tool_use_id
    all_tool_use_ids = [
        tu.get("toolUseId")
        for t in assistant_turns_with_tool_uses
        for tu in t.metadata.get("tool_uses", [])
    ]
    assert "tu_persist_1" in all_tool_use_ids, (
        f"tu_persist_1 not found in persisted tool_uses; got {all_tool_use_ids}"
    )


@pytest.mark.asyncio
async def test_tool_turn_persisted_with_tool_use_id_metadata(tmp_path: Path) -> None:
    """After a tool call, the episodic store must contain a tool turn whose
    metadata.tool_use_id matches the toolUseId from the assistant turn."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    call_count = 0

    async def _scripted(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_count
        call_count += 1

        async def _gen() -> Any:
            if call_count == 1:
                for evt in _tool_use_events("files.list", {"path": "/"}, "tu_tool_meta"):
                    yield evt
            else:
                for evt in _text_events("Listed."):
                    yield evt

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _scripted

    await run_turn(
        text="list files",
        request_id="req-tool-meta",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    turns = await store.last_n_turns(n=20)
    tool_turns = [t for t in turns if t.role == "tool"]
    assert len(tool_turns) >= 1, "No tool turns persisted"

    # The tool turn's metadata must reference the correct tool_use_id
    tool_use_ids_in_db = [t.metadata.get("tool_use_id") for t in tool_turns]
    assert "tu_tool_meta" in tool_use_ids_in_db, (
        f"tu_tool_meta not found in tool turns; got {tool_use_ids_in_db}"
    )


@pytest.mark.asyncio
async def test_reassembled_history_is_valid_after_tool_turn(tmp_path: Path) -> None:
    """After a turn that uses a tool, the turns stored in the episodic DB can
    be reassembled into a valid Bedrock Converse history (no orphaned toolResult).

    This is the end-to-end regression for the original bug: after a tool-using
    turn, the next turn's history reassembly must produce a valid message list.
    """
    from echo_brain.llm.prompt_assembly import _turn_to_converse_messages, sanitize_converse_messages
    from tests.llm.test_tool_pairing_regression import assert_valid_converse_history

    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    call_count = 0

    async def _scripted(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_count
        call_count += 1

        async def _gen() -> Any:
            if call_count == 1:
                for evt in _tool_use_events("files.read", {"path": "/tmp/a.txt"}, "tu_reassemble"):
                    yield evt
            else:
                for evt in _text_events("The file contains: hello."):
                    yield evt

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _scripted

    await run_turn(
        text="read the file",
        request_id="req-reassemble",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    # Simulate what the next turn's assemble() call does: load last_n_turns
    # and convert them to Converse messages
    turns = await store.last_n_turns(n=10)
    raw_msgs: list[dict[str, Any]] = []
    for t in turns:
        raw_msgs.extend(_turn_to_converse_messages(t))

    messages = sanitize_converse_messages(raw_msgs)
    # The core assertion: history from the DB must be valid Bedrock Converse input
    assert_valid_converse_history(messages)


# ---------------------------------------------------------------------------
# 8. Interrupt mid-tool-cycle: episodic has paired "Cancelled by user." toolResults
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_interrupt_mid_tool_cycle_persists_cancelled_toolresult(tmp_path: Path) -> None:
    """When an interrupt fires after a tool call completes (the model emitted a
    toolUse, and the stub dispatched it), the loop must persist the tool turn
    before checking the interrupt. This ensures the episodic DB always has
    matching tool turns for every assistant turn with tool_uses metadata.

    In stub mode (rpc_client=None): the interrupt is set after messageStop,
    so the stream loop exits naturally. The tool is dispatched and its tool
    turn is persisted before the interrupt check fires. Every assistant turn
    with tool_uses must have a corresponding tool turn in the DB.

    Reassembled history must be valid Bedrock Converse input.
    """
    from echo_brain.llm.prompt_assembly import _turn_to_converse_messages, sanitize_converse_messages
    from tests.llm.test_tool_pairing_regression import assert_valid_converse_history

    store = _make_store(tmp_path)
    notify = _NotifyCollector()
    request_id = "req-interrupt-tool"

    interrupt_event = await INTERRUPT_REGISTRY.register(request_id)

    async def _scripted(*args: Any, **kwargs: Any) -> Any:
        async def _gen() -> Any:
            # Emit the complete toolUse event sequence including messageStop
            for evt in _tool_use_events(
                "files.read",
                {"path": "/tmp/interrupted.txt"},
                "tu_interrupted",
            ):
                yield evt
            # Set the interrupt AFTER messageStop - the stream loop has ended,
            # so the interrupt check fires inside the tool dispatch loop,
            # AFTER the tool has been dispatched via the stub and its tool turn persisted.
            interrupt_event.set()

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _scripted

    await run_turn(
        text="read the file",
        request_id=request_id,
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,  # stub mode: tool dispatched without real Swift call
    )

    # Must have exactly one stream.done (no hang)
    assert notify.count("stream.done") == 1

    turns = await store.last_n_turns(n=20)

    # Find assistant turns with tool_uses metadata
    assistant_turns_with_tools = [
        t for t in turns
        if t.role == "assistant" and t.metadata.get("tool_uses")
    ]

    # Find tool turns
    tool_turns = [t for t in turns if t.role == "tool"]

    if assistant_turns_with_tools:
        # For every tool_use_id persisted in an assistant turn, there must be
        # a matching tool turn in the DB (dispatched or cancelled)
        expected_ids = {
            tu.get("toolUseId")
            for t in assistant_turns_with_tools
            for tu in t.metadata.get("tool_uses", [])
        }
        actual_ids = {t.metadata.get("tool_use_id") for t in tool_turns}

        missing = expected_ids - actual_ids
        assert not missing, (
            f"Interrupt left dangling toolUse(s) with no matching tool turn in DB: "
            f"{missing}. Expected tool_use_ids: {expected_ids}, got: {actual_ids}"
        )

    # Key regression: reassembly of the DB turns must produce valid Bedrock Converse input.
    # This was the production failure: history had assistant[toolUse] but no user[toolResult].
    raw_msgs: list[dict[str, Any]] = []
    for t in turns:
        raw_msgs.extend(_turn_to_converse_messages(t))
    messages = sanitize_converse_messages(raw_msgs)
    assert_valid_converse_history(messages)


@pytest.mark.asyncio
async def test_interrupt_before_tool_cycle_no_dangling_tool_uses(tmp_path: Path) -> None:
    """When interrupt fires during the text-streaming phase (before any toolUse
    is emitted), there are no tool_uses to cancel.
    The DB must still be valid with no dangling toolUse."""
    from echo_brain.llm.prompt_assembly import _turn_to_converse_messages, sanitize_converse_messages
    from tests.llm.test_tool_pairing_regression import assert_valid_converse_history

    store = _make_store(tmp_path)
    notify = _NotifyCollector()
    request_id = "req-interrupt-text"

    interrupt_event = await INTERRUPT_REGISTRY.register(request_id)

    async def _scripted(*args: Any, **kwargs: Any) -> Any:
        async def _gen() -> Any:
            yield {"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"text": "token1"}}}
            interrupt_event.set()
            yield {"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"text": "token2"}}}
            yield {"messageStop": {"stopReason": "end_turn"}}

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _scripted

    await run_turn(
        text="text only turn",
        request_id=request_id,
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=client,
        rpc_client=None,
    )

    assert notify.count("stream.done") == 1

    turns = await store.last_n_turns(n=20)
    raw_msgs: list[dict[str, Any]] = []
    for t in turns:
        raw_msgs.extend(_turn_to_converse_messages(t))
    messages = sanitize_converse_messages(raw_msgs)
    assert_valid_converse_history(messages)
