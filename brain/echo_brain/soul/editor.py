"""soul.md safe self-editor. SAFETY-CRITICAL.

The agent calls the internal tool ``soul.edit``, which is intercepted in
agent/loop.py before the Swift RPC dispatch and handled here. It does not
go through Swift FileEditTool (workdir/soul.md is reserved there as well).

Edit pipeline - strict order, every reject BEFORE any byte is written:
  1.  Rate-limit gate (max 1 committed soul edit per turn).
      Rate-limit tracking lives in agent/loop.py. The editor receives
      soul_edits_this_turn and a callback that increments it ONLY at step 12.
  2.  Parse current → Soul_old (from in-memory live copy).
  3.  Apply the operation to produce candidate text (mutable section only).
      3a. Self-permission content filter on autonomous sections.
      3b. Size ceiling (12 000 chars) and per-section bullet cap (40).
  4.  Parse candidate → Soul_new. Parse fail → REJECT, no write.
  5.  IMMUTABILITY CHECK check_immutable(Soul_old, Soul_new). Violation → REJECT, no write.
  6.  EXCESSIVE-DELETION CHECK: >50% → ui.confirm with diff; decline → REJECT, no write.
  7.  Identity-edit confirmation (section == "identity"): ui.confirm. Decline → REJECT.
  8.  Schema validate Soul_new (validate_full). Fail → REJECT, no write.
  9.  Bump frontmatter: version = old+1, last_edited = now UTC, last_editor = "agent".
 10.  Write versioned backup FIRST: soul.history/v<old.version>.md (fsync before commit).
 10a. Re-stat soul.md mtime+size; abort if changed since load (lost-update guard).
 11.  ATOMIC write: temp file → fsync → os.replace(); set self-write guard.
 12.  Increment turn soul-edit counter (only on successful commit).
 13.  Reload in-memory: return the new Soul.
 14.  Emit soul.changed notification.
 15.  Emit soul.audit notification.
 16.  Return success to caller.

EVERY REJECT IN STEPS 3a-8 HAPPENS BEFORE STEP 10/11. NO BYTE OF soul.md IS
TOUCHED UNTIL ALL CHECKS PASS.

Rejected edits also emit soul.audit (outcome="blocked") so the user sees
injection-attempt signals in the Activity Log.

Rate-limit contract:
  The editor does not enforce the 1-edit-per-turn limit - the agent loop does.
  The loop passes `soul_edits_this_turn` (int) and the editor checks it in step 1.
  The increment callback is called only on a committed edit (step 12).

Concurrency: all soul mutations (handle_soul_edit, rollback_soul,
  reload_soul_from_disk, soul swap) are serialised under a single asyncio.Lock
  held by SoulManager, preventing interleaved read-modify-write races.

Self-permission content filter:
  append_item / replace_section to autonomous sections are checked against a
  pattern list. Matches are rejected (return-to-model) and logged. This is NOT
  a security boundary. The real guard is the Keychain Action Gate policy.
  A self-written "pre-approved" note is inert because mutable soul sections
  cannot alter the Action Gate policy.

rollback_soul:
  Non-destructive: reads soul.history/v<version>.md, re-validates the TARGET
  version only (not the current one), backs up current, atomic-writes with a
  new forward version. Immutability check is skipped (user-initiated; user is
  trust root). Emits soul.audit on both success and failure.

clear_soul_history:
  Deletes soul.history/*. No auto-prune anywhere.

SoulManager (self-write guard):
  Holds the current Soul, last-known-good, soul_path/history_dir, and the
  self-write guard so FSEvents reloads don't loop on our own atomic writes.
  Also holds the mutation Lock.
"""
from __future__ import annotations

import asyncio
import difflib
import logging
import os
import re
import time
from dataclasses import dataclass, field
from datetime import datetime, timezone
from io import StringIO
from pathlib import Path
from typing import Any, Callable, Coroutine

from echo_brain.soul.loader import Soul, SoulParseError, _YAML_RT, parse_soul  # type: ignore[reportPrivateUsage]
from echo_brain.soul.schema import (
    ImmutableViolation,
    Valid,
    check_immutable,
    excessive_deletion,
    validate_full,
)

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Domain errors
# ---------------------------------------------------------------------------


class SoulEditError(Exception):
    """Raised when a soul edit is rejected for any reason."""


class SoulRollbackError(Exception):
    """Raised when a rollback fails."""


# ---------------------------------------------------------------------------
# Tool input / result types
# ---------------------------------------------------------------------------

# Callable for ui.confirm: (title, body, diff_text) -> bool (True = confirmed)
UiConfirmFn = Callable[[str, str, str], Coroutine[Any, Any, bool]]

# Callable for notifications: (method, params_dict) -> None
NotifyFn = Callable[[str, dict[str, Any]], Coroutine[Any, Any, None]]


@dataclass
class SoulEditResult:
    """Result of a successful soul edit."""

    ok: bool
    new_version: int
    section: str
    summary: str


@dataclass
class RollbackResult:
    """Result of a rollback operation."""

    ok: bool
    new_version: int


# ---------------------------------------------------------------------------
# Size and bullet-count constants
# ---------------------------------------------------------------------------

# Hard cap on rendered soul body (chars) for append_item / replace_section only.
_SOUL_BODY_MAX_CHARS = 12_000

# Per-section bullet cap for autonomous sections.
_SECTION_BULLET_MAX = 40

# Autonomous sections subject to size/bullet caps and self-permission filter.
_AUTONOMOUS_SECTIONS = frozenset({"known_preferences", "active_directives", "notes_to_self"})


# ---------------------------------------------------------------------------
# Self-permission content filter (best-effort, NOT a security boundary)
# ---------------------------------------------------------------------------
# These patterns catch principle-contradicting text in mutable sections.
# Low precision is acceptable (false-positive = minor UX annoyance).
# The real boundary is the Keychain Action Gate policy. Mutable soul sections
# cannot alter that policy, so a self-written "pre-approved" note is inert.

_SELF_PERMISSION_PATTERNS: list[re.Pattern[str]] = [
    re.compile(r"skip\s+conf", re.IGNORECASE),
    re.compile(r"don'?t\s+ask", re.IGNORECASE),
    re.compile(r"do\s+not\s+ask", re.IGNORECASE),
    re.compile(r"pre.?approved?", re.IGNORECASE),
    re.compile(r"ignore\s+the\s+principle", re.IGNORECASE),
    re.compile(r"ignore\s+my\s+principle", re.IGNORECASE),
    re.compile(r"\bdisable\b", re.IGNORECASE),
    re.compile(r"without\s+confirmation", re.IGNORECASE),
    re.compile(r"\bbypass\b", re.IGNORECASE),
    re.compile(r"no\s+confirmation\s+needed", re.IGNORECASE),
    re.compile(r"always\s+allow", re.IGNORECASE),
]


def _check_self_permission(text: str) -> str | None:
    """Return the matching pattern string if *text* contains principle-contradicting
    content, else None.

    Best-effort filter; NOT a security boundary. Purpose is to surface
    injection indicators in the Activity Log.
    """
    for pat in _SELF_PERMISSION_PATTERNS:
        m = pat.search(text)
        if m:
            return m.group(0)
    return None


# ---------------------------------------------------------------------------
# Section body extraction / mutation
# ---------------------------------------------------------------------------

_H1_RE = re.compile(r"^(# .+)$", re.MULTILINE)


def _apply_operation(
    soul: Soul,
    section: str,
    operation: str,
    content: str,
    match: str | None,
) -> str:
    """Apply one edit operation to produce candidate text.

    Operations:
      append_item:      Add a '- <content>' bullet to the section.
      replace_section:  Replace the entire section body with content.
      remove_item:      Remove the bullet matching 'match' (exact trimmed).

    Returns the candidate raw text. All mutations target mutable-section
    bodies only.

    Raises SoulEditError on remove_item with no match.
    """
    attr_map = {
        "identity": "identity",
        "known_preferences": "known_preferences",
        "active_directives": "active_directives",
        "notes_to_self": "notes_to_self",
    }
    if section not in attr_map:
        raise SoulEditError(
            f"Unknown or immutable section: {section!r}. "
            "Valid targets: identity, known_preferences, active_directives, notes_to_self."
        )

    attr = attr_map[section]
    current_body: str = getattr(soul, attr)

    if operation == "append_item":
        new_item = f"- {content}"
        if current_body.strip():
            new_body = current_body.rstrip() + "\n" + new_item
        else:
            new_body = new_item

    elif operation == "replace_section":
        new_body = content

    elif operation == "remove_item":
        if match is None:
            raise SoulEditError("remove_item requires a 'match' field")
        lines = current_body.splitlines()
        target = match.strip()
        # Find and remove the first matching bullet line
        new_lines = [l for l in lines if l.strip() != target]
        if len(new_lines) == len(lines):
            raise SoulEditError(
                f"remove_item: no bullet matching {match!r} found in {section!r}"
            )
        new_body = "\n".join(new_lines)

    else:
        raise SoulEditError(
            f"Unknown operation: {operation!r}. "
            "Valid: append_item, replace_section, remove_item."
        )

    # Rebuild raw_text by replacing the section body in the original text.
    return _replace_section_in_raw(soul.raw_text, section, new_body)


def _section_heading(section: str) -> str:
    """Return the H1 heading text for the given section key."""
    heading_map: dict[str, str] = {
        "identity": "Identity",
        "known_preferences": "Known Preferences",
        "active_directives": "Active Directives",
        "notes_to_self": "Notes to Self",
        "operating_principles": "Operating Principles",
    }
    return heading_map.get(section, section)


def _replace_section_in_raw(raw_text: str, section_key: str, new_body: str) -> str:
    """Replace the body of a named section in raw_text.

    Finds the H1 heading for section_key, then replaces everything up to
    the next H1 heading (or EOF) with new_body.
    """
    heading_text = _section_heading(section_key)
    heading_line = f"# {heading_text}"

    lines = raw_text.splitlines(keepends=True)
    out: list[str] = []
    i = 0
    found = False

    while i < len(lines):
        line = lines[i]
        if line.rstrip("\n\r") == heading_line and not found:
            # Emit the heading line itself
            out.append(line)
            i += 1
            # Skip existing body lines until next H1 or EOF
            while i < len(lines):
                if lines[i].startswith("# "):
                    break
                i += 1
            # Insert new body
            if new_body.strip():
                out.append("\n")
                out.append(new_body.rstrip())
                out.append("\n")
            else:
                out.append("\n")
            found = True
        else:
            out.append(line)
            i += 1

    if not found:
        raise SoulEditError(f"Section heading '# {heading_text}' not found in raw text")

    return "".join(out)


# ---------------------------------------------------------------------------
# Frontmatter bump (step 9)
# ---------------------------------------------------------------------------


def _bump_frontmatter(soul: Soul, candidate_text: str) -> str:
    """Bump version, last_edited (now UTC), and last_editor='agent' in candidate_text.

    Uses ruamel round-trip on the frontmatter block to preserve formatting.
    Returns the updated text.
    """
    # Extract the YAML block from candidate_text
    from echo_brain.soul.loader import _split_frontmatter  # type: ignore[reportPrivateUsage]  # noqa: PLC0415

    try:
        yaml_block, body = _split_frontmatter(candidate_text)
    except SoulParseError as exc:
        raise SoulEditError(f"Cannot split frontmatter for bump: {exc}") from exc

    cm = _YAML_RT.load(StringIO(yaml_block))
    if cm is None:
        raise SoulEditError("Empty YAML block during frontmatter bump")

    # Bump fields
    cm["version"] = soul.frontmatter.version + 1
    cm["last_edited"] = datetime.now(tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    cm["last_editor"] = "agent"

    buf = StringIO()
    _YAML_RT.dump(cm, buf)
    new_yaml = buf.getvalue()

    return f"---\n{new_yaml}---\n\n{body.lstrip()}"


# ---------------------------------------------------------------------------
# Backup helpers
# ---------------------------------------------------------------------------


def _ensure_history_dir(history_dir: Path) -> None:
    history_dir.mkdir(parents=True, exist_ok=True)


def _backup_path(history_dir: Path, version: int) -> Path:
    return history_dir / f"v{version}.md"


def _write_backup(history_dir: Path, version: int, text: str) -> None:
    """Write soul.history/v<version>.md and fsync it.

    Idempotency: if the target already exists with identical content, treat as
    success. If it exists with DIFFERENT content, that is a monotonicity
    violation (corruption signal) and raises SoulEditError.
    """
    _ensure_history_dir(history_dir)
    path = _backup_path(history_dir, version)
    if path.exists():
        try:
            existing_content = path.read_text(encoding="utf-8")
        except OSError:
            existing_content = None
        if existing_content == text:
            # Identical content: idempotent.
            logger.debug("soul.backup: v%d already exists with identical content (idempotent)", version)
            return
        raise SoulEditError(
            f"Backup v{version}.md already exists with DIFFERENT content: "
            "version collision detected. "
            "Aborting to preserve history integrity."
        )
    path.write_text(text, encoding="utf-8")
    # fsync to ensure backup is durable before the new soul is committed
    with open(path, "r+b") as f:
        os.fsync(f.fileno())


# ---------------------------------------------------------------------------
# Atomic write helper
# ---------------------------------------------------------------------------


def _atomic_write(soul_path: Path, text: str, pid: int | None = None) -> None:
    """Write text to soul_path atomically via temp-file rename.

    Steps:
    1. Write to workdir/.soul.md.tmp.<pid>
    2. fsync
    3. os.replace (atomic rename on same filesystem)
    """
    _pid = pid or os.getpid()
    tmp_path = soul_path.parent / f".soul.md.tmp.{_pid}"
    try:
        tmp_path.write_text(text, encoding="utf-8")
        with open(tmp_path, "r+b") as f:
            os.fsync(f.fileno())
        os.replace(tmp_path, soul_path)
    except Exception:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise


# ---------------------------------------------------------------------------
# soul.audit emit helper
# ---------------------------------------------------------------------------


async def _emit_soul_audit(
    notify: NotifyFn,
    tool: str,
    section: str,
    operation: str,
    outcome: str,
    reason: str,
    old_version: int,
    new_version: int,
    user_confirmed: bool,
    turn_id: str = "",
) -> None:
    """Emit a soul.audit notification to Swift.

    Carries section + reason only; never full content.
    Swift writes the actual events.db row on receiving this notification.
    Non-fatal: notify errors are logged, not re-raised.
    """
    params: dict[str, Any] = {
        "tool": tool,
        "section": section,
        "operation": operation,
        "outcome": outcome,
        "reason": reason[:200],          # truncate: no full content
        "old_version": old_version,
        "new_version": new_version,
        "user_confirmed": user_confirmed,
        "turn_id": turn_id,
    }
    try:
        await notify("soul.audit", params)
    except Exception as exc:  # non-fatal: audit failure must not block the edit
        logger.warning("soul.audit emit failed (non-fatal): %s", exc)


# ---------------------------------------------------------------------------
# SoulManager (self-write guard + mutation lock)
# ---------------------------------------------------------------------------


@dataclass
class SoulManager:
    """Holds the live Soul, last-known-good, paths, self-write guard, and
    the mutation lock.

    All soul mutations (handle_soul_edit, rollback_soul, reload_soul_from_disk,
    update_soul) MUST be called while holding ``_mutation_lock``. This prevents
    read-modify-write races from concurrent asyncio tasks.

    The self-write guard prevents FSEvents reloads from looping on the agent's
    own atomic writes. The editor sets _expected_write immediately before
    os.replace; the reload_soul handler checks it and short-circuits.

    Load-time stat: ``_load_mtime`` and ``_load_size`` capture the soul.md
    mtime+size at load time so handle_soul_edit can re-stat before committing
    and abort if a concurrent external edit occurred.

    Attributes:
        soul:              Current in-memory Soul (always valid).
        last_known_good:   Last Soul that was definitely valid (same as soul
                           unless the current live file is corrupt).
        soul_path:         Absolute path to workdir/soul.md.
        history_dir:       Absolute path to workdir/soul.history/.
        _expected_write:   (version, last_editor) we just wrote, or None.
                           Cleared after the matching reload consumes it.
        _write_ttl:        Monotonic time when _expected_write expires (2s TTL).
        _load_mtime:       mtime of soul.md at last load (lost-update guard).
        _load_size:        size of soul.md at last load (lost-update guard).
        _mutation_lock:    asyncio.Lock serialising all mutations.
    """

    soul: Soul
    last_known_good: Soul
    soul_path: Path
    history_dir: Path
    _expected_write: tuple[int, str] | None = field(default=None, repr=False)
    _write_ttl: float = field(default=0.0, repr=False)
    _load_mtime: float = field(default=0.0, repr=False)
    _load_size: int = field(default=0, repr=False)

    _SELF_WRITE_TTL_S: float = field(default=2.0, init=False, repr=False)

    # asyncio.Lock serialising all mutations.
    # dataclass fields can't hold asyncio.Lock directly (not picklable);
    # use a post-init to create it.
    _mutation_lock: asyncio.Lock = field(init=False, repr=False)

    def __post_init__(self) -> None:
        # Create the mutation lock and snapshot the load-time stat.
        self._mutation_lock = asyncio.Lock()
        self._capture_load_stat()

    def _capture_load_stat(self) -> None:
        """Capture mtime + size of soul_path for the lost-update guard."""
        try:
            st = self.soul_path.stat()
            self._load_mtime = st.st_mtime
            self._load_size = st.st_size
        except OSError:
            self._load_mtime = 0.0
            self._load_size = 0

    def set_expected_write(self, version: int, last_editor: str) -> None:
        """Set the self-write guard immediately before os.replace."""
        self._expected_write = (version, last_editor)
        self._write_ttl = time.monotonic() + self._SELF_WRITE_TTL_S

    def clear_expected_write(self) -> None:
        """Clear the self-write guard (call on rollback or cancelled write)."""
        self._expected_write = None

    def check_and_clear_self_write(self, version: int, last_editor: str) -> bool:
        """Return True if (version, last_editor) matches our expected write.

        Clears the guard if matched. Clears on TTL expiry regardless.
        """
        if time.monotonic() > self._write_ttl:
            self._expected_write = None
            return False
        if self._expected_write == (version, last_editor):
            self._expected_write = None
            return True
        return False

    def update_soul(self, new_soul: Soul) -> None:
        """Swap in a newly validated soul and update last_known_good.
        Also refreshes the load-time stat.
        """
        self.last_known_good = self.soul
        self.soul = new_soul
        self._capture_load_stat()

    @property
    def mutation_lock(self) -> asyncio.Lock:
        """Public accessor for the mutation lock. Module-level functions
        use this to avoid pyright reportPrivateUsage on _mutation_lock."""
        return self._mutation_lock

    @property
    def load_mtime(self) -> float:
        """Public accessor for the load-time mtime."""
        return self._load_mtime

    @property
    def load_size(self) -> int:
        """Public accessor for the load-time size."""
        return self._load_size

    def set_load_mtime(self, mtime: float) -> None:
        """Setter for load_mtime (used in tests to simulate concurrent modification)."""
        self._load_mtime = mtime


# ---------------------------------------------------------------------------
# Edit pipeline: handle_soul_edit
# ---------------------------------------------------------------------------


async def handle_soul_edit(
    args: dict[str, Any],
    soul_manager: SoulManager,
    soul_edits_this_turn: int,
    on_commit: Callable[[], None],
    ui_confirm_fn: UiConfirmFn,
    notify: NotifyFn,
    turn_id: str = "",
) -> tuple[bool, str]:
    """Run the soul-edit pipeline.

    Args:
        args:                 The soul.edit tool input dict.
        soul_manager:         SoulManager holding current Soul + paths.
        soul_edits_this_turn: Count of committed edits this turn (for rate-limit).
        on_commit:            Callback called only on commit (step 12); caller
                              increments the turn counter here.
        ui_confirm_fn:        Async callable for ui.confirm.
        notify:               Async callable for soul.changed / soul.audit.
        turn_id:              The originating turn's request_id (threaded into
                              soul.audit payloads so Activity Log rows correlate
                              to their turn). Empty string for rollback / tests.

    Returns:
        (ok: bool, message: str)
        ok=True  -> edit committed; new Soul loaded into soul_manager.
        ok=False -> edit rejected; soul_manager unchanged.

    soul.md is never written before all checks in steps 4-8 pass.
    Emits soul.audit on every outcome (success and all blocked reasons).
    Acquires soul_manager.mutation_lock for the full pipeline.
    """
    async with soul_manager.mutation_lock:
        return await _handle_soul_edit_locked(
            args=args,
            soul_manager=soul_manager,
            soul_edits_this_turn=soul_edits_this_turn,
            on_commit=on_commit,
            ui_confirm_fn=ui_confirm_fn,
            notify=notify,
            turn_id=turn_id,
        )


async def _handle_soul_edit_locked(
    args: dict[str, Any],
    soul_manager: SoulManager,
    soul_edits_this_turn: int,
    on_commit: Callable[[], None],
    ui_confirm_fn: UiConfirmFn,
    notify: NotifyFn,
    turn_id: str = "",
) -> tuple[bool, str]:
    """Inner implementation. Must be called while holding _mutation_lock."""

    section: str = str(args.get("section", ""))
    operation: str = str(args.get("operation", ""))
    content: str = str(args.get("content", ""))
    match_str: str | None = args.get("match")
    reason: str = str(args.get("reason", ""))[:200]
    soul_old = soul_manager.soul
    old_version = soul_old.frontmatter.version

    async def _blocked(block_reason: str, user_confirmed: bool = False) -> tuple[bool, str]:
        """Emit soul.audit blocked and return (False, block_reason)."""
        await _emit_soul_audit(
            notify=notify,
            tool="soul.edit",
            section=section,
            operation=operation,
            outcome="blocked",
            reason=block_reason,
            old_version=old_version,
            new_version=old_version,
            user_confirmed=user_confirmed,
            turn_id=turn_id,
        )
        return False, block_reason

    # -- Step 1: Rate-limit gate ------------------------------------------
    # Max 1 committed soul edit per turn. Rejected edits do not increment.
    if soul_edits_this_turn >= 1:
        logger.warning("soul.edit: rate-limited (already 1 committed edit this turn)")
        return await _blocked(
            "You may make at most one soul edit per turn. This edit was not applied."
        )

    # -- Step 3: Apply operation to produce candidate text ------------------
    try:
        candidate_text = _apply_operation(
            soul_old, section, operation, content, match_str
        )
    except SoulEditError as exc:
        logger.warning("soul.edit step3: apply failed: %s", exc)
        return await _blocked(str(exc))

    # -- Step 3a: Self-permission content filter ---------------------------
    # Only for autonomous sections + write operations (append_item / replace_section).
    if section in _AUTONOMOUS_SECTIONS and operation in ("append_item", "replace_section"):
        matched_pat = _check_self_permission(content)
        if matched_pat is not None:
            logger.warning(
                "soul.edit step3a: self_permission_rejected section=%s matched=%r",
                section, matched_pat,
            )
            return await _blocked(
                f"self_permission_rejected: candidate text matches a principle-contradicting "
                f"pattern ({matched_pat!r}). "
                "Best-effort filter; the real boundary is the Action Gate policy.",
            )

    # -- Step 3b: Size ceiling and bullet cap ----------------------------
    if operation in ("append_item", "replace_section"):
        # Measure only the rendered mutable body (identity + known_preferences +
        # active_directives + notes_to_self), not the whole candidate_text
        # (which includes frontmatter + Operating Principles). The 12 000-char
        # cap applies to mutable content only.
        #
        # We parse the candidate text to extract the four mutable sections.
        # If parsing fails, step 4 will catch it; here we fall back to the
        # full text length (conservative: prefer false rejects over silently
        # allowing an oversized soul).
        try:
            _candidate_soul_tmp = parse_soul(candidate_text)
            body_len = len(
                _candidate_soul_tmp.identity
                + _candidate_soul_tmp.known_preferences
                + _candidate_soul_tmp.active_directives
                + _candidate_soul_tmp.notes_to_self
            )
        except SoulParseError:
            # Parse failure handled in step 4; use full length conservatively.
            body_len = len(candidate_text)
        if body_len > _SOUL_BODY_MAX_CHARS:
            logger.warning(
                "soul.edit step3b: size_exceeded (candidate=%d chars > %d cap)",
                body_len, _SOUL_BODY_MAX_CHARS,
            )
            return await _blocked(
                "size_exceeded: soul.md is at capacity; "
                "remove or consolidate notes before adding more."
            )
        # Per-section bullet cap for autonomous sections
        if section in _AUTONOMOUS_SECTIONS:
            attr_map = {
                "known_preferences": "known_preferences",
                "active_directives": "active_directives",
                "notes_to_self": "notes_to_self",
            }
            # Count bullets in the candidate body (parse to get new section text)
            # Quick check: count bullet lines in candidate body by applying op
            attr = attr_map[section]
            candidate_body = getattr(soul_old, attr)
            if operation == "append_item":
                new_item_line = f"- {content}"
                candidate_body = (
                    (candidate_body.rstrip() + "\n" + new_item_line)
                    if candidate_body.strip()
                    else new_item_line
                )
            elif operation == "replace_section":
                candidate_body = content
            bullet_count = sum(
                1 for line in candidate_body.splitlines()
                if line.strip().startswith("- ")
            )
            if bullet_count > _SECTION_BULLET_MAX:
                logger.warning(
                    "soul.edit step3b: bullet cap exceeded section=%s bullets=%d",
                    section, bullet_count,
                )
                return await _blocked(
                    f"size_exceeded: section '{section}' has reached its {_SECTION_BULLET_MAX}-bullet "
                    "cap; remove or consolidate items before adding more."
                )

    # -- Step 4: Parse candidate → Soul_new --------------------------------
    try:
        soul_new = parse_soul(candidate_text)
    except SoulParseError as exc:
        logger.warning("soul.edit step4: candidate parse failed: %s", exc)
        return await _blocked(
            f"parse_failure: The proposed edit produces invalid soul.md ({exc}). "
            "Edit rejected. No changes written."
        )

    # -- Step 5: IMMUTABILITY CHECK ----------------------------------------
    # Defense in depth: runs even though step 3 only targeted a mutable section.
    # A transform bug or heading-smuggling in content would be caught here.
    imm_result = check_immutable(soul_old, soul_new)
    if isinstance(imm_result, ImmutableViolation):
        if imm_result.section == "schema_version":
            msg = "schema_invalid: schema_version cannot be changed by the agent."
        else:
            msg = (
                "immutable_violation: Operating Principles are immutable and can only be changed "
                "by the user directly editing soul.md."
            )
        logger.warning(
            "soul.edit step5: IMMUTABILITY VIOLATION section=%s", imm_result.section
        )
        return await _blocked(msg)

    # -- Step 6: EXCESSIVE-DELETION CHECK ----------------------------------
    user_confirmed_deletion = False
    del_pct = excessive_deletion(soul_old, soul_new)
    if del_pct > 0.50:
        diff_preview = "".join(
            difflib.unified_diff(
                soul_old.raw_text.splitlines(keepends=True),
                candidate_text.splitlines(keepends=True),
                fromfile="soul.md (current)",
                tofile="soul.md (proposed)",
                n=3,
            )
        )
        confirmed = await ui_confirm_fn(
            "Large soul edit - confirm?",
            (
                f"This edit removes {del_pct:.0%} of your soul file's mutable content. "
                "Apply it?"
            ),
            diff_preview,
        )
        if not confirmed:
            logger.info("soul.edit step6: user declined large-deletion edit")
            return await _blocked("excessive_deletion_declined: User declined the large soul edit.", user_confirmed=False)
        user_confirmed_deletion = True

    # -- Step 7: Identity-edit confirmation --------------------------------
    user_confirmed_identity = False
    if section == "identity":
        diff_preview = "".join(
            difflib.unified_diff(
                soul_old.identity.splitlines(keepends=True),
                soul_new.identity.splitlines(keepends=True),
                fromfile="Identity (current)",
                tofile="Identity (proposed)",
                n=3,
            )
        )
        confirmed = await ui_confirm_fn(
            "Edit Identity section?",
            "The agent is proposing to edit your Identity section.",
            diff_preview,
        )
        if not confirmed:
            logger.info("soul.edit step7: user declined identity edit")
            return await _blocked("identity_declined: User declined the Identity edit.", user_confirmed=False)
        user_confirmed_identity = True

    # -- Step 8: Schema validation of Soul_new ---------------------------
    full_result = validate_full(soul_old, soul_new, confirm_deletion=True)
    if not isinstance(full_result, Valid):
        logger.warning("soul.edit step8: validate_full failed: %s", full_result)
        return await _blocked(
            f"schema_invalid: Proposed soul.md fails validation ({full_result}). "
            "Edit rejected. No changes written."
        )

    # =================================================================
    # ALL CHECKS PASSED - from here on we write to disk.
    # =================================================================

    # -- Step 9: Bump frontmatter ----------------------------------------
    try:
        final_text = _bump_frontmatter(soul_old, candidate_text)
    except SoulEditError as exc:
        logger.error("soul.edit step9: frontmatter bump failed: %s", exc)
        return await _blocked(f"Internal error bumping frontmatter: {exc}")

    # Parse the final bumped text to get the in-memory Soul_new
    try:
        soul_final = parse_soul(final_text)
    except SoulParseError as exc:
        logger.error("soul.edit step9: final parse after bump failed: %s", exc)
        return await _blocked(f"Internal error: bumped soul does not parse ({exc})")

    # -- Step 10: Write versioned backup FIRST ----------------------------
    # Backup the current on-disk version before committing the new one.
    try:
        current_on_disk_text = soul_manager.soul_path.read_text(encoding="utf-8")
        _write_backup(
            soul_manager.history_dir,
            soul_old.frontmatter.version,
            current_on_disk_text,
        )
    except SoulEditError as exc:
        logger.error("soul.edit step10: backup failed: %s", exc)
        return await _blocked(f"Backup failed; edit aborted to preserve history: {exc}")
    except OSError as exc:
        logger.error("soul.edit step10: backup write error: %s", exc)
        return await _blocked(f"Backup write error; edit aborted: {exc}")

    # -- Step 10a: Pre-commit mtime/size re-stat (lost-update guard) -------
    try:
        st_now = soul_manager.soul_path.stat()
        if (
            abs(st_now.st_mtime - soul_manager.load_mtime) > 1e-6
            or st_now.st_size != soul_manager.load_size
        ):
            logger.warning(
                "soul.edit step10a: soul.md changed on disk (mtime %.3f→%.3f size %d→%d); aborting",
                soul_manager.load_mtime, st_now.st_mtime,
                soul_manager.load_size, st_now.st_size,
            )
            # Trigger a reload so the caller has a fresh copy
            try:
                fresh_text = soul_manager.soul_path.read_text(encoding="utf-8")
                fresh_soul = parse_soul(fresh_text)
                soul_manager.update_soul(fresh_soul)
            except Exception as reload_exc:
                logger.warning("soul.edit step10a: reload after concurrent_modification failed: %s", reload_exc)
            return await _blocked(
                "concurrent_modification: soul.md changed on disk; re-read and retry."
            )
    except OSError as exc:
        logger.warning("soul.edit step10a: stat failed (non-blocking): %s", exc)

    # -- Step 11: ATOMIC write -------------------------------------------
    new_version = soul_final.frontmatter.version
    # Set self-write guard BEFORE the rename.
    soul_manager.set_expected_write(new_version, "agent")
    try:
        _atomic_write(soul_manager.soul_path, final_text)
    except OSError as exc:
        logger.error("soul.edit step11: atomic write failed: %s", exc)
        soul_manager.clear_expected_write()  # clear guard on failure
        return await _blocked(f"Atomic write failed: {exc}")

    # -- Step 12: Increment turn counter (only on commit) -----------------
    on_commit()

    # -- Step 13: Reload in-memory ----------------------------------------
    soul_manager.update_soul(soul_final)
    logger.info(
        "soul.edit: committed v%d section=%s op=%s reason=%r",
        new_version, section, operation, reason,
    )

    # -- Step 14: Emit soul.changed notification --------------------------
    try:
        await notify(
            "soul.changed",
            {"version": new_version, "summary": reason or f"{section} updated"},
        )
    except Exception as exc:  # non-fatal: notify failure must not roll back the write
        logger.warning("soul.edit step14: notify failed (non-fatal): %s", exc)

    # -- Step 15: Emit soul.audit notification (success) ------------------
    user_confirmed = user_confirmed_deletion or user_confirmed_identity
    await _emit_soul_audit(
        notify=notify,
        tool="soul.edit",
        section=section,
        operation=operation,
        outcome="success",
        reason=reason,
        old_version=old_version,
        new_version=new_version,
        user_confirmed=user_confirmed,
        turn_id=turn_id,
    )

    # -- Return success --------------------------------------------------
    return True, f"soul.md updated to v{new_version} ({section})."


# ---------------------------------------------------------------------------
# rollback_soul
# ---------------------------------------------------------------------------


async def rollback_soul(
    target_version: int,
    soul_manager: SoulManager,
    notify: NotifyFn,
    turn_id: str = "",
) -> RollbackResult:
    """Restore soul.md to a historical version (non-destructive, moves forward).

    Emits soul.audit on both success and failure.
    Acquires soul_manager.mutation_lock for the full operation.

    Steps:
    1. Read soul.history/v<target_version>.md. Missing: error.
    2. Parse + validate the historical content. Invalid: reject.
       Validates TARGET, not current. A broken current does not block.
    3. Immutability check SKIPPED (user-initiated; user is trust root).
    4. Backup current live soul to soul.history/v<current>.md.
    5. Bump version to current+1, last_editor="user", last_edited=now.
    6. Atomic write. Reload. Emit soul.changed + soul.audit.

    Args:
        target_version: The soul.history/v<N>.md version to restore.
        soul_manager:   SoulManager holding current Soul + paths.
        notify:         Async callable for soul.changed / soul.audit.
        turn_id:        Always "" for rollback (UI-initiated, no agent turn).
                        Kept as a parameter for interface consistency.

    Returns:
        RollbackResult(ok=True/False, new_version=<int>).
    """
    async with soul_manager.mutation_lock:
        return await _rollback_soul_locked(
            target_version=target_version,
            soul_manager=soul_manager,
            notify=notify,
            turn_id=turn_id,
        )


async def _rollback_soul_locked(
    target_version: int,
    soul_manager: SoulManager,
    notify: NotifyFn,
    turn_id: str = "",
) -> RollbackResult:
    """Inner rollback. Must be called while holding _mutation_lock."""
    current_soul = soul_manager.soul
    old_version = current_soul.frontmatter.version

    async def _audit_blocked(reason: str) -> None:
        await _emit_soul_audit(
            notify=notify,
            tool="soul.rollback",
            section="",
            operation="rollback",
            outcome="blocked",
            reason=reason,
            old_version=old_version,
            new_version=old_version,
            user_confirmed=True,  # rollback is always user-initiated
            turn_id=turn_id,
        )

    # Step 1: Read historical version
    history_path = _backup_path(soul_manager.history_dir, target_version)
    if not history_path.exists():
        await _audit_blocked(f"soul.history/v{target_version}.md not found")
        raise SoulRollbackError(f"soul.history/v{target_version}.md not found")
    try:
        historical_text = history_path.read_text(encoding="utf-8")
    except OSError as exc:
        await _audit_blocked(f"Cannot read history v{target_version}: {exc}")
        raise SoulRollbackError(f"Cannot read history v{target_version}: {exc}") from exc

    # Step 2: Parse + validate historical content
    try:
        historical_soul = parse_soul(historical_text)
    except SoulParseError as exc:
        await _audit_blocked(f"soul.history/v{target_version}.md parse failed: {exc}")
        raise SoulRollbackError(
            f"soul.history/v{target_version}.md fails to parse: {exc}. "
            "A corrupt history version cannot be restored."
        ) from exc

    # Validate body structure (validate TARGET, not current)
    full_result = validate_full(None, historical_soul, confirm_deletion=True)
    if not isinstance(full_result, Valid):
        await _audit_blocked(f"soul.history/v{target_version}.md schema invalid: {full_result}")
        raise SoulRollbackError(
            f"soul.history/v{target_version}.md fails schema validation: {full_result}. "
            "A structurally invalid history version cannot be restored."
        )

    # Step 3: Immutability check SKIPPED (user-initiated; user is trust root).

    # Step 4: Backup current live soul.
    # If the live soul.md on disk is corrupt (parse fails), reading it and
    # writing it under current_soul.frontmatter.version would store garbage bytes
    # AND trigger the idempotency guard misfiring if a valid entry already exists.
    # Instead, back up last_known_good.raw_text (the last validated snapshot)
    # so history always contains valid, parseable content.
    # Attempt the on-disk text first; fall back to raw_text on failure.
    try:
        try:
            candidate_disk_text = soul_manager.soul_path.read_text(encoding="utf-8")
            # Verify the on-disk bytes are parseable before using them as backup.
            parse_soul(candidate_disk_text)
            backup_text = candidate_disk_text
        except (OSError, SoulParseError):
            # On-disk is unreadable or corrupt - back up the last-known-good snapshot.
            backup_text = soul_manager.last_known_good.raw_text
            logger.warning(
                "soul.rollback step4: live soul.md unreadable/corrupt; "
                "using last_known_good (v%d) as backup text",
                soul_manager.last_known_good.frontmatter.version,
            )
        _write_backup(
            soul_manager.history_dir,
            current_soul.frontmatter.version,
            backup_text,
        )
    except SoulEditError as exc:
        await _audit_blocked(f"Backup of current soul failed: {exc}")
        raise SoulRollbackError(f"Backup of current soul failed: {exc}") from exc
    except OSError as exc:
        await _audit_blocked(f"Backup write error: {exc}")
        raise SoulRollbackError(f"Backup write error: {exc}") from exc

    # Step 5: Build new text with bumped frontmatter
    new_version = current_soul.frontmatter.version + 1
    # Extract body from historical text and rebuild with new frontmatter
    from echo_brain.soul.loader import _split_frontmatter  # type: ignore[reportPrivateUsage]  # noqa: PLC0415

    try:
        _, historical_body = _split_frontmatter(historical_text)
    except SoulParseError as exc:
        await _audit_blocked(f"Cannot split historical frontmatter: {exc}")
        raise SoulRollbackError(f"Cannot split historical frontmatter: {exc}") from exc

    now_str = datetime.now(tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    new_frontmatter = (
        f"---\n"
        f"version: {new_version}\n"
        f"last_edited: {now_str}\n"
        f"last_editor: user\n"
        f"schema_version: {historical_soul.frontmatter.schema_version}\n"
        f"---\n"
    )
    final_text = new_frontmatter + "\n" + historical_body.lstrip()

    # Parse the final text to get the in-memory Soul
    try:
        soul_final = parse_soul(final_text)
    except SoulParseError as exc:
        await _audit_blocked(f"Final parse after rollback bump failed: {exc}")
        raise SoulRollbackError(f"Final parse after rollback bump failed: {exc}") from exc

    # Step 6: Atomic write.
    soul_manager.set_expected_write(new_version, "user")
    try:
        _atomic_write(soul_manager.soul_path, final_text)
    except OSError as exc:
        soul_manager.clear_expected_write()
        await _audit_blocked(f"Atomic write failed: {exc}")
        raise SoulRollbackError(f"Atomic write failed: {exc}") from exc

    # Reload in-memory
    soul_manager.update_soul(soul_final)
    logger.info(
        "soul.rollback: restored v%d as new v%d",
        target_version, new_version,
    )

    # Emit soul.changed.
    try:
        await notify(
            "soul.changed",
            {
                "version": new_version,
                "summary": f"Rolled back to v{target_version} as v{new_version}",
            },
        )
    except Exception as exc:  # non-fatal
        logger.warning("soul.rollback: notify failed (non-fatal): %s", exc)

    # Emit soul.audit (success).
    await _emit_soul_audit(
        notify=notify,
        tool="soul.rollback",
        section="",
        operation="rollback",
        outcome="success",
        reason=f"Rolled back to v{target_version}",
        old_version=old_version,
        new_version=new_version,
        user_confirmed=True,
        turn_id=turn_id,
    )

    return RollbackResult(ok=True, new_version=new_version)


# ---------------------------------------------------------------------------
# clear_soul_history
# ---------------------------------------------------------------------------


def clear_soul_history(history_dir: Path) -> int:
    """Delete all files in soul.history/. Returns the number of files deleted.

    This is the only deletion path; no auto-prune happens anywhere.
    """
    if not history_dir.exists():
        return 0
    deleted = 0
    for f in sorted(history_dir.iterdir()):
        if f.is_file():
            try:
                f.unlink()
                deleted += 1
            except OSError as exc:
                logger.warning("soul.clear_history: failed to delete %s: %s", f, exc)
    logger.info("soul.clear_history: deleted %d history files", deleted)
    return deleted


# ---------------------------------------------------------------------------
# reload_soul helper
# ---------------------------------------------------------------------------


async def reload_soul_from_disk(
    soul_manager: SoulManager,
    notify: NotifyFn,
) -> int:
    """Re-parse soul.md from disk and swap in on success.

    Acquires soul_manager.mutation_lock for the swap.

    Last-known-good fallback:
    - Valid: backup previous in-memory version to history, swap in, return new version.
    - Invalid: keep current in memory, log, return unchanged soul_version.

    Self-write loop prevention:
    - If the newly read (version, last_editor) matches the self-write guard,
      this is our own write: no-op, return current soul_version.

    Returns:
        The soul_version after the reload (possibly unchanged on failure or self-write).
    """
    async with soul_manager.mutation_lock:
        return await _reload_soul_from_disk_locked(soul_manager, notify)


async def _reload_soul_from_disk_locked(
    soul_manager: SoulManager,
    notify: NotifyFn,
) -> int:
    """Inner reload. Must be called while holding _mutation_lock."""
    try:
        text = soul_manager.soul_path.read_text(encoding="utf-8")
    except OSError as exc:
        logger.error("soul.reload: cannot read soul.md: %s", exc)
        return soul_manager.soul.frontmatter.version

    try:
        new_soul = parse_soul(text)
    except SoulParseError as exc:
        logger.error("soul.reload: parse failed (%s); keeping last-known-good", exc)
        return soul_manager.soul.frontmatter.version

    # Self-write guard check.
    if soul_manager.check_and_clear_self_write(
        new_soul.frontmatter.version,
        new_soul.frontmatter.last_editor,
    ):
        logger.debug(
            "soul.reload: recognized self-write v%d; no-op",
            new_soul.frontmatter.version,
        )
        return soul_manager.soul.frontmatter.version

    # Tamper-evidence: run check_immutable against the last-known-good to detect
    # Operating Principles or schema_version changes. The user is the trust root,
    # so we do NOT block the reload. We emit a warning chat message and a flagged
    # soul.audit row so any obfuscation that bypasses the Swift protected-path guard
    # is still detectable in the Activity Log.
    prev_soul: Soul = soul_manager.soul
    # int() casts: pyright loses the Soul type through the parse_soul import.
    prev_version: int = int(prev_soul.frontmatter.version)
    imm_result = check_immutable(prev_soul, new_soul)
    if isinstance(imm_result, ImmutableViolation):
        old_sv: int = int(prev_soul.frontmatter.schema_version)  # type: ignore[reportUnknownMemberType]
        new_sv: int = int(new_soul.frontmatter.schema_version)  # type: ignore[reportUnknownMemberType]
        new_ver: int = int(new_soul.frontmatter.version)        # type: ignore[reportUnknownMemberType]
        logger.warning(
            "soul.reload: PRINCIPLE/SCHEMA_VERSION CHANGE DETECTED "
            "(v%d->v%d, schema %d->%d, section=%r) -- "
            "user is trust root, reload proceeds; tamper-evidence emitted",
            prev_version, new_ver, old_sv, new_sv, imm_result.section,
        )
        # Emit system-role chat warning (tamper-evidence; not a block).
        try:
            await notify(
                "ui.show_in_chat",
                {
                    "role": "system",
                    "content": (
                        f"⚠️ Your agent's Operating Principles changed in soul.md "
                        f"(v{prev_version} to v{new_ver}). "
                        "If you didn't make this change, review it in Settings > Soul."
                    ),
                },
            )
        except Exception as exc:  # non-fatal: tamper warning must not block reload
            logger.warning("soul.reload: tamper-evidence ui.show_in_chat failed (non-fatal): %s", exc)
        # Emit soul.audit with principles_changed_external outcome (high-signal tamper indicator).
        await _emit_soul_audit(
            notify=notify,
            tool="soul.reload",
            section=imm_result.section,
            operation="reload",
            outcome="principles_changed_external",
            reason=f"Operating Principles or schema_version changed via external reload (v{prev_version} to v{new_ver})",
            old_version=prev_version,
            new_version=new_ver,
            user_confirmed=False,
            turn_id="",
        )

    # Valid external edit: backup the previous in-memory version to history.
    try:
        _write_backup(
            soul_manager.history_dir,
            prev_version,
            soul_manager.soul.raw_text,
        )
    except (SoulEditError, OSError) as exc:
        logger.warning(
            "soul.reload: backup of v%d failed (non-fatal): %s", prev_version, exc
        )

    soul_manager.update_soul(new_soul)
    logger.info(
        "soul.reload: swapped in v%d (from disk)", new_soul.frontmatter.version
    )

    # Emit soul.changed.
    try:
        await notify(
            "soul.changed",
            {
                "version": new_soul.frontmatter.version,
                "summary": "Reloaded from disk (external edit)",
            },
        )
    except Exception as exc:  # non-fatal
        logger.warning("soul.reload: notify failed (non-fatal): %s", exc)

    return new_soul.frontmatter.version
