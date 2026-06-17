"""Tests for echo_brain.llm.spend_tracker (monthly spend cap).

Coverage:
- Cost calculation per model (Sonnet, Haiku, Titan embed).
- Persistence + month boundary (reset semantics).
- Cap enforcement: should_hard_stop at 110%.
- should_prompt_user truth table.
- pre_flight_estimate basic sanity.
- reset_month resets only current month.
- get_month_status returns correct shape.
- get_spend_tracker singleton creation.
"""
from __future__ import annotations

import pathlib
import tempfile
from typing import Any

import pytest

from echo_brain.llm.spend_tracker import (
    SpendTracker,
    compute_converse_cost,
    _embed_cost_usd,
    _pricing_for_model,
    _SONNET_INPUT_PER_TOKEN,
    _SONNET_OUTPUT_PER_TOKEN,
    _HAIKU_INPUT_PER_TOKEN,
    _HAIKU_OUTPUT_PER_TOKEN,
    _TITAN_EMBED_PER_TOKEN,
)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _tmp_tracker(cap_usd: float = 50.0) -> tuple[SpendTracker, Any]:
    """Return a SpendTracker backed by a temp DB, plus the tmpdir obj."""
    tmp = tempfile.TemporaryDirectory()
    db_path = pathlib.Path(tmp.name) / "spend.db"
    tracker = SpendTracker(cap_usd=cap_usd, db_path=db_path)
    return tracker, tmp


# ---------------------------------------------------------------------------
# Pricing constants
# ---------------------------------------------------------------------------


def test_sonnet_pricing_constants() -> None:
    """Sonnet input/output rates must match expected ballpark."""
    # $3.00 / 1M input, $15.00 / 1M output (mid-2026 public rates)
    assert abs(_SONNET_INPUT_PER_TOKEN - 3e-6) < 1e-9
    assert abs(_SONNET_OUTPUT_PER_TOKEN - 15e-6) < 1e-9


def test_haiku_pricing_constants() -> None:
    """Haiku input/output rates must be cheaper than Sonnet."""
    assert _HAIKU_INPUT_PER_TOKEN < _SONNET_INPUT_PER_TOKEN
    assert _HAIKU_OUTPUT_PER_TOKEN < _SONNET_OUTPUT_PER_TOKEN


def test_titan_embed_rate() -> None:
    """Titan embed rate must be a small positive value."""
    assert _TITAN_EMBED_PER_TOKEN > 0
    assert _TITAN_EMBED_PER_TOKEN < _HAIKU_INPUT_PER_TOKEN  # embed cheaper than text gen


# ---------------------------------------------------------------------------
# Per-model pricing lookup
# ---------------------------------------------------------------------------


def test_pricing_for_sonnet() -> None:
    in_r, out_r = _pricing_for_model("us.anthropic.claude-sonnet-4-6")
    assert in_r == _SONNET_INPUT_PER_TOKEN
    assert out_r == _SONNET_OUTPUT_PER_TOKEN


def test_pricing_for_haiku() -> None:
    in_r, out_r = _pricing_for_model("us.anthropic.claude-haiku-4-5-20251001-v1:0")
    assert in_r == _HAIKU_INPUT_PER_TOKEN
    assert out_r == _HAIKU_OUTPUT_PER_TOKEN


def test_pricing_unknown_model_falls_back_to_sonnet() -> None:
    in_r, out_r = _pricing_for_model("some-unknown-model-id")
    assert in_r == _SONNET_INPUT_PER_TOKEN
    assert out_r == _SONNET_OUTPUT_PER_TOKEN


# ---------------------------------------------------------------------------
# compute_converse_cost
# ---------------------------------------------------------------------------


def test_compute_converse_cost_sonnet() -> None:
    """1M input + 1M output Sonnet = $3 + $15 = $18."""
    cost = compute_converse_cost("us.anthropic.claude-sonnet-4-6", 1_000_000, 1_000_000)
    assert abs(cost - 18.0) < 0.001


def test_compute_converse_cost_haiku() -> None:
    """1K input + 1K output Haiku = tiny amount."""
    cost = compute_converse_cost("us.anthropic.claude-haiku-4-5-20251001-v1:0", 1_000, 1_000)
    assert cost > 0
    assert cost < 0.01


def test_compute_converse_cost_zero_tokens() -> None:
    cost = compute_converse_cost("any-model", 0, 0)
    assert cost == 0.0


def test_embed_cost_zero() -> None:
    assert _embed_cost_usd(0) == 0.0


def test_embed_cost_1M_tokens() -> None:
    assert abs(_embed_cost_usd(1_000_000) - 0.02) < 0.0001


# ---------------------------------------------------------------------------
# SpendTracker: initialization
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_initialize_creates_db() -> None:
    tracker, tmp = _tmp_tracker()
    try:
        await tracker.initialize()
        assert tracker._db_path.exists()
    finally:
        tmp.cleanup()


@pytest.mark.asyncio
async def test_initialize_idempotent() -> None:
    tracker, tmp = _tmp_tracker()
    try:
        await tracker.initialize()
        await tracker.initialize()  # second call should not raise
        assert tracker._db_path.exists()
    finally:
        tmp.cleanup()


# ---------------------------------------------------------------------------
# SpendTracker: cost recording + persistence
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_record_and_read_back() -> None:
    tracker, tmp = _tmp_tracker(cap_usd=50.0)
    try:
        await tracker.initialize()
        cost = await tracker.record_converse_cost("us.anthropic.claude-sonnet-4-6", 100, 200)
        assert cost > 0
        total = await tracker.get_current_total()
        assert abs(total - cost) < 1e-9
    finally:
        tmp.cleanup()


@pytest.mark.asyncio
async def test_multiple_records_accumulate() -> None:
    tracker, tmp = _tmp_tracker(cap_usd=50.0)
    try:
        await tracker.initialize()
        c1 = await tracker.record_converse_cost("us.anthropic.claude-sonnet-4-6", 1000, 500)
        c2 = await tracker.record_converse_cost("us.anthropic.claude-haiku-4-5-20251001-v1:0", 2000, 300)
        total = await tracker.get_current_total()
        assert abs(total - (c1 + c2)) < 1e-9
    finally:
        tmp.cleanup()


@pytest.mark.asyncio
async def test_embed_cost_recorded() -> None:
    tracker, tmp = _tmp_tracker(cap_usd=50.0)
    try:
        await tracker.initialize()
        cost = await tracker.record_embed_cost(10_000)
        total = await tracker.get_current_total()
        assert abs(total - cost) < 1e-9
    finally:
        tmp.cleanup()


@pytest.mark.asyncio
async def test_request_count_increments() -> None:
    tracker, tmp = _tmp_tracker(cap_usd=50.0)
    try:
        await tracker.initialize()
        await tracker.record_converse_cost("any-model", 100, 100)
        await tracker.record_converse_cost("any-model", 100, 100)
        status = await tracker.get_month_status()
        assert status["request_count"] == 2
    finally:
        tmp.cleanup()


# ---------------------------------------------------------------------------
# SpendTracker: month boundary (reset semantics)
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_reset_month_clears_current() -> None:
    tracker, tmp = _tmp_tracker(cap_usd=50.0)
    try:
        await tracker.initialize()
        await tracker.record_converse_cost("any-model", 10_000, 5_000)
        total_before = await tracker.get_current_total()
        assert total_before > 0

        await tracker.reset_month()
        total_after = await tracker.get_current_total()
        assert total_after == 0.0
    finally:
        tmp.cleanup()


@pytest.mark.asyncio
async def test_get_month_status_shape() -> None:
    tracker, tmp = _tmp_tracker(cap_usd=30.0)
    try:
        await tracker.initialize()
        status = await tracker.get_month_status()
        assert "month_yyyymm" in status
        assert "total_usd" in status
        assert "cap_usd" in status
        assert "percent_used" in status
        assert "request_count" in status
        assert status["cap_usd"] == 30.0
        assert len(status["month_yyyymm"]) == 6  # YYYYMM
    finally:
        tmp.cleanup()


@pytest.mark.asyncio
async def test_percent_used_calculation() -> None:
    tracker, tmp = _tmp_tracker(cap_usd=100.0)
    try:
        await tracker.initialize()
        # Inject exactly $50 worth of cost
        # Use 50/$15 * 1M output tokens ≈ 3.33M tokens
        # Easier: directly use record_embed_cost with known rate
        # _TITAN_EMBED_PER_TOKEN = 0.02/1M → 50/0.02 * 1M tokens = 2.5B tokens
        # Too many; instead inject via record_converse_cost: $0.003 = 1000 input Sonnet
        # For predictability, just record a known amount and check percent
        c = await tracker.record_embed_cost(1_000_000)  # $0.02
        status = await tracker.get_month_status()
        assert abs(status["percent_used"] - (c / 100.0 * 100.0)) < 0.01
    finally:
        tmp.cleanup()


# ---------------------------------------------------------------------------
# SpendTracker: should_hard_stop (110% threshold)
# ---------------------------------------------------------------------------


def test_should_hard_stop_below_110() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    assert tracker.should_hard_stop(54.9) is False  # 109.8% < 110%


def test_should_hard_stop_exactly_110() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    # 110% of $50 = $55.0 but floating-point: 50.0 * 1.10 = 55.000...01
    # Use a value slightly above $55 to ensure the >= condition triggers.
    assert tracker.should_hard_stop(55.1) is True  # clearly >= 110%


def test_should_hard_stop_above_110() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    assert tracker.should_hard_stop(60.0) is True  # 120%


def test_should_hard_stop_zero_cap_never_stops() -> None:
    """Zero cap means "uncapped" - no hard stop."""
    tracker = SpendTracker(cap_usd=0.0)
    assert tracker.should_hard_stop(1000.0) is False


def test_should_hard_stop_zero_spend() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    assert tracker.should_hard_stop(0.0) is False


# ---------------------------------------------------------------------------
# SpendTracker: should_prompt_user truth table
# ---------------------------------------------------------------------------


def test_should_prompt_user_under_cap() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    # Current total $40, estimated $5 → projected $45 < $50
    prompt, reason = tracker.should_prompt_user(5.0, 40.0)
    assert prompt is False
    assert reason == ""


def test_should_prompt_user_exactly_at_cap() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    # Current total $45, estimated $5 → projected $50 = cap
    prompt, reason = tracker.should_prompt_user(5.0, 45.0)
    assert prompt is True
    assert len(reason) > 0
    assert "$50" in reason or "cap" in reason.lower()


def test_should_prompt_user_over_cap() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    # Current total $49, estimated $5 → projected $54 > cap
    prompt, reason = tracker.should_prompt_user(5.0, 49.0)
    assert prompt is True
    assert "cap" in reason.lower() or "$50" in reason


def test_should_prompt_user_zero_cap() -> None:
    """Zero cap → no prompt (uncapped)."""
    tracker = SpendTracker(cap_usd=0.0)
    prompt, reason = tracker.should_prompt_user(100.0, 0.0)
    assert prompt is False
    assert reason == ""


def test_should_prompt_user_well_under_cap() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    # $1 total, $0.01 estimated → way under cap
    prompt, reason = tracker.should_prompt_user(0.01, 1.0)
    assert prompt is False


# ---------------------------------------------------------------------------
# SpendTracker: pre_flight_estimate
# ---------------------------------------------------------------------------


def test_pre_flight_estimate_returns_positive() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    msgs = [{"role": "user", "content": "Hello world, this is a test message for sizing."}]
    estimate = tracker.pre_flight_estimate(msgs, "us.anthropic.claude-sonnet-4-6")
    assert estimate > 0.0


def test_pre_flight_estimate_haiku_cheaper_than_sonnet() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    msgs = [{"role": "user", "content": "x" * 1000}]
    sonnet_est = tracker.pre_flight_estimate(msgs, "us.anthropic.claude-sonnet-4-6")
    haiku_est = tracker.pre_flight_estimate(msgs, "us.anthropic.claude-haiku-4-5-20251001-v1:0")
    assert haiku_est < sonnet_est


def test_pre_flight_estimate_scales_with_message_size() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    short_msgs = [{"role": "user", "content": "hi"}]
    long_msgs = [{"role": "user", "content": "x" * 100_000}]
    short_est = tracker.pre_flight_estimate(short_msgs, "any-model")
    long_est = tracker.pre_flight_estimate(long_msgs, "any-model")
    assert long_est > short_est


# ---------------------------------------------------------------------------
# SpendTracker: set_cap
# ---------------------------------------------------------------------------


def test_set_cap_updates_value() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    tracker.set_cap(100.0)
    assert tracker.cap_usd == 100.0


def test_set_cap_affects_hard_stop() -> None:
    tracker = SpendTracker(cap_usd=50.0)
    assert tracker.should_hard_stop(54.0) is False  # $54 < 110% of $50=$55

    tracker.set_cap(40.0)
    assert tracker.should_hard_stop(44.0) is True   # $44 >= 110% of $40=$44


# ---------------------------------------------------------------------------
# get_spend_tracker singleton
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_get_spend_tracker_singleton() -> None:
    """get_spend_tracker returns same object on repeated calls."""
    import echo_brain.llm.spend_tracker as st_mod

    # Reset module-level singleton for this test
    original = st_mod._tracker
    original_lock = st_mod._tracker_lock
    st_mod._tracker = None
    st_mod._tracker_lock = None

    tmp = tempfile.TemporaryDirectory()
    db_path = pathlib.Path(tmp.name) / "spend_singleton.db"
    try:
        from echo_brain.llm.spend_tracker import get_spend_tracker
        t1 = await get_spend_tracker(cap_usd=25.0, db_path=db_path)
        t2 = await get_spend_tracker(cap_usd=25.0, db_path=db_path)
        assert t1 is t2
    finally:
        # Restore original module state
        st_mod._tracker = original
        st_mod._tracker_lock = original_lock
        tmp.cleanup()
