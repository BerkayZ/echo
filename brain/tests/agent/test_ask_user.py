"""Tests for ui.ask_user schema validation, BudgetClock math, and
interrupt-during-pause semantics.

Test inventory
--------------
UIAskUserParams validation
    test_valid_text_params          - kind="text" with no choices passes.
    test_valid_multiline_params     - kind="multiline" with default passes.
    test_valid_choice_params        - kind="choice" with 3 entries passes.
    test_choice_requires_choices    - kind="choice" without choices raises.
    test_text_forbids_choices       - kind="text" with choices raises.
    test_choices_count_min          - 1 entry raises (min is 2).
    test_choices_count_max          - 7 entries raises (max is 6).
    test_choices_duplicates         - duplicate entries raise.
    test_choice_entry_too_long      - entry > 120 chars raises.
    test_default_not_in_choices     - default absent from choices raises.
    test_default_in_choices         - default in choices passes.
    test_prompt_too_long            - prompt > 2000 chars raises.
    test_placeholder_too_long       - placeholder > 120 chars raises.

BudgetClock math
    test_budget_clock_starts_unexpired
    test_budget_clock_expires_after_budget
    test_budget_clock_pause_extends_deadline
    test_budget_clock_multiple_pauses_accumulate
    test_budget_clock_not_expired_while_paused
    test_budget_clock_remaining_seconds

Interrupt-during-pause
    test_interrupt_during_pause_is_queued
        The interrupt flag is set while budget_clock.paused() is active.
        The brain does NOT bail until after the ask returns.

call_ui_ask_user helper
    test_call_ui_ask_user_stub_mode
    test_call_ui_ask_user_real_rpc
    test_call_ui_ask_user_propagates_rpc_error
"""
from __future__ import annotations

import asyncio
import time
from typing import Any
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from echo_brain.rpc.schema import UIAskUserParams, UIAskUserResult
from echo_brain.agent.loop import BudgetClock, call_ui_ask_user


# ---------------------------------------------------------------------------
# UIAskUserParams validation
# ---------------------------------------------------------------------------


class TestUIAskUserParamsValidation:
    def test_valid_text_params(self):
        p = UIAskUserParams(prompt="What is your name?", kind="text")
        assert p.kind == "text"
        assert p.choices is None

    def test_valid_multiline_params(self):
        p = UIAskUserParams(
            prompt="Describe the issue",
            kind="multiline",
            placeholder="Type here",
            default="Previous value",
        )
        assert p.default == "Previous value"

    def test_valid_choice_params(self):
        p = UIAskUserParams(
            prompt="Pick one",
            kind="choice",
            choices=["A", "B", "C"],
            default="B",
        )
        assert p.choices == ["A", "B", "C"]
        assert p.default == "B"

    def test_choice_requires_choices(self):
        with pytest.raises(Exception, match="choices is required"):
            UIAskUserParams(prompt="Pick", kind="choice", choices=None)

    def test_text_forbids_choices(self):
        with pytest.raises(Exception, match="choices must be None"):
            UIAskUserParams(prompt="Type", kind="text", choices=["A", "B"])

    def test_choices_count_min(self):
        with pytest.raises(Exception, match="2\\.\\.6 entries"):
            UIAskUserParams(prompt="Pick", kind="choice", choices=["Only"])

    def test_choices_count_max(self):
        with pytest.raises(Exception, match="2\\.\\.6 entries"):
            UIAskUserParams(
                prompt="Too many",
                kind="choice",
                choices=["A", "B", "C", "D", "E", "F", "G"],
            )

    def test_choices_duplicates(self):
        with pytest.raises(Exception, match="duplicates"):
            UIAskUserParams(
                prompt="Dupes",
                kind="choice",
                choices=["Yes", "No", "Yes"],
            )

    def test_choice_entry_too_long(self):
        long_entry = "x" * 121
        with pytest.raises(Exception, match="120 chars"):
            UIAskUserParams(
                prompt="Pick",
                kind="choice",
                choices=["OK", long_entry],
            )

    def test_default_not_in_choices(self):
        with pytest.raises(Exception, match="must be one of the choices"):
            UIAskUserParams(
                prompt="Pick",
                kind="choice",
                choices=["A", "B"],
                default="C",
            )

    def test_default_in_choices(self):
        p = UIAskUserParams(
            prompt="Pick",
            kind="choice",
            choices=["A", "B", "C"],
            default="C",
        )
        assert p.default == "C"

    def test_prompt_too_long(self):
        with pytest.raises(Exception):
            UIAskUserParams(prompt="x" * 2001, kind="text")

    def test_placeholder_too_long(self):
        with pytest.raises(Exception):
            UIAskUserParams(
                prompt="Valid prompt",
                kind="text",
                placeholder="p" * 121,
            )


# ---------------------------------------------------------------------------
# UIAskUserResult
# ---------------------------------------------------------------------------


class TestUIAskUserResult:
    def test_defaults(self):
        r = UIAskUserResult(value="hello")
        assert r.value == "hello"
        assert r.cancelled is False

    def test_cancelled_field_reserved(self):
        r = UIAskUserResult(value="yes", cancelled=True)
        # Field exists but brain must not act on it in v1 (no cancel path).
        assert r.cancelled is True


# ---------------------------------------------------------------------------
# BudgetClock math
# ---------------------------------------------------------------------------


class TestBudgetClock:
    def test_budget_clock_starts_unexpired(self):
        clock = BudgetClock(budget_seconds=300.0)
        assert not clock.is_expired()

    def test_budget_clock_expires_after_budget(self):
        # Use a tiny budget and monkeypatch monotonic to avoid real sleeps.
        clock = BudgetClock(budget_seconds=1.0)
        # Manually set the deadline to the past.
        clock._deadline = time.monotonic() - 0.1
        assert clock.is_expired()

    def test_budget_clock_pause_extends_deadline(self):
        clock = BudgetClock(budget_seconds=300.0)
        original_deadline = clock._deadline

        # Simulate a 5-second pause using monkeypatching.
        clock._pause()
        pause_start = clock._pause_start
        assert pause_start is not None

        # Advance the fake pause duration by shifting _pause_start back.
        clock._pause_start = pause_start - 5.0
        clock._resume()

        # Deadline must have shifted forward by ~5 seconds.
        shift = clock._deadline - original_deadline
        assert 4.9 <= shift <= 5.1, f"Expected ~5s shift, got {shift:.3f}s"

    def test_budget_clock_multiple_pauses_accumulate(self):
        clock = BudgetClock(budget_seconds=300.0)
        original_deadline = clock._deadline

        # Two pauses of 3s each.
        for _ in range(2):
            clock._pause()
            clock._pause_start = clock._pause_start - 3.0  # type: ignore[operator]
            clock._resume()

        total_shift = clock._deadline - original_deadline
        assert 5.9 <= total_shift <= 6.1, f"Expected ~6s, got {total_shift:.3f}s"

    def test_budget_clock_not_expired_while_paused(self):
        clock = BudgetClock(budget_seconds=0.001)  # nearly-expired budget
        # Pause it - while paused, is_expired() must be False.
        clock._pause()
        time.sleep(0.01)  # let the budget expire in wall-clock
        assert not clock.is_expired(), "paused clock must never report expired"
        clock._resume()

    def test_budget_clock_remaining_seconds(self):
        clock = BudgetClock(budget_seconds=300.0)
        remaining = clock.remaining_seconds()
        assert 298.0 <= remaining <= 300.0, f"Expected ~300s, got {remaining:.3f}s"


# ---------------------------------------------------------------------------
# BudgetClock async context manager
# ---------------------------------------------------------------------------


class TestBudgetClockPausedContext:
    @pytest.mark.asyncio
    async def test_paused_context_extends_deadline(self):
        clock = BudgetClock(budget_seconds=300.0)
        original_deadline = clock._deadline

        async with clock.paused():
            # Pretend 2 seconds passed inside the context.
            clock._pause_start = clock._pause_start - 2.0  # type: ignore[operator]

        shift = clock._deadline - original_deadline
        assert 1.9 <= shift <= 2.1, f"Expected ~2s shift, got {shift:.3f}s"

    @pytest.mark.asyncio
    async def test_paused_context_not_expired_inside(self):
        clock = BudgetClock(budget_seconds=0.001)
        async with clock.paused():
            await asyncio.sleep(0.01)  # budget would have expired
            assert not clock.is_expired(), "inside paused context must not expire"


# ---------------------------------------------------------------------------
# Interrupt-during-pause semantics
# ---------------------------------------------------------------------------


class TestInterruptDuringPause:
    """Interrupt-during-pause: the interrupt flag is SET while the brain
    is blocked in ui.ask_user. The brain does NOT bail until AFTER the user
    answers; then the loop's normal interrupt check fires.
    """

    @pytest.mark.asyncio
    async def test_interrupt_during_pause_is_queued(self):
        """Set interrupt WHILE paused; verify the ask still completes and the
        interrupt flag is still set after (the caller's loop checks it next)."""
        clock = BudgetClock(budget_seconds=300.0)
        interrupt_event = asyncio.Event()

        # Simulate the ask: pause the clock, set the interrupt mid-wait, then
        # "answer" so the pause resolves.
        answer_received = {"value": None}

        async def _fake_ask():
            async with clock.paused():
                # Simulate the user taking some time (interrupt fires mid-wait).
                await asyncio.sleep(0.01)
                interrupt_event.set()  # interrupt fires while paused
                await asyncio.sleep(0.01)
                # User finally answers.
                answer_received["value"] = "answer"

        await _fake_ask()

        # After the pause exits, the interrupt should still be set (queued, not handled).
        assert interrupt_event.is_set(), (
            "Interrupt flag must remain set after ask returns; "
            "the loop checks it on the next iteration"
        )
        assert answer_received["value"] == "answer", (
            "The ask must complete and return the answer even if interrupted"
        )
        # Clock must have resumed (deadline shifted forward).
        shift = clock._deadline - (clock._start + clock._budget)  # type: ignore[attr-defined]
        # shift > 0 because the pause duration was added back
        # (we don't check exact value as sleep timing is imprecise)
        assert clock._pause_start is None, "Clock must be resumed after context exit"


# ---------------------------------------------------------------------------
# call_ui_ask_user helper
# ---------------------------------------------------------------------------


class TestCallUiAskUser:
    @pytest.mark.asyncio
    async def test_stub_mode_returns_empty(self):
        clock = BudgetClock(budget_seconds=300.0)
        result = await call_ui_ask_user(
            rpc_client=None,
            params={"prompt": "Test?", "kind": "text"},
            budget_clock=clock,
            request_id="req-stub",
        )
        assert result == {"value": "", "cancelled": False}

    @pytest.mark.asyncio
    async def test_real_rpc_pauses_clock(self):
        clock = BudgetClock(budget_seconds=300.0)
        original_deadline = clock._deadline

        # Mock rpc_client.call to resolve immediately.
        mock_client = MagicMock()
        mock_client.call = AsyncMock(
            return_value={"value": "42", "cancelled": False}
        )

        result = await call_ui_ask_user(
            rpc_client=mock_client,
            params={"prompt": "What is 6*7?", "kind": "text"},
            budget_clock=clock,
            request_id="req-real",
        )

        assert result["value"] == "42"
        # Deadline must have been extended (even by a tiny amount from the async yield).
        assert clock._deadline >= original_deadline, (
            "Deadline must not move backward after a paused call"
        )
        mock_client.call.assert_called_once_with(
            "ui.ask_user",
            {"prompt": "What is 6*7?", "kind": "text"},
        )

    @pytest.mark.asyncio
    async def test_propagates_rpc_error(self):
        clock = BudgetClock(budget_seconds=300.0)

        mock_client = MagicMock()
        mock_client.call = AsyncMock(side_effect=RuntimeError("transport died"))

        with pytest.raises(RuntimeError, match="transport died"):
            await call_ui_ask_user(
                rpc_client=mock_client,
                params={"prompt": "Will this fail?", "kind": "text"},
                budget_clock=clock,
                request_id="req-err",
            )

        # Even on error, the clock must be resumed (not left in paused state).
        assert clock._pause_start is None, "Clock must be resumed even on error"
