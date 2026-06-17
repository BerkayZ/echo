"""heartbeat.md parser.

Parses heartbeat.md into a HeartbeatDocument:
- YAML frontmatter (interval_minutes, enabled, quiet_hours) via ruamel.yaml.
- Markdown task sections (## headings under # Tasks) via line-based split,
  consistent with the soul/loader.py pattern.
- Timing predicate grammar: EveryTick, Hourly, Daily(H,M), Custom.
- Tolerance window = min(interval_minutes, 5) for predicate matching.
"""
from __future__ import annotations

import dataclasses
import logging
import pathlib
import re
from datetime import datetime
from typing import Any

from pydantic import BaseModel, ConfigDict, field_validator

logger = logging.getLogger(__name__)


# ---------------------------------------------------------------------------
# Domain errors
# ---------------------------------------------------------------------------


class HeartbeatParseError(Exception):
    """Raised when heartbeat.md cannot be parsed or validated."""


class HeartbeatSchemaError(HeartbeatParseError):
    """Raised when the frontmatter schema is invalid (invalid types, bad quiet hours, etc.)."""


# ---------------------------------------------------------------------------
# Frontmatter schema
# ---------------------------------------------------------------------------

_INTERVAL_MIN = 5
_INTERVAL_MAX = 1440


class HeartbeatFrontmatter(BaseModel):
    """Validated heartbeat.md frontmatter.

    interval_minutes is clamped to [5, 1440] at parse time.
    quiet_hours must be None or exactly ["HH:MM", "HH:MM"].
    extra="forbid": unknown keys raise HeartbeatSchemaError.
    """

    model_config = ConfigDict(extra="forbid")

    interval_minutes: int
    enabled: bool
    quiet_hours: list[str] | None = None

    @field_validator("interval_minutes")
    @classmethod
    def _validate_interval(cls, v: int) -> int:
        # Clamp happens AFTER validation so we can emit a warning.
        return v

    @field_validator("quiet_hours")
    @classmethod
    def _validate_quiet_hours(cls, v: list[str] | None) -> list[str] | None:
        if v is None:
            return v
        if len(v) != 2:
            raise ValueError("quiet_hours must be exactly [start, end]")
        for s in v:
            _parse_hhmm(s)  # raises ValueError on bad format
        return v


def _parse_hhmm(s: str) -> tuple[int, int]:
    """Parse 'HH:MM' string to (hour, minute). Raises ValueError on bad format."""
    m = re.match(r"^(\d{1,2}):(\d{2})$", s.strip())
    if not m:
        raise ValueError(f"Invalid HH:MM time string: {s!r}")
    h, mn = int(m.group(1)), int(m.group(2))
    if not (0 <= h <= 23 and 0 <= mn <= 59):
        raise ValueError(f"Time out of range: {s!r}")
    return h, mn


def _clamp_interval(
    interval: int,
    log_path: pathlib.Path | None = None,
) -> int:
    """Clamp interval_minutes to [5, 1440], logging + noting if clamped."""
    original = interval
    clamped = max(_INTERVAL_MIN, min(_INTERVAL_MAX, interval))
    if clamped != original:
        logger.warning(
            "heartbeat.md: interval_minutes=%d clamped to %d (must be in [%d,%d])",
            original, clamped, _INTERVAL_MIN, _INTERVAL_MAX,
        )
        if log_path is not None:
            _append_log_notice(log_path, f"[clamp] interval_minutes={original} -> {clamped}")
    return clamped


# ---------------------------------------------------------------------------
# Timing predicate
# ---------------------------------------------------------------------------


@dataclasses.dataclass(frozen=True)
class EveryTickPredicate:
    """Fires on every eligible tick."""

    def matches(self, ts: datetime, interval_minutes: int) -> bool:
        return True

    def label(self) -> str:
        return "Every tick"


@dataclasses.dataclass(frozen=True)
class HourlyPredicate:
    """Fires when tick minute is within the tolerance window of 0.

    tolerance = min(interval_minutes, 5).
    Fires if minute in [0, tolerance).
    This guarantees the task fires even if the interval doesn't divide 60,
    while window < interval ensures no double-fire within one interval.
    """

    def matches(self, ts: datetime, interval_minutes: int) -> bool:
        tolerance = min(interval_minutes, 5)
        return 0 <= ts.minute < tolerance

    def label(self) -> str:
        return "Hourly"


@dataclasses.dataclass(frozen=True)
class DailyPredicate:
    """Fires when tick hour==target_hour and minute in [target_minute, target_minute+tolerance).

    tolerance = min(interval_minutes, 5).
    Default: hour=9, minute=0.
    """

    hour: int
    minute: int

    def matches(self, ts: datetime, interval_minutes: int) -> bool:
        if ts.hour != self.hour:
            return False
        tolerance = min(interval_minutes, 5)
        return self.minute <= ts.minute < (self.minute + tolerance)

    def label(self) -> str:
        return f"Daily {self.hour:02d}:{self.minute:02d}"


@dataclasses.dataclass(frozen=True)
class CustomPredicate:
    """Fires when every specified field matches the tick timestamp.

    Tolerance = min(interval_minutes, 5), applied per field:
    - minute: tick.minute in [target, target+tolerance)
    - hour: exact equality (hour is a coarser constraint; tolerance doesn't apply)
    Omitted fields are wildcards.
    """

    hour: int | None  # None = wildcard
    minute: int | None  # None = wildcard

    def matches(self, ts: datetime, interval_minutes: int) -> bool:
        tolerance = min(interval_minutes, 5)
        if self.hour is not None and ts.hour != self.hour:
            return False
        if self.minute is not None:
            if not (self.minute <= ts.minute < (self.minute + tolerance)):
                return False
        return True

    def label(self) -> str:
        parts: list[str] = []
        if self.hour is not None:
            parts.append(f"hour={self.hour}")
        if self.minute is not None:
            parts.append(f"minute={self.minute}")
        return f"Custom({', '.join(parts)})"


TickPredicate = EveryTickPredicate | HourlyPredicate | DailyPredicate | CustomPredicate


# ---------------------------------------------------------------------------
# Task dataclass
# ---------------------------------------------------------------------------


@dataclasses.dataclass
class HeartbeatTask:
    """One task section from heartbeat.md.

    section_heading: original heading text (e.g. 'Every tick').
    predicate:       parsed TickPredicate.
    bullets:         natural-language task bullets.
    enabled:         whether this section is enabled.
    """

    section_heading: str
    predicate: TickPredicate
    bullets: list[str]
    enabled: bool = True


# ---------------------------------------------------------------------------
# Top-level document
# ---------------------------------------------------------------------------


@dataclasses.dataclass
class HeartbeatDocument:
    """Parsed heartbeat.md - frontmatter + task sections."""

    frontmatter: HeartbeatFrontmatter
    tasks: list[HeartbeatTask]

    @property
    def is_enabled(self) -> bool:
        return self.frontmatter.enabled


# ---------------------------------------------------------------------------
# Predicate parser
# ---------------------------------------------------------------------------

# Regex for extracting key=value pairs from parenthetical, e.g. (when hour=9, minute=0)
_KV_RE = re.compile(r"\b(hour|minute)\s*=\s*(\d+)")

# Heading keyword patterns (case-insensitive)
_EVERY_TICK_RE = re.compile(r"^every\s+tick\b", re.IGNORECASE)
_HOURLY_RE = re.compile(r"^hourly\b", re.IGNORECASE)
_DAILY_RE = re.compile(r"^daily\b", re.IGNORECASE)
_CUSTOM_RE = re.compile(r"^custom\b", re.IGNORECASE)


def _parse_predicate(heading: str) -> TickPredicate | None:
    """Parse a section heading into a TickPredicate.

    Returns None if the heading is unrecognised or has out-of-range values.
    Caller drops the section with a [skip] log notice.
    """
    h = heading.strip()

    # Extract parenthetical field constraints
    kv: dict[str, int] = {}
    for m in _KV_RE.finditer(h):
        key, val = m.group(1), int(m.group(2))
        kv[key] = val

    # Validate extracted values
    if "minute" in kv and not (0 <= kv["minute"] <= 59):
        logger.warning("heartbeat.md: section %r has minute=%d out of [0,59]; skipping", heading, kv["minute"])
        return None
    if "hour" in kv and not (0 <= kv["hour"] <= 23):
        logger.warning("heartbeat.md: section %r has hour=%d out of [0,23]; skipping", heading, kv["hour"])
        return None

    if _EVERY_TICK_RE.match(h):
        return EveryTickPredicate()

    if _HOURLY_RE.match(h):
        # Parenthetical content is documentation; defaults are fixed (minute=0).
        return HourlyPredicate()

    if _DAILY_RE.match(h):
        # Defaults: hour=9, minute=0. Parenthetical overrides these.
        hour = kv.get("hour", 9)
        minute = kv.get("minute", 0)
        return DailyPredicate(hour=hour, minute=minute)

    if _CUSTOM_RE.match(h):
        # All fields are wildcards by default; parenthetical provides constraints.
        # Example heading: "Custom (when hour=14, minute=30)"
        hour_opt: int | None = kv.get("hour")
        minute_opt: int | None = kv.get("minute")
        return CustomPredicate(hour=hour_opt, minute=minute_opt)

    # Unrecognised keyword
    logger.warning("heartbeat.md: unrecognised section heading %r; skipping", heading)
    return None


# ---------------------------------------------------------------------------
# Markdown parser (line-based H1/H2 split, consistent with soul/loader.py)
# ---------------------------------------------------------------------------


def _parse_body(body: str) -> list[HeartbeatTask]:
    """Parse the markdown body (after frontmatter) into a HeartbeatTask list.

    Looks for a # Tasks heading, then ## section headings within it.
    Each section's bullet list (- ...) is collected.
    Sections with unrecognised predicates or out-of-range values are skipped.
    """
    tasks: list[HeartbeatTask] = []
    in_tasks_h1 = False
    current_heading: str | None = None
    current_bullets: list[str] = []

    def _flush() -> None:
        nonlocal current_heading, current_bullets
        if current_heading is None:
            return
        predicate = _parse_predicate(current_heading)
        if predicate is None:
            logger.info("heartbeat.md: section %r skipped (unrecognised or invalid)", current_heading)
        else:
            tasks.append(HeartbeatTask(
                section_heading=current_heading,
                predicate=predicate,
                bullets=[b for b in current_bullets if b],
                enabled=True,
            ))
        current_heading = None
        current_bullets = []

    for raw_line in body.splitlines():
        line = raw_line.strip()

        if line.startswith("# "):
            # H1 heading.
            _flush()
            heading_text = line[2:].strip()
            # 'Tasks' heading (case-insensitive) activates task section parsing.
            in_tasks_h1 = heading_text.lower() == "tasks"
            current_heading = None
            current_bullets = []
            continue

        if not in_tasks_h1:
            continue

        if line.startswith("## "):
            _flush()
            current_heading = line[3:].strip()
            current_bullets = []
            continue

        if line.startswith("- ") and current_heading is not None:
            bullet = line[2:].strip()
            if bullet:
                current_bullets.append(bullet)

    _flush()
    return tasks


# ---------------------------------------------------------------------------
# Public parse function
# ---------------------------------------------------------------------------


def parse_heartbeat(
    text: str,
    log_path: pathlib.Path | None = None,
) -> HeartbeatDocument:
    """Parse heartbeat.md text into a HeartbeatDocument.

    Raises HeartbeatSchemaError on frontmatter schema violations.
    Individual bad sections are skipped (not a fatal parse error).
    interval_minutes is clamped to [5, 1440] with a warning.

    Args:
        text: Full contents of heartbeat.md.
        log_path: Optional path to heartbeat-log.md for [clamp] notices.

    Returns:
        HeartbeatDocument with validated frontmatter + parsed tasks.
    """
    # Split frontmatter (YAML between first two '---' fences)
    yaml_text, body = _split_frontmatter(text)
    if yaml_text is None:
        raise HeartbeatParseError("heartbeat.md: missing YAML frontmatter (expected --- ... --- at start)")

    # Parse YAML frontmatter
    try:
        from ruamel.yaml import YAML  # noqa: PLC0415
        yaml = YAML(typ="rt")
        import io  # noqa: PLC0415
        raw: Any = yaml.load(io.StringIO(yaml_text))
    except Exception as exc:
        raise HeartbeatParseError(f"heartbeat.md: YAML parse error: {exc}") from exc

    if not isinstance(raw, dict):
        raise HeartbeatParseError("heartbeat.md: frontmatter must be a YAML mapping")

    # Validate via Pydantic
    try:
        fm = HeartbeatFrontmatter.model_validate(raw)
    except Exception as exc:
        raise HeartbeatSchemaError(f"heartbeat.md: frontmatter schema error: {exc}") from exc

    # Clamp interval (may log + write to heartbeat-log)
    clamped = _clamp_interval(fm.interval_minutes, log_path)
    if clamped != fm.interval_minutes:
        # Rebuild with clamped value
        fm = HeartbeatFrontmatter(
            interval_minutes=clamped,
            enabled=fm.enabled,
            quiet_hours=fm.quiet_hours,
        )

    tasks = _parse_body(body)

    return HeartbeatDocument(frontmatter=fm, tasks=tasks)


def _split_frontmatter(text: str) -> tuple[str | None, str]:
    """Split '---\\n...\\n---\\n<body>' into (yaml_text, body).

    Returns (None, text) if no valid frontmatter fence is found.

    Frontmatter MUST start at byte 0 (no leading whitespace or blank lines).
    A file with any leading content before '---' is treated as having no
    frontmatter.
    """
    # Must start with '---' at byte 0, same convention as soul/loader.py.
    if not text.startswith("---"):
        return None, text

    lines = text.splitlines()
    if len(lines) < 3:
        return None, text

    # Find closing '---'
    for i, line in enumerate(lines[1:], start=1):
        if line.strip() == "---":
            yaml_block = "\n".join(lines[1:i])
            body = "\n".join(lines[i + 1:])
            return yaml_block, body

    return None, text


# ---------------------------------------------------------------------------
# applicable_tasks
# ---------------------------------------------------------------------------


def applicable_tasks(
    doc: HeartbeatDocument,
    timestamp: datetime,
    disabled_sections: set[str] | None = None,
) -> list[HeartbeatTask]:
    """Return the ordered list of tasks whose predicate matches *timestamp*.

    Applies per-section disabled filter before returning.

    Tolerance window: min(interval_minutes, 5).
    Window math:
        For Hourly: fires if tick.minute in [0, window).
        For Daily(H,M): fires if tick.hour==H and tick.minute in [M, M+window).
        For Custom: same tolerance applied to the 'minute' constraint.
        Window <= interval: no double-fire within one interval.
        Window is always >= 1 (interval clamped to [5, 1440]).

    Args:
        doc:              Parsed HeartbeatDocument.
        timestamp:        Tick timestamp (tz-aware or naive, local time).
        disabled_sections: Set of section_heading strings to exclude.

    Returns:
        Ordered list of HeartbeatTask that match and are enabled.
    """
    interval = doc.frontmatter.interval_minutes
    disabled = disabled_sections or set()

    result: list[HeartbeatTask] = []
    for task in doc.tasks:
        if not task.enabled:
            continue
        if task.section_heading in disabled:
            continue
        if task.predicate.matches(timestamp, interval):
            result.append(task)
    return result


# ---------------------------------------------------------------------------
# Quiet-hours check (Python-side mirror for testing; production check is Swift)
# ---------------------------------------------------------------------------


def in_quiet_hours(now: datetime, quiet_hours: list[str] | None) -> bool:
    """Return True if *now* falls within the quiet-hours window.

    Handles overnight wrap (start > end, e.g. ["22:00", "08:00"]).
    Equal start/end: no quiet window (treated as no suppression).
    quiet_hours=None: always returns False.

    This is primarily used in tests; production quiet-hours enforcement is
    in Swift (Swift owns the timer eligibility predicate).
    """
    if quiet_hours is None or len(quiet_hours) != 2:
        return False

    try:
        start_h, start_m = _parse_hhmm(quiet_hours[0])
        end_h, end_m = _parse_hhmm(quiet_hours[1])
    except ValueError:
        return False

    start_min = start_h * 60 + start_m
    end_min = end_h * 60 + end_m
    now_min = now.hour * 60 + now.minute

    if start_min == end_min:
        # Degenerate: no quiet window
        logger.warning("heartbeat.md: quiet_hours start==end; treating as no quiet window")
        return False

    if start_min < end_min:
        # Non-wrap, e.g. ["09:00", "17:00"]
        return start_min <= now_min < end_min
    else:
        # Overnight wrap, e.g. ["22:00", "08:00"]
        return now_min >= start_min or now_min < end_min


# ---------------------------------------------------------------------------
# Default template + ensure_default
# ---------------------------------------------------------------------------

DEFAULT_HEARTBEAT_MD = """\
---
interval_minutes: 30
enabled: false
quiet_hours: ["22:00", "08:00"]
---

# Tasks

## Every tick
- Quietly note anything on screen that looks urgent or time-sensitive (a meeting starting soon, an error dialog, a low-battery warning). Only write a heartbeat-log entry; do not act.

## Daily (when hour=9, minute=0)
- Write a one-paragraph "good morning" summary to the heartbeat log of anything you noticed worth the user's attention. Read-only only.
"""


def ensure_default_heartbeat(workdir: pathlib.Path) -> pathlib.Path:
    """Write heartbeat.md at workdir/heartbeat.md if it doesn't exist.

    Mirrors the ensure_default_soul pattern in soul/loader.py.
    Returns the path to heartbeat.md.
    """
    heartbeat_path = workdir / "heartbeat.md"
    if not heartbeat_path.exists():
        workdir.mkdir(parents=True, exist_ok=True)
        heartbeat_path.write_text(DEFAULT_HEARTBEAT_MD, encoding="utf-8")
        logger.info("heartbeat: created default heartbeat.md at %s", heartbeat_path)
    return heartbeat_path


# ---------------------------------------------------------------------------
# Heartbeat log append helper (used by parser for [clamp] notices)
# ---------------------------------------------------------------------------


def append_log_notice(log_path: pathlib.Path, notice: str) -> None:
    """Append a single-line notice to heartbeat-log.md."""
    _append_log_notice(log_path, notice)


def _append_log_notice(log_path: pathlib.Path, notice: str) -> None:
    """Append a single-line notice to heartbeat-log.md (parser-level use only)."""
    try:
        log_path.parent.mkdir(parents=True, exist_ok=True)
        with log_path.open("a", encoding="utf-8") as f:
            f.write(f"{notice}\n")
    except OSError as exc:
        logger.warning("heartbeat: could not write notice to %s: %s", log_path, exc)
