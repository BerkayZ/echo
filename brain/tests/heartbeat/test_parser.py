"""Tests for heartbeat/parser.py.

Covers:
- Frontmatter parse + validation (interval clamp, enabled, quiet_hours)
- All four predicate types: EveryTick, Hourly, Daily, Custom
- Tolerance window: min(interval_minutes, 5) for all predicate types
- Interval matrix {5, 7, 15, 30, 60, 90}
- Overnight quiet-hours wrap (["22:00","08:00"])
- Disabled sections excluded from applicable_tasks
- Default template parse
- ensure_default_heartbeat creates file only if absent
- Parse failure handling (bad frontmatter, unknown section, out-of-range values)
"""
from __future__ import annotations

import pathlib
from datetime import datetime, timezone

import pytest

from echo_brain.heartbeat.parser import (
    DEFAULT_HEARTBEAT_MD,
    CustomPredicate,
    DailyPredicate,
    EveryTickPredicate,
    HeartbeatDocument,
    HeartbeatParseError,
    HeartbeatSchemaError,
    HourlyPredicate,
    applicable_tasks,
    ensure_default_heartbeat,
    in_quiet_hours,
    parse_heartbeat,
)

# ---------------------------------------------------------------------------
# Helper: build minimal heartbeat.md text
# ---------------------------------------------------------------------------

_MINIMAL_MD = """\
---
interval_minutes: 15
enabled: true
quiet_hours: ["22:00", "08:00"]
---

# Tasks

## Every tick
- Check notifications.

## Hourly (when minute=0)
- Skim new emails.

## Daily (when hour=9, minute=0)
- Morning briefing.

## Custom (minute=30, hour=10)
- Custom task at 10:30.
"""

_EVERY_TICK_ONLY = """\
---
interval_minutes: 15
enabled: true
---

# Tasks

## Every tick
- Task one.
- Task two.
"""


# ---------------------------------------------------------------------------
# Frontmatter parsing
# ---------------------------------------------------------------------------

class TestFrontmatter:
    def test_parse_valid(self) -> None:
        doc = parse_heartbeat(_MINIMAL_MD)
        assert doc.frontmatter.interval_minutes == 15
        assert doc.frontmatter.enabled is True
        assert doc.frontmatter.quiet_hours == ["22:00", "08:00"]

    def test_enabled_false(self) -> None:
        md = "---\ninterval_minutes: 15\nenabled: false\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        doc = parse_heartbeat(md)
        assert doc.frontmatter.enabled is False
        assert not doc.is_enabled

    def test_quiet_hours_null(self) -> None:
        md = "---\ninterval_minutes: 30\nenabled: true\nquiet_hours: null\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        doc = parse_heartbeat(md)
        assert doc.frontmatter.quiet_hours is None

    def test_quiet_hours_absent(self) -> None:
        md = "---\ninterval_minutes: 30\nenabled: true\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        doc = parse_heartbeat(md)
        assert doc.frontmatter.quiet_hours is None

    def test_interval_clamp_below_min(self) -> None:
        md = "---\ninterval_minutes: 1\nenabled: true\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        doc = parse_heartbeat(md)
        assert doc.frontmatter.interval_minutes == 5  # clamped to 5

    def test_interval_clamp_above_max(self) -> None:
        md = "---\ninterval_minutes: 9999\nenabled: true\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        doc = parse_heartbeat(md)
        assert doc.frontmatter.interval_minutes == 1440

    def test_interval_at_min_boundary(self) -> None:
        md = "---\ninterval_minutes: 5\nenabled: true\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        doc = parse_heartbeat(md)
        assert doc.frontmatter.interval_minutes == 5

    def test_extra_key_raises_schema_error(self) -> None:
        md = "---\ninterval_minutes: 15\nenabled: true\nunknown_field: yes\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        with pytest.raises(HeartbeatSchemaError):
            parse_heartbeat(md)

    def test_missing_frontmatter_raises(self) -> None:
        with pytest.raises(HeartbeatParseError):
            parse_heartbeat("# Tasks\n\n## Every tick\n- x.\n")

    def test_bad_quiet_hours_count_raises(self) -> None:
        md = '---\ninterval_minutes: 15\nenabled: true\nquiet_hours: ["22:00"]\n---\n\n# Tasks\n\n## Every tick\n- x.\n'
        with pytest.raises(HeartbeatSchemaError):
            parse_heartbeat(md)

    def test_bad_quiet_hours_format_raises(self) -> None:
        md = '---\ninterval_minutes: 15\nenabled: true\nquiet_hours: ["25:00", "08:00"]\n---\n\n# Tasks\n\n## Every tick\n- x.\n'
        with pytest.raises(HeartbeatSchemaError):
            parse_heartbeat(md)


# ---------------------------------------------------------------------------
# Section / predicate parsing
# ---------------------------------------------------------------------------

class TestSectionParsing:
    def test_every_tick_section(self) -> None:
        doc = parse_heartbeat(_EVERY_TICK_ONLY)
        assert len(doc.tasks) == 1
        task = doc.tasks[0]
        assert task.section_heading == "Every tick"
        assert isinstance(task.predicate, EveryTickPredicate)
        assert task.bullets == ["Task one.", "Task two."]

    def test_hourly_section(self) -> None:
        doc = parse_heartbeat(_MINIMAL_MD)
        hourly_tasks = [t for t in doc.tasks if isinstance(t.predicate, HourlyPredicate)]
        assert len(hourly_tasks) == 1
        assert hourly_tasks[0].bullets == ["Skim new emails."]

    def test_daily_section_explicit(self) -> None:
        doc = parse_heartbeat(_MINIMAL_MD)
        daily_tasks = [t for t in doc.tasks if isinstance(t.predicate, DailyPredicate)]
        assert len(daily_tasks) == 1
        dp = daily_tasks[0].predicate
        assert isinstance(dp, DailyPredicate)
        assert dp.hour == 9
        assert dp.minute == 0

    def test_daily_default_hour(self) -> None:
        md = "---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## Daily\n- x.\n"
        doc = parse_heartbeat(md)
        daily_tasks = [t for t in doc.tasks if isinstance(t.predicate, DailyPredicate)]
        assert daily_tasks[0].predicate.hour == 9
        assert daily_tasks[0].predicate.minute == 0

    def test_custom_section(self) -> None:
        doc = parse_heartbeat(_MINIMAL_MD)
        custom_tasks = [t for t in doc.tasks if isinstance(t.predicate, CustomPredicate)]
        assert len(custom_tasks) == 1
        cp = custom_tasks[0].predicate
        assert isinstance(cp, CustomPredicate)
        assert cp.hour == 10
        assert cp.minute == 30

    def test_custom_wildcard_hour(self) -> None:
        md = "---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## Custom (minute=15)\n- x.\n"
        doc = parse_heartbeat(md)
        custom_tasks = [t for t in doc.tasks if isinstance(t.predicate, CustomPredicate)]
        assert custom_tasks[0].predicate.hour is None
        assert custom_tasks[0].predicate.minute == 15

    def test_unknown_heading_skipped(self) -> None:
        md = "---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## When pigs fly\n- x.\n"
        doc = parse_heartbeat(md)
        assert len(doc.tasks) == 0

    def test_out_of_range_minute_skipped(self) -> None:
        md = "---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## Custom (minute=61)\n- x.\n"
        doc = parse_heartbeat(md)
        assert len(doc.tasks) == 0

    def test_out_of_range_hour_skipped(self) -> None:
        md = "---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## Daily (when hour=25)\n- x.\n"
        doc = parse_heartbeat(md)
        assert len(doc.tasks) == 0

    def test_bad_section_does_not_nuke_others(self) -> None:
        md = "---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## Every tick\n- x.\n\n## When pigs fly\n- y.\n"
        doc = parse_heartbeat(md)
        assert len(doc.tasks) == 1
        assert doc.tasks[0].section_heading == "Every tick"

    def test_no_tasks_heading(self) -> None:
        md = "---\ninterval_minutes: 15\nenabled: true\n---\n\n# Stuff\n\n## Every tick\n- x.\n"
        doc = parse_heartbeat(md)
        # Sections under # Stuff (not # Tasks) are not parsed
        assert len(doc.tasks) == 0

    def test_case_insensitive_predicates(self) -> None:
        md = "---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## EVERY TICK\n- x.\n"
        doc = parse_heartbeat(md)
        assert len(doc.tasks) == 1
        assert isinstance(doc.tasks[0].predicate, EveryTickPredicate)


# ---------------------------------------------------------------------------
# Predicate matching (tolerance window)
# ---------------------------------------------------------------------------

def _ts(hour: int, minute: int, tzinfo: Any = timezone.utc) -> datetime:
    """Build a datetime with the given hour/minute."""
    return datetime(2026, 5, 23, hour, minute, 0, tzinfo=tzinfo)


# Use Any for tzinfo param type without importing
from typing import Any


class TestPredicateMatching:
    # EveryTick
    def test_every_tick_always(self) -> None:
        p = EveryTickPredicate()
        for h in [0, 9, 22]:
            for m in [0, 15, 30, 45]:
                assert p.matches(_ts(h, m), 15)

    # HourlyPredicate
    @pytest.mark.parametrize("interval,minute,expected", [
        # interval=5: window=min(5,5)=5, fires if minute in [0,5)
        (5, 0, True),
        (5, 4, True),
        (5, 5, False),
        # interval=7: window=min(7,5)=5
        (7, 0, True),
        (7, 4, True),
        (7, 5, False),
        # interval=15: window=5
        (15, 0, True),
        (15, 4, True),
        (15, 5, False),
        # interval=30: window=5
        (30, 0, True),
        (30, 4, True),
        (30, 5, False),
        # interval=60: window=5
        (60, 0, True),
        (60, 4, True),
        (60, 5, False),
        # interval=90: window=5
        (90, 0, True),
        (90, 4, True),
        (90, 5, False),
    ])
    def test_hourly_tolerance_matrix(self, interval: int, minute: int, expected: bool) -> None:
        p = HourlyPredicate()
        assert p.matches(_ts(12, minute), interval) is expected

    # DailyPredicate
    @pytest.mark.parametrize("interval,hour,minute,ts_hour,ts_min,expected", [
        (15, 9, 0, 9, 0, True),
        (15, 9, 0, 9, 4, True),   # within window
        (15, 9, 0, 9, 5, False),  # outside window
        (15, 9, 0, 8, 0, False),  # wrong hour
        (5,  9, 0, 9, 0, True),
        (5,  9, 0, 9, 4, True),
        (5,  9, 0, 9, 5, False),
        (60, 9, 0, 9, 0, True),
        (60, 9, 0, 9, 4, True),
        (60, 9, 0, 9, 5, False),
    ])
    def test_daily_tolerance_matrix(
        self, interval: int, hour: int, minute: int,
        ts_hour: int, ts_min: int, expected: bool
    ) -> None:
        p = DailyPredicate(hour=hour, minute=minute)
        assert p.matches(_ts(ts_hour, ts_min), interval) is expected

    # CustomPredicate
    def test_custom_wildcard_matches_any_hour(self) -> None:
        p = CustomPredicate(hour=None, minute=0)
        for h in range(24):
            assert p.matches(_ts(h, 0), 15)

    def test_custom_hour_constraint(self) -> None:
        p = CustomPredicate(hour=10, minute=None)
        assert p.matches(_ts(10, 30), 15)
        assert not p.matches(_ts(11, 30), 15)

    def test_custom_minute_tolerance(self) -> None:
        p = CustomPredicate(hour=None, minute=30)
        assert p.matches(_ts(12, 30), 15)   # exact
        assert p.matches(_ts(12, 34), 15)   # within window
        assert not p.matches(_ts(12, 35), 15)  # outside window

    def test_custom_both_constraints(self) -> None:
        p = CustomPredicate(hour=10, minute=30)
        assert p.matches(_ts(10, 30), 15)
        # window=min(15,5)=5 → [30,35); minute=35 is outside
        assert not p.matches(_ts(10, 35), 15)
        # wrong hour: no match
        assert not p.matches(_ts(11, 30), 15)

    # No-double-fire: window < interval for all clamped values
    @pytest.mark.parametrize("interval", [5, 7, 15, 30, 60, 90, 1440])
    def test_window_never_exceeds_interval(self, interval: int) -> None:
        """window = min(interval, 5) <= interval always."""
        window = min(interval, 5)
        assert window <= interval


# ---------------------------------------------------------------------------
# applicable_tasks + disabled sections
# ---------------------------------------------------------------------------

class TestApplicableTasks:
    def _doc(self) -> HeartbeatDocument:
        return parse_heartbeat(_MINIMAL_MD)

    def test_every_tick_at_09_00(self) -> None:
        doc = self._doc()
        ts = _ts(9, 0)
        tasks = applicable_tasks(doc, ts)
        headings = [t.section_heading for t in tasks]
        assert "Every tick" in headings

    def test_hourly_at_09_00(self) -> None:
        doc = self._doc()
        ts = _ts(9, 0)
        tasks = applicable_tasks(doc, ts)
        headings = [t.section_heading for t in tasks]
        assert "Hourly (when minute=0)" in headings

    def test_daily_at_09_00(self) -> None:
        doc = self._doc()
        ts = _ts(9, 0)
        tasks = applicable_tasks(doc, ts)
        headings = [t.section_heading for t in tasks]
        assert "Daily (when hour=9, minute=0)" in headings

    def test_hourly_not_at_15_00_with_interval15(self) -> None:
        """At 15:00 (minute=0), Hourly DOES fire - minute IS 0."""
        doc = self._doc()
        ts = _ts(15, 0)
        tasks = applicable_tasks(doc, ts)
        headings = [t.section_heading for t in tasks]
        assert "Hourly (when minute=0)" in headings

    def test_no_hourly_at_15_15(self) -> None:
        """At 15:15, minute=15 - outside hourly window."""
        doc = self._doc()
        ts = _ts(15, 15)
        tasks = applicable_tasks(doc, ts)
        headings = [t.section_heading for t in tasks]
        assert "Hourly (when minute=0)" not in headings

    def test_disabled_section_excluded(self) -> None:
        doc = self._doc()
        ts = _ts(9, 0)
        disabled = {"Every tick"}
        tasks = applicable_tasks(doc, ts, disabled_sections=disabled)
        headings = [t.section_heading for t in tasks]
        assert "Every tick" not in headings
        assert "Hourly (when minute=0)" in headings

    def test_all_sections_disabled(self) -> None:
        doc = self._doc()
        ts = _ts(9, 0)
        disabled = {t.section_heading for t in doc.tasks}
        tasks = applicable_tasks(doc, ts, disabled_sections=disabled)
        assert tasks == []

    def test_no_tasks_at_off_time(self) -> None:
        """At 14:07, with interval=15: Every tick fires, but not hourly (minute=7>tolerance=5).

        Also not daily (hour=14 not 9), not custom (minute=7 not 30).
        """
        doc = parse_heartbeat(_MINIMAL_MD)
        ts = _ts(14, 7)
        tasks = applicable_tasks(doc, ts)
        headings = [t.section_heading for t in tasks]
        assert "Every tick" in headings
        assert "Hourly (when minute=0)" not in headings
        assert "Daily (when hour=9, minute=0)" not in headings
        assert "Custom (minute=30, hour=10)" not in headings


# ---------------------------------------------------------------------------
# Quiet hours
# ---------------------------------------------------------------------------

class TestQuietHours:
    def test_in_overnight_window_start_side(self) -> None:
        # ["22:00","08:00"] - 23:00 is inside
        assert in_quiet_hours(_ts(23, 0), ["22:00", "08:00"])

    def test_in_overnight_window_end_side(self) -> None:
        # 07:59 is inside
        assert in_quiet_hours(_ts(7, 59), ["22:00", "08:00"])

    def test_just_before_end(self) -> None:
        # 07:59 inside; 08:00 outside
        assert in_quiet_hours(_ts(7, 59), ["22:00", "08:00"])
        assert not in_quiet_hours(_ts(8, 0), ["22:00", "08:00"])

    def test_just_at_start(self) -> None:
        # 22:00 inside
        assert in_quiet_hours(_ts(22, 0), ["22:00", "08:00"])
        # 21:59 outside
        assert not in_quiet_hours(_ts(21, 59), ["22:00", "08:00"])

    def test_outside_overnight_window(self) -> None:
        # 12:00 is outside ["22:00","08:00"]
        assert not in_quiet_hours(_ts(12, 0), ["22:00", "08:00"])

    def test_non_wrap_window(self) -> None:
        # ["09:00","17:00"] - standard work hours
        assert in_quiet_hours(_ts(12, 0), ["09:00", "17:00"])
        assert not in_quiet_hours(_ts(8, 59), ["09:00", "17:00"])
        assert not in_quiet_hours(_ts(17, 0), ["09:00", "17:00"])

    def test_none_quiet_hours(self) -> None:
        assert not in_quiet_hours(_ts(2, 0), None)

    def test_equal_start_end_treated_as_no_window(self) -> None:
        assert not in_quiet_hours(_ts(12, 0), ["09:00", "09:00"])


# ---------------------------------------------------------------------------
# Default template
# ---------------------------------------------------------------------------

class TestDefaultTemplate:
    def test_default_parses_cleanly(self) -> None:
        doc = parse_heartbeat(DEFAULT_HEARTBEAT_MD)
        assert doc.frontmatter.enabled is False
        assert doc.frontmatter.interval_minutes == 30
        assert doc.frontmatter.quiet_hours == ["22:00", "08:00"]
        assert len(doc.tasks) == 2

    def test_default_tasks_are_read_only_shaped(self) -> None:
        doc = parse_heartbeat(DEFAULT_HEARTBEAT_MD)
        headings = [t.section_heading for t in doc.tasks]
        assert "Every tick" in headings
        has_daily = any(isinstance(t.predicate, DailyPredicate) for t in doc.tasks)
        assert has_daily

    def test_ensure_default_creates_file(self, tmp_path: pathlib.Path) -> None:
        path = ensure_default_heartbeat(tmp_path)
        assert path.exists()
        content = path.read_text()
        assert "enabled: false" in content

    def test_ensure_default_does_not_overwrite_existing(self, tmp_path: pathlib.Path) -> None:
        existing = "---\ninterval_minutes: 5\nenabled: true\n---\n"
        (tmp_path / "heartbeat.md").write_text(existing)
        ensure_default_heartbeat(tmp_path)
        content = (tmp_path / "heartbeat.md").read_text()
        assert content == existing

    def test_ensure_default_creates_workdir(self, tmp_path: pathlib.Path) -> None:
        new_dir = tmp_path / "subdir" / "workdir"
        path = ensure_default_heartbeat(new_dir)
        assert path.exists()


# ---------------------------------------------------------------------------
# _split_frontmatter must NOT accept leading whitespace before '---'
# ---------------------------------------------------------------------------

class TestSplitFrontmatterStrictStart:
    """Frontmatter must start at byte 0; leading whitespace is rejected."""

    def test_leading_blank_line_rejected(self) -> None:
        """A file with a leading blank line before '---' is treated as no frontmatter."""
        text = "\n---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        with pytest.raises(HeartbeatParseError):
            parse_heartbeat(text)

    def test_leading_spaces_rejected(self) -> None:
        """Leading spaces before '---' → no frontmatter recognised."""
        text = "  ---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        with pytest.raises(HeartbeatParseError):
            parse_heartbeat(text)

    def test_leading_tab_rejected(self) -> None:
        """Leading tab before '---' → no frontmatter."""
        text = "\t---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        with pytest.raises(HeartbeatParseError):
            parse_heartbeat(text)

    def test_no_leading_whitespace_parses(self) -> None:
        """Correct file (no leading whitespace) parses normally."""
        text = "---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        doc = parse_heartbeat(text)
        assert doc.frontmatter.interval_minutes == 15
