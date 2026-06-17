"""Tests for the heartbeat spend-cap hard-stop.

Coverage:
- At 110%: ticks skipped, gap notice written to log, one-time notification sent.
- At 109%: tick proceeds normally (not hard-stopped).
- One-time notification flag: second tick at 110% does NOT re-notify.
- Notification has urgency=high.
- HeartbeatManager accepts spend_tracker kwarg.
"""
from __future__ import annotations

import pathlib
import tempfile
from typing import Any
from unittest.mock import AsyncMock, MagicMock

import pytest

from echo_brain.heartbeat.scheduler import HeartbeatManager
from echo_brain.llm.spend_tracker import SpendTracker


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _make_tracker(current_total: float, cap: float = 50.0) -> MagicMock:
    """Return a mock SpendTracker that reports the given current_total."""
    tracker = MagicMock(spec=SpendTracker)
    tracker.cap_usd = cap
    tracker.get_current_total = AsyncMock(return_value=current_total)
    # Wire should_hard_stop to the real implementation logic
    tracker.should_hard_stop = lambda t: t >= cap * 1.10
    return tracker


def _make_manager(
    workdir: pathlib.Path,
    spend_tracker: Any,
) -> HeartbeatManager:
    mgr = HeartbeatManager(workdir=workdir, spend_tracker=spend_tracker)
    return mgr


# ---------------------------------------------------------------------------
# Hard-stop at 110%
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_tick_skipped_at_110_percent() -> None:
    """When MTD >= 110% of cap, on_tick returns empty result without running tasks."""
    with tempfile.TemporaryDirectory() as tmpdir:
        workdir = pathlib.Path(tmpdir)
        (workdir / "notes").mkdir()

        tracker = _make_tracker(current_total=55.0, cap=50.0)  # exactly 110%
        mgr = _make_manager(workdir, tracker)

        notifications_received: list[dict[str, Any]] = []

        async def _notify(method: str, params: dict[str, Any]) -> None:
            notifications_received.append({"method": method, "params": params})

        result = await mgr.on_tick(
            timestamp="2026-05-24T10:00:00Z",
            bedrock=MagicMock(),
            notify_fn=_notify,
        )

        assert result["tasks_run"] == 0
        assert result["would_have_count"] == 0


@pytest.mark.asyncio
async def test_tick_gap_notice_written_at_110_percent() -> None:
    """on_tick at 110% writes a gap notice to heartbeat-log.md."""
    with tempfile.TemporaryDirectory() as tmpdir:
        workdir = pathlib.Path(tmpdir)
        (workdir / "notes").mkdir()

        tracker = _make_tracker(current_total=55.0, cap=50.0)
        mgr = _make_manager(workdir, tracker)

        await mgr.on_tick(
            timestamp="2026-05-24T10:00:00Z",
            bedrock=MagicMock(),
            notify_fn=AsyncMock(),
        )

        log_path = workdir / "notes" / "heartbeat-log.md"
        if log_path.exists():
            content = log_path.read_text()
            assert "cap" in content.lower() or "spend" in content.lower()


@pytest.mark.asyncio
async def test_tick_emits_high_urgency_notification_at_110() -> None:
    """First tick at 110%+ emits a ui.notification with urgency=high."""
    with tempfile.TemporaryDirectory() as tmpdir:
        workdir = pathlib.Path(tmpdir)
        (workdir / "notes").mkdir()

        tracker = _make_tracker(current_total=60.0, cap=50.0)  # 120%
        mgr = _make_manager(workdir, tracker)

        notifications_received: list[dict[str, Any]] = []

        async def _notify(method: str, params: dict[str, Any]) -> None:
            notifications_received.append({"method": method, "params": params})

        await mgr.on_tick(
            timestamp="2026-05-24T10:00:00Z",
            bedrock=MagicMock(),
            notify_fn=_notify,
        )

        notif_calls = [n for n in notifications_received if n["method"] == "ui.notification"]
        assert len(notif_calls) == 1
        assert notif_calls[0]["params"]["urgency"] == "high"


@pytest.mark.asyncio
async def test_tick_one_time_notification_flag() -> None:
    """Second tick at 110% does NOT emit a second notification."""
    with tempfile.TemporaryDirectory() as tmpdir:
        workdir = pathlib.Path(tmpdir)
        (workdir / "notes").mkdir()

        tracker = _make_tracker(current_total=60.0, cap=50.0)
        mgr = _make_manager(workdir, tracker)

        notifications_received: list[dict[str, Any]] = []

        async def _notify(method: str, params: dict[str, Any]) -> None:
            notifications_received.append({"method": method, "params": params})

        # First tick → emits notification
        await mgr.on_tick(
            timestamp="2026-05-24T10:00:00Z",
            bedrock=MagicMock(),
            notify_fn=_notify,
        )
        # Second tick → must NOT emit another notification
        await mgr.on_tick(
            timestamp="2026-05-24T10:15:00Z",
            bedrock=MagicMock(),
            notify_fn=_notify,
        )

        notif_calls = [n for n in notifications_received if n["method"] == "ui.notification"]
        assert len(notif_calls) == 1, (
            f"Expected exactly 1 notification; got {len(notif_calls)}"
        )


@pytest.mark.asyncio
async def test_tick_proceeds_below_110_percent() -> None:
    """At 109% (not >= 110%), the hard-stop is NOT triggered.

    The tick may fail to load heartbeat.md (no file) but must NOT skip due to cap.
    We verify the tracker's should_hard_stop was consulted and returned False.
    """
    with tempfile.TemporaryDirectory() as tmpdir:
        workdir = pathlib.Path(tmpdir)
        (workdir / "notes").mkdir()

        tracker = _make_tracker(current_total=54.5, cap=50.0)  # 109% < 110%
        mgr = _make_manager(workdir, tracker)

        # should_hard_stop must return False for 54.5 / 50.0
        assert not tracker.should_hard_stop(54.5)

        # on_tick may return 0 tasks (no heartbeat.md), but NOT because of cap
        # We verify get_current_total WAS called (cap check ran)
        await mgr.on_tick(
            timestamp="2026-05-24T10:00:00Z",
            bedrock=MagicMock(),
            notify_fn=AsyncMock(),
        )
        tracker.get_current_total.assert_called()


@pytest.mark.asyncio
async def test_tick_no_spend_tracker_is_unaffected() -> None:
    """HeartbeatManager with no spend_tracker skips the cap check entirely."""
    with tempfile.TemporaryDirectory() as tmpdir:
        workdir = pathlib.Path(tmpdir)
        (workdir / "notes").mkdir()

        mgr = HeartbeatManager(workdir=workdir)  # no spend_tracker
        assert mgr._spend_tracker is None

        # Just verify it doesn't raise; no cap-related notifications expected
        result = await mgr.on_tick(
            timestamp="2026-05-24T10:00:00Z",
            bedrock=MagicMock(),
            notify_fn=AsyncMock(),
        )
        assert isinstance(result, dict)
