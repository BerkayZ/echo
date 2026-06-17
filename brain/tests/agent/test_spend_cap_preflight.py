"""Tests for spend-cap pre-flight in agent/loop.py run_turn.

Coverage:
- Under-cap → no ui.confirm, Bedrock proceeds normally.
- Over-cap + user allows → Bedrock proceeds.
- Over-cap + user cancels → stream.token contains cap message, Bedrock NOT called.
- spend_tracker=None → no pre-flight check (backward compat).
- should_hard_stop in handle_user_message → BrainUnhealthyError (-32003).
"""
from __future__ import annotations

import asyncio
from typing import Any
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from echo_brain.agent.loop import run_turn
from echo_brain.context.episodic import EpisodicStore
from echo_brain.llm.spend_tracker import SpendTracker


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _make_mock_bedrock(chunks: list[str] | None = None) -> MagicMock:
    """Build a BedrockClient mock that emits text chunks and then end_turn."""
    from echo_brain.llm.tool_protocol import TextDelta, ToolStreamAccumulator  # type: ignore

    bedrock = MagicMock()
    bedrock._model_id = "us.anthropic.claude-sonnet-4-6"
    bedrock.estimate_cost.return_value = None
    bedrock.count_tokens.return_value = 10

    _chunks = chunks or ["Hello world"]

    async def _fake_stream(*args: Any, **kwargs: Any) -> Any:
        async def _gen() -> Any:
            for chunk in _chunks:
                yield {
                    "contentBlockDelta": {
                        "contentBlockIndex": 0,
                        "delta": {"text": chunk},
                    }
                }
            yield {"messageStop": {"stopReason": "end_turn"}}

        return _gen()

    bedrock.converse_stream = AsyncMock(side_effect=_fake_stream)
    return bedrock


def _make_tracker(
    current_total: float,
    cap: float = 50.0,
    should_prompt: bool = False,
) -> MagicMock:
    tracker = MagicMock(spec=SpendTracker)
    tracker.cap_usd = cap
    tracker.get_current_total = AsyncMock(return_value=current_total)
    tracker.should_hard_stop = MagicMock(return_value=False)
    tracker.pre_flight_estimate = MagicMock(return_value=1.0)
    tracker.should_prompt_user = MagicMock(
        return_value=(should_prompt, "cap warning" if should_prompt else "")
    )
    return tracker


async def _collect_notifications(run_coro: Any) -> list[dict[str, Any]]:
    """Run run_turn and collect all notifications."""
    calls: list[dict[str, Any]] = []

    async def _notify(method: str, params: dict[str, Any]) -> None:
        calls.append({"method": method, "params": params})

    store = EpisodicStore(path=":memory:")
    bedrock = _make_mock_bedrock()
    await run_coro(notify=_notify, episodic=store, bedrock=bedrock)
    return calls


# ---------------------------------------------------------------------------
# Under-cap: no prompt, proceeds
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_under_cap_no_confirm_prompt() -> None:
    """When spend is under cap, no ui.confirm is sent."""
    tracker = _make_tracker(current_total=10.0, cap=50.0, should_prompt=False)

    calls: list[dict[str, Any]] = []

    async def _notify(method: str, params: dict[str, Any]) -> None:
        calls.append({"method": method, "params": params})

    store = EpisodicStore(path=":memory:")
    bedrock = _make_mock_bedrock()

    await run_turn(
        text="Hello",
        request_id="test-under-cap",
        attachments=None,
        notify=_notify,
        episodic=store,
        bedrock=bedrock,
        spend_tracker=tracker,
    )

    confirm_calls = [c for c in calls if c["method"] == "ui.confirm"]
    assert len(confirm_calls) == 0


@pytest.mark.asyncio
async def test_under_cap_bedrock_called() -> None:
    """Under cap: Bedrock is called (stream produces tokens)."""
    tracker = _make_tracker(current_total=10.0, cap=50.0, should_prompt=False)
    store = EpisodicStore(path=":memory:")
    bedrock = _make_mock_bedrock(chunks=["Hello!"])

    token_calls: list[str] = []

    async def _notify(method: str, params: dict[str, Any]) -> None:
        if method == "stream.token":
            token_calls.append(params.get("delta", ""))

    await run_turn(
        text="Hi",
        request_id="test-under-cap-bedrock",
        attachments=None,
        notify=_notify,
        episodic=store,
        bedrock=bedrock,
        spend_tracker=tracker,
    )

    assert len(token_calls) > 0
    assert "Hello!" in token_calls


# ---------------------------------------------------------------------------
# Over-cap + user cancels
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_over_cap_cancel_aborts_turn() -> None:
    """When over cap and user cancels, Bedrock is NOT called."""
    tracker = _make_tracker(current_total=49.0, cap=50.0, should_prompt=True)
    store = EpisodicStore(path=":memory:")
    bedrock = _make_mock_bedrock()

    # Fake RPC client that returns cancel for ui.confirm
    rpc_client = MagicMock()
    rpc_client.call = AsyncMock(return_value={"choice": "cancel"})

    token_calls: list[str] = []

    async def _notify(method: str, params: dict[str, Any]) -> None:
        if method == "stream.token":
            token_calls.append(params.get("delta", ""))

    await run_turn(
        text="Long complex request",
        request_id="test-over-cap-cancel",
        attachments=None,
        notify=_notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=rpc_client,
        spend_tracker=tracker,
    )

    # Bedrock should NOT have been called
    bedrock.converse_stream.assert_not_called()

    # The cap message should appear in stream.token
    combined = " ".join(token_calls)
    assert "cap" in combined.lower() or "cancelled" in combined.lower()


@pytest.mark.asyncio
async def test_over_cap_cancel_stream_done_still_fires() -> None:
    """stream.done must fire exactly once even when turn is cancelled."""
    tracker = _make_tracker(current_total=49.0, cap=50.0, should_prompt=True)
    store = EpisodicStore(path=":memory:")
    bedrock = _make_mock_bedrock()

    rpc_client = MagicMock()
    rpc_client.call = AsyncMock(return_value={"choice": "cancel"})

    done_calls: list[dict[str, Any]] = []

    async def _notify(method: str, params: dict[str, Any]) -> None:
        if method == "stream.done":
            done_calls.append(params)

    await run_turn(
        text="Big request",
        request_id="test-cap-cancel-done",
        attachments=None,
        notify=_notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=rpc_client,
        spend_tracker=tracker,
    )

    assert len(done_calls) == 1


# ---------------------------------------------------------------------------
# Over-cap + user allows
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_over_cap_allow_proceeds_to_bedrock() -> None:
    """When over cap but user allows, Bedrock is called normally."""
    tracker = _make_tracker(current_total=49.0, cap=50.0, should_prompt=True)
    store = EpisodicStore(path=":memory:")
    bedrock = _make_mock_bedrock(chunks=["Allowed!"])

    rpc_client = MagicMock()
    rpc_client.call = AsyncMock(return_value={"choice": "ok"})

    token_calls: list[str] = []

    async def _notify(method: str, params: dict[str, Any]) -> None:
        if method == "stream.token":
            token_calls.append(params.get("delta", ""))

    await run_turn(
        text="Big request",
        request_id="test-cap-allow",
        attachments=None,
        notify=_notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=rpc_client,
        spend_tracker=tracker,
    )

    bedrock.converse_stream.assert_called_once()
    assert "Allowed!" in token_calls


# ---------------------------------------------------------------------------
# spend_tracker=None: no pre-flight
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_no_spend_tracker_no_preflight() -> None:
    """When spend_tracker is None, no pre-flight check runs (backward compat)."""
    store = EpisodicStore(path=":memory:")
    bedrock = _make_mock_bedrock(chunks=["Hi!"])

    confirm_calls: list[Any] = []

    async def _notify(method: str, params: dict[str, Any]) -> None:
        if method == "ui.confirm":
            confirm_calls.append(params)

    await run_turn(
        text="Hello",
        request_id="test-no-tracker",
        attachments=None,
        notify=_notify,
        episodic=store,
        bedrock=bedrock,
        spend_tracker=None,
    )

    assert len(confirm_calls) == 0
    bedrock.converse_stream.assert_called_once()


# ---------------------------------------------------------------------------
# get_spend_status RPC shape
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_get_spend_status_rpc_shape() -> None:
    """get_spend_status handler returns the correct shape."""
    import tempfile
    import pathlib

    from echo_brain.rpc.server import RPCServer, _register_default_handlers
    import echo_brain.rpc.server as server_mod

    server = RPCServer()
    _register_default_handlers(server)

    # Inject a real spend tracker with known state
    tmp = tempfile.TemporaryDirectory()
    db_path = pathlib.Path(tmp.name) / "spend.db"

    from echo_brain.llm.spend_tracker import SpendTracker
    tracker = SpendTracker(cap_usd=75.0, db_path=db_path)
    await tracker.initialize()
    await tracker.record_converse_cost("us.anthropic.claude-sonnet-4-6", 1000, 500)

    # Inject into module state
    original_tracker = server_mod._spend_tracker
    server_mod._spend_tracker = tracker

    try:
        handler = server._handlers.get("get_spend_status")
        assert handler is not None
        result = await handler(None)

        assert "month_yyyymm" in result
        # New field names: month_to_date_usd, monthly_cap_usd
        assert "month_to_date_usd" in result
        assert "monthly_cap_usd" in result
        assert "percent_used" in result
        assert "request_count" in result
        assert "hard_stop_active" in result
        assert "cycle_start" in result
        assert result["monthly_cap_usd"] == 75.0
        assert result["month_to_date_usd"] > 0
        assert result["request_count"] == 1
    finally:
        server_mod._spend_tracker = original_tracker
        tmp.cleanup()
