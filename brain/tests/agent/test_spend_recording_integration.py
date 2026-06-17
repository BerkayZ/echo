"""Integration tests proving spend-tracking wiring in run_turn end-to-end.

Bug context: before the fix, no production code called
SpendTracker.record_converse_cost after a Bedrock
turn.  All unit tests in test_spend_tracker.py called the tracker directly,
so the wiring gap was invisible to CI.  These tests go through run_turn itself
to prevent regression.

Cost flow (per loop.py _run_turn_inner):
    Bedrock call → bedrock.last_usage set by stream iterator →
    loop reads last_usage → calls spend_tracker.record_converse_cost() →
    resets bedrock.last_usage = None

Sonnet 4.x pricing (from spend_tracker.py):
    Input  $3.00 / 1M tokens  →  $3e-6 / token
    Output $15.00 / 1M tokens →  $15e-6 / token

Expected cost for 1000 input + 500 output:
    1000 × $3/1M  + 500 × $15/1M  =  $0.003 + $0.0075  =  $0.0105
"""
from __future__ import annotations

import pathlib
import tempfile
from typing import Any
from unittest.mock import AsyncMock, MagicMock

import pytest

from echo_brain.agent.loop import run_turn
from echo_brain.context.episodic import EpisodicStore
from echo_brain.llm.spend_tracker import SpendTracker, SpendTrackerError


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

_SONNET_MODEL_ID = "us.anthropic.claude-sonnet-4-6"

# Expected cost for 1000 input + 500 output tokens at Sonnet pricing
_EXPECTED_COST_1000_500 = 1000 * (3.00 / 1_000_000) + 500 * (15.00 / 1_000_000)


def _real_tracker(cap_usd: float = 50.0) -> tuple[SpendTracker, tempfile.TemporaryDirectory]:  # type: ignore[type-arg]
    """Return a real SpendTracker backed by a fresh tmp SQLite DB."""
    tmp = tempfile.TemporaryDirectory()
    db_path = pathlib.Path(tmp.name) / "spend.db"
    tracker = SpendTracker(cap_usd=cap_usd, db_path=db_path)
    return tracker, tmp


def _make_bedrock_mock(
    usage: dict[str, int] | None = None,
    tool_call_iterations: list[dict[str, int]] | None = None,
) -> MagicMock:
    """Build a BedrockClient mock whose converse_stream:
    - Yields a minimal text response (end_turn).
    - Sets self.last_usage before the generator exits so the loop can read it.

    Args:
        usage: Token usage for a single-iteration turn.
               Default: {"inputTokens": 1000, "outputTokens": 500}.
        tool_call_iterations: If given, a list of per-iteration usage dicts.
            First dict drives a tool-use iteration, last drives end_turn.
            Overrides `usage`.
    """
    bedrock = MagicMock()
    bedrock._model_id = _SONNET_MODEL_ID
    bedrock.estimate_cost.return_value = None
    bedrock.count_tokens.return_value = 10
    # Start with no usage set (mirrors real BedrockClient on init)
    bedrock.last_usage = None

    _default_usage = usage or {"inputTokens": 1000, "outputTokens": 500}

    if tool_call_iterations is None:
        # Single-iteration: text response + end_turn
        async def _stream_one(*args: Any, **kwargs: Any) -> Any:
            async def _gen() -> Any:
                yield {
                    "contentBlockDelta": {
                        "contentBlockIndex": 0,
                        "delta": {"text": "Hello from Echo!"},
                    }
                }
                yield {"messageStop": {"stopReason": "end_turn"}}
                # Simulate what real BedrockClient._iter() does: set last_usage
                # on the BedrockClient instance before iteration ends.
                bedrock.last_usage = _default_usage

            return _gen()

        bedrock.converse_stream = AsyncMock(side_effect=_stream_one)
    else:
        # Multi-iteration: each dict in tool_call_iterations drives one call.
        # Iterations before the last yield a tool_use block; the last yields text.
        _call_index: list[int] = [0]

        async def _stream_multi(*args: Any, **kwargs: Any) -> Any:
            idx = _call_index[0]
            _call_index[0] += 1
            iter_usage = tool_call_iterations[idx]
            is_last = idx == len(tool_call_iterations) - 1

            async def _gen() -> Any:
                if not is_last:
                    # Emit a tool_use block so the loop issues a tool call
                    yield {
                        "contentBlockStart": {
                            "contentBlockIndex": 0,
                            "start": {
                                "toolUse": {
                                    "toolUseId": f"tool-{idx}",
                                    "name": "screen_capture",  # unknown → Swift stub
                                }
                            },
                        }
                    }
                    yield {
                        "contentBlockStop": {"contentBlockIndex": 0}
                    }
                    yield {"messageStop": {"stopReason": "tool_use"}}
                else:
                    yield {
                        "contentBlockDelta": {
                            "contentBlockIndex": 0,
                            "delta": {"text": "Done!"},
                        }
                    }
                    yield {"messageStop": {"stopReason": "end_turn"}}
                # Set last_usage after each iteration (mirrors real client)
                bedrock.last_usage = iter_usage

            return _gen()

        bedrock.converse_stream = AsyncMock(side_effect=_stream_multi)

    return bedrock


async def _silent_notify(method: str, params: dict[str, Any]) -> None:
    """Absorb all notifications (stream.token, stream.done, etc.)."""


# ---------------------------------------------------------------------------
# Test 1: cost recorded after a single user turn
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_converse_cost_recorded_after_user_turn() -> None:
    """run_turn must call record_converse_cost and the tracker DB must reflect
    the expected Sonnet cost for 1000 input + 500 output tokens.

    Asserts:
    - total_usd > 0 after the turn.
    - total_usd == $0.0105 (Sonnet pricing: 1000×$3/1M + 500×$15/1M).
    - bedrock.last_usage is None after the turn (double-count guard).
    """
    tracker, tmp = _real_tracker(cap_usd=50.0)
    await tracker.initialize()

    bedrock = _make_bedrock_mock(usage={"inputTokens": 1000, "outputTokens": 500})
    store = EpisodicStore(path=":memory:")

    await run_turn(
        text="Hello Echo",
        request_id="test-cost-recording-001",
        attachments=None,
        notify=_silent_notify,
        episodic=store,
        bedrock=bedrock,
        spend_tracker=tracker,
    )

    status = await tracker.get_month_status()

    # Cost must be positive - proves record_converse_cost was called
    assert status["total_usd"] > 0, (
        "SpendTracker.record_converse_cost was never called: total_usd is 0"
    )

    # Exact cost check - pins the pricing math
    assert status["total_usd"] == pytest.approx(_EXPECTED_COST_1000_500, rel=1e-9), (
        f"Expected ${_EXPECTED_COST_1000_500:.6f}, got ${status['total_usd']:.6f}"
    )

    # last_usage reset - prevents double-counting on the next turn
    assert bedrock.last_usage is None, (
        "bedrock.last_usage was not cleared after the turn; double-count risk"
    )

    tmp.cleanup()


# ---------------------------------------------------------------------------
# Test 2: each Bedrock call in a multi-iteration turn is recorded separately
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_multi_iteration_turn_records_each_call() -> None:
    """A turn with two Bedrock iterations (tool call then end_turn) must record
    costs for BOTH calls, not just the last one.

    Setup: first iteration uses 2000 in / 100 out; second uses 500 in / 200 out.
    Expected total = (2000×$3/1M + 100×$15/1M) + (500×$3/1M + 200×$15/1M)
                   = $0.0075 + $0.0045 = $0.012 (Sonnet pricing).

    Asserts:
    - request_count == 2 (two separate record_converse_cost calls).
    - total_usd matches sum of both iterations' costs.
    """
    iter1_usage = {"inputTokens": 2000, "outputTokens": 100}
    iter2_usage = {"inputTokens": 500, "outputTokens": 200}
    expected_cost = (
        (2000 * 3.00 / 1_000_000 + 100 * 15.00 / 1_000_000)
        + (500 * 3.00 / 1_000_000 + 200 * 15.00 / 1_000_000)
    )

    tracker, tmp = _real_tracker(cap_usd=50.0)
    await tracker.initialize()

    bedrock = _make_bedrock_mock(
        tool_call_iterations=[iter1_usage, iter2_usage],
    )
    store = EpisodicStore(path=":memory:")

    await run_turn(
        text="Run a tool then respond",
        request_id="test-cost-multi-iter-001",
        attachments=None,
        notify=_silent_notify,
        episodic=store,
        bedrock=bedrock,
        spend_tracker=tracker,
    )

    status = await tracker.get_month_status()

    # Two separate Converse calls → two record_converse_cost calls
    assert status["request_count"] == 2, (
        f"Expected 2 recorded calls (one per Bedrock iteration), "
        f"got {status['request_count']}"
    )

    # Total must equal sum of both iterations
    assert status["total_usd"] == pytest.approx(expected_cost, rel=1e-9), (
        f"Expected ${expected_cost:.6f}, got ${status['total_usd']:.6f}"
    )

    tmp.cleanup()


# ---------------------------------------------------------------------------
# Test 3: tracker failure does not break the turn
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_tracker_failure_does_not_break_turn() -> None:
    """If record_converse_cost raises SpendTrackerError, the turn must still
    complete successfully.  The exception must be swallowed, not re-raised.

    Asserts:
    - stream.done fires exactly once (turn completes).
    - The final_text in stream.done is non-empty (Bedrock text was returned).
    - No exception propagates out of run_turn.
    """
    # Build a SpendTracker whose record_converse_cost always raises
    tracker = MagicMock(spec=SpendTracker)
    tracker.cap_usd = 50.0
    tracker.get_current_total = AsyncMock(return_value=0.0)
    tracker.should_hard_stop = MagicMock(return_value=False)
    tracker.pre_flight_estimate = MagicMock(return_value=0.001)
    tracker.should_prompt_user = MagicMock(return_value=(False, ""))
    tracker.record_converse_cost = AsyncMock(
        side_effect=SpendTrackerError("DB locked - simulated failure")
    )

    bedrock = _make_bedrock_mock(usage={"inputTokens": 100, "outputTokens": 50})
    store = EpisodicStore(path=":memory:")

    done_calls: list[dict[str, Any]] = []

    async def _notify(method: str, params: dict[str, Any]) -> None:
        if method == "stream.done":
            done_calls.append(params)

    # Must not raise even though the tracker raises SpendTrackerError
    await run_turn(
        text="Will the turn survive a tracker failure?",
        request_id="test-tracker-failure-001",
        attachments=None,
        notify=_notify,
        episodic=store,
        bedrock=bedrock,
        spend_tracker=tracker,
    )

    # stream.done must fire exactly once (turn completed normally)
    assert len(done_calls) == 1, (
        f"Expected exactly 1 stream.done, got {len(done_calls)}"
    )

    # The final text must be present (Bedrock response reached the caller)
    final_text = done_calls[0].get("final_text", "")
    assert len(final_text) > 0, (
        "final_text is empty - tracker failure appears to have broken the turn"
    )


# ---------------------------------------------------------------------------
# Test 4: get_spend_status RPC reflects cost recorded via run_turn
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_get_spend_status_rpc_reflects_recorded_cost() -> None:
    """After run_turn records a cost, the get_spend_status RPC handler must
    return a non-zero month_to_date_usd and a non-zero percent_used.

    This is the proof that the Swift Settings pane *would* see a non-zero value,
    which is exactly the user-facing bug that was fixed.

    Setup:
    - Inject a real SpendTracker into server_mod._spend_tracker.
    - Run run_turn through the mock so record_converse_cost is called.
    - Call the get_spend_status handler directly (no sockets needed).
    - Assert month_to_date_usd > 0 and percent_used > 0.
    """
    import echo_brain.rpc.server as server_mod
    from echo_brain.rpc.server import RPCServer, _register_default_handlers

    # Build a real tracker and wire it into the module singleton slot
    tracker, tmp = _real_tracker(cap_usd=50.0)
    await tracker.initialize()

    original_tracker = server_mod._spend_tracker
    server_mod._spend_tracker = tracker

    try:
        bedrock = _make_bedrock_mock(usage={"inputTokens": 1000, "outputTokens": 500})
        store = EpisodicStore(path=":memory:")

        # Run a full turn - this is what calls record_converse_cost
        await run_turn(
            text="What is 2+2?",
            request_id="test-rpc-spend-status-001",
            attachments=None,
            notify=_silent_notify,
            episodic=store,
            bedrock=bedrock,
            spend_tracker=tracker,
        )

        # Call get_spend_status handler directly to check what Swift would see
        server = RPCServer()
        _register_default_handlers(server)
        handler = server._handlers.get("get_spend_status")
        assert handler is not None, "get_spend_status handler not registered"

        result = await handler(None)

        # Swift Settings pane requires month_to_date_usd > 0 after a turn
        assert result["month_to_date_usd"] > 0, (
            "get_spend_status returned 0 after a turn - the wiring bug has regressed"
        )

        # percent_used must be non-zero (same root cause as month_to_date_usd)
        assert result["percent_used"] > 0.0, (
            f"percent_used is {result['percent_used']} - expected > 0 after recording cost"
        )

        # Sanity: request_count tracks individual Bedrock calls
        assert result["request_count"] >= 1, (
            f"request_count {result['request_count']} - expected >= 1"
        )

    finally:
        server_mod._spend_tracker = original_tracker
        tmp.cleanup()
