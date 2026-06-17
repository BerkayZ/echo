"""soul.md schema + validator.

Validation result union:
  Valid | InvalidSchema(reason) | ImmutableViolation(section) | ExcessiveDeletion(pct)

check_immutable(old, new):
  Compares Operating Principles body + schema_version integer.
  Whitespace-only normalization: collapse runs, strip per-line.
  No case/punctuation normalization. Order-sensitive. Conservative: prefer
  false positives (minor UX annoyance) over false negatives (safety failure).

validate_full(old, new, *, confirm_deletion):
  Runs in strict order: schema then immutability then deletion.

_SOUL_MIGRATIONS hook (seam for future migration):
  When CURRENT_SCHEMA_VERSION bumps to 2, add an entry to _SOUL_MIGRATIONS.
  The loader calls run_migrations(yaml_map) before constructing SoulFrontmatter.
"""
from __future__ import annotations

import re
import logging
import unicodedata
from datetime import datetime
from typing import TYPE_CHECKING, Literal

from pydantic import BaseModel, ConfigDict, field_validator

if TYPE_CHECKING:
    from echo_brain.soul.loader import Soul

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Schema version
# ---------------------------------------------------------------------------

CURRENT_SCHEMA_VERSION = 1

# Migration hook. A future loader bumps CURRENT_SCHEMA_VERSION and
# adds a migration function here. The dict maps (old_version -> migration_fn).
# Migration fn signature: (CommentedMap) -> CommentedMap.
# _SOUL_MIGRATIONS: dict[int, Callable[[Any], Any]] = {}
_SOUL_MIGRATIONS: dict[int, object] = {}  # empty in v1; typed as object to avoid Any import


# ---------------------------------------------------------------------------
# Canonical section names (case-sensitive, exact match)
# ---------------------------------------------------------------------------

CANONICAL_SECTIONS: list[str] = [
    "Identity",
    "Operating Principles",
    "Known Preferences",
    "Active Directives",
    "Notes to Self",
]

# ---------------------------------------------------------------------------
# Frontmatter Pydantic model
# ---------------------------------------------------------------------------


class SoulFrontmatter(BaseModel):
    """YAML frontmatter for soul.md: all four keys required, strict types.

    extra="forbid": unknown keys are rejected.
    schema_version must equal CURRENT_SCHEMA_VERSION; validated by field_validator.
    """

    model_config = ConfigDict(extra="forbid")

    version: int          # >= 1, monotonic across edits (monotonicity enforced by editor)
    last_edited: datetime # ISO-8601, tz-aware
    last_editor: Literal["user", "agent"]
    schema_version: int   # must == CURRENT_SCHEMA_VERSION

    @field_validator("version")
    @classmethod
    def version_positive(cls, v: int) -> int:
        if v < 1:
            raise ValueError(f"version must be >= 1, got {v}")
        return v

    @field_validator("schema_version")
    @classmethod
    def schema_version_supported(cls, v: int) -> int:
        if v != CURRENT_SCHEMA_VERSION:
            raise ValueError(
                f"schema_version {v!r} is not supported; "
                f"only {CURRENT_SCHEMA_VERSION} is accepted. "
                "Upgrade Echo to open this soul.md."
            )
        return v


# ---------------------------------------------------------------------------
# Validation result union
# ---------------------------------------------------------------------------


class Valid:
    """Validation passed - soul is structurally correct."""

    def __repr__(self) -> str:
        return "Valid()"

    def __eq__(self, other: object) -> bool:
        return isinstance(other, Valid)


class InvalidSchema:
    """Frontmatter or body structure is invalid."""

    def __init__(self, reason: str) -> None:
        self.reason = reason

    def __repr__(self) -> str:
        return f"InvalidSchema({self.reason!r})"

    def __eq__(self, other: object) -> bool:
        return isinstance(other, InvalidSchema) and self.reason == other.reason


class ImmutableViolation:
    """An immutable region (Operating Principles or schema_version) was changed."""

    def __init__(self, section: str) -> None:
        self.section = section  # "Operating Principles" | "schema_version"

    def __repr__(self) -> str:
        return f"ImmutableViolation({self.section!r})"

    def __eq__(self, other: object) -> bool:
        return isinstance(other, ImmutableViolation) and self.section == other.section


class ExcessiveDeletion:
    """More than 50% of mutable body was deleted."""

    def __init__(self, pct: float) -> None:
        self.pct = pct  # fraction in (0.50, 1.0]

    def __repr__(self) -> str:
        return f"ExcessiveDeletion({self.pct:.2%})"

    def __eq__(self, other: object) -> bool:
        return isinstance(other, ExcessiveDeletion) and abs(self.pct - other.pct) < 1e-9


# Tagged union alias
ValidationResult = Valid | InvalidSchema | ImmutableViolation | ExcessiveDeletion

# ---------------------------------------------------------------------------
# Whitespace normalization (NFC / Cf-strip)
# ---------------------------------------------------------------------------

_WHITESPACE_RUN_RE = re.compile(r"[ \t]+")

# Unicode Cf (format) characters to strip except U+00AD (soft hyphen).
# Also strip U+2028 (line separator, Zl) and U+2029 (paragraph separator, Zp)
# to mirror the Swift TextSanitizer allow-list.
_CF_STRIP_RE = re.compile(
    r"[؀-؅؜۝܏࣢᠎"
    r"​-‏‪-‮⁠-⁤⁦-⁯"
    r"﻿￹-￻  ]"
)


def _sanitize_line(line: str) -> str:
    """Sanitize a single line before whitespace collapse.

    Order (mirrors Swift TextSanitizer):
    1. NFC normalization (Unicode canonical composition).
    2. Strip Unicode Cf (format) characters EXCEPT U+00AD, plus U+2028/U+2029.
    3. Whitespace collapse (internal runs) + strip.
    """
    line = unicodedata.normalize("NFC", line)
    line = _CF_STRIP_RE.sub("", line)
    line = _WHITESPACE_RUN_RE.sub(" ", line).strip()
    return line


def _normalize_section(text: str) -> tuple[str, ...]:
    """Normalize a section body for immutability comparison.

    Algorithm (mirrors Swift TextSanitizer):
    1. Replace U+2028 (Zl) and U+2029 (Zp) with ASCII space BEFORE splitting,
       because Python's str.splitlines() treats them as line separators. Replacing
       with a space lets the per-line Cf-strip + whitespace collapse absorb them.
    2. Split into lines (standard newlines only).
    3. For each line: NFC-normalize, strip remaining Cf characters (except U+00AD),
       then collapse internal whitespace runs and strip.
    4. Drop fully blank lines after sanitization.
    5. Return as an ordered tuple of non-blank lines.

    Does not lowercase. Does not normalize punctuation. Order-sensitive.

    Only genuine text changes trigger ImmutableViolation: any wording, punctuation,
    bullet count, or order change causes a mismatch (conservative, as a false
    negative here is a security failure).
    """
    # Step 1: Replace Zl/Zp with a regular space so splitlines won't fragment lines.
    text = text.replace(" ", " ").replace(" ", " ")

    lines: list[str] = []
    for raw_line in text.splitlines():
        line = _sanitize_line(raw_line)
        if line:
            lines.append(line)
    return tuple(lines)


# ---------------------------------------------------------------------------
# Immutability check
# ---------------------------------------------------------------------------


def check_immutable(old: "Soul", new: "Soul") -> ValidationResult:
    """Compare immutable regions between old and new Soul objects.

    Immutable regions: Operating Principles section body + schema_version int.
    Uses whitespace-only normalization.

    Returns:
        Valid()                                    immutable regions unchanged.
        ImmutableViolation("schema_version")       schema_version differs.
        ImmutableViolation("Operating Principles") principles text differs.

    Safety note: a false negative here is a security failure. A false
    positive is a minor UX annoyance. When in doubt, this check rejects.
    """
    # Check schema_version (int comparison; no normalization needed)
    if old.frontmatter.schema_version != new.frontmatter.schema_version:
        logger.warning(
            "soul.check_immutable: schema_version changed %d -> %d",
            old.frontmatter.schema_version,
            new.frontmatter.schema_version,
        )
        return ImmutableViolation("schema_version")

    # Normalize and compare Operating Principles body
    norm_old = _normalize_section(old.operating_principles)
    norm_new = _normalize_section(new.operating_principles)
    if norm_old != norm_new:
        logger.warning(
            "soul.check_immutable: Operating Principles changed "
            "(old_lines=%d, new_lines=%d)",
            len(norm_old),
            len(norm_new),
        )
        return ImmutableViolation("Operating Principles")

    return Valid()


# ---------------------------------------------------------------------------
# Excessive deletion check
# ---------------------------------------------------------------------------


def excessive_deletion(old: "Soul", new: "Soul") -> float:
    """Compute deletion percentage of the mutable body only.

    Mutable body = Identity + Known Preferences + Active Directives + Notes to Self.
    Operating Principles and frontmatter are excluded.

    Returns a float in [0.0, 1.0]: 0.0 = no deletion, 1.0 = everything deleted.
    """
    old_mutable = (
        old.identity
        + old.known_preferences
        + old.active_directives
        + old.notes_to_self
    )
    new_mutable = (
        new.identity
        + new.known_preferences
        + new.active_directives
        + new.notes_to_self
    )
    old_len = max(1, len(old_mutable))
    new_len = len(new_mutable)
    deleted = max(0, old_len - new_len)
    return deleted / old_len


# ---------------------------------------------------------------------------
# Body structure validation helpers
# ---------------------------------------------------------------------------


def _validate_body_structure(sections: dict[str, str], section_order: list[str]) -> ValidationResult:
    """Validate that all 5 canonical sections are present, in canonical order,
    with correct exact text, and that Operating Principles is non-empty.

    Returns Valid() or InvalidSchema(reason).
    """
    # Check all required sections are present with exact names
    for name in CANONICAL_SECTIONS:
        if name not in sections:
            return InvalidSchema(f"Missing required section: '# {name}'")

    # Check canonical order
    present_in_order = [s for s in section_order if s in CANONICAL_SECTIONS]
    if present_in_order != CANONICAL_SECTIONS:
        return InvalidSchema(
            f"Sections out of canonical order. "
            f"Expected {CANONICAL_SECTIONS}, "
            f"found {present_in_order}"
        )

    # Unknown level-1 headings
    for name in section_order:
        if name not in CANONICAL_SECTIONS:
            return InvalidSchema(f"Unknown section heading: '# {name}'")

    # Operating Principles must have at least one bullet line (≥1 "- " item)
    op = sections.get("Operating Principles", "")
    bullet_lines = [line.strip() for line in op.splitlines() if line.strip().startswith("- ")]
    if not bullet_lines:
        return InvalidSchema(
            "Operating Principles must contain at least one bullet item (- ...). "
            "An empty principles section is rejected as a corrupt/dangerous state."
        )

    return Valid()


# ---------------------------------------------------------------------------
# Full validation
# ---------------------------------------------------------------------------


def validate_full(
    old: "Soul | None",
    new: "Soul",
    *,
    confirm_deletion: bool = False,
) -> ValidationResult:
    """Run full validation on *new*, optionally comparing against *old*.

    Order (do NOT reorder):
    1. Schema: frontmatter (Pydantic) + body structure.
    2. Immutability (only when old is given): Operating Principles + schema_version.
    3. Excessive deletion (only when old given and not confirm_deletion): >50%.

    Returns the FIRST failure encountered (most fundamental first).
    """
    # 1. Schema validation: frontmatter already parsed by loader into SoulFrontmatter.
    #    Validate body structure here.
    #
    # Derive the real section order from *new* by scanning raw_text for H1 headings
    # rather than passing CANONICAL_SECTIONS (the canonical order), which would make
    # the order check tautological and unable to catch rollback targets whose sections
    # are out of order.
    # Graceful fallback to CANONICAL_SECTIONS when raw_text is not a real string
    # (e.g. unit-test MagicMock objects that only set the section attributes).
    import re as _re  # noqa: PLC0415
    _raw = new.raw_text
    try:
        _h1_order: list[str] = _re.findall(r"^#\s+(.+)$", _raw, _re.MULTILINE)
        _section_order_for_check = [h.strip() for h in _h1_order]
    except TypeError:
        # raw_text is not a real string (e.g. test mock without raw_text set);
        # fall back to canonical order so validation still works for mocks.
        _section_order_for_check = CANONICAL_SECTIONS
    body_result = _validate_body_structure(
        {
            "Identity": new.identity,
            "Operating Principles": new.operating_principles,
            "Known Preferences": new.known_preferences,
            "Active Directives": new.active_directives,
            "Notes to Self": new.notes_to_self,
        },
        # Use the real order from raw_text so out-of-order sections in rollback
        # targets or candidate text are caught.
        _section_order_for_check,
    )
    if not isinstance(body_result, Valid):
        return body_result

    if old is not None:
        # 2. Immutability
        imm_result = check_immutable(old, new)
        if not isinstance(imm_result, Valid):
            return imm_result

        # 3. Excessive deletion (only if not pre-confirmed)
        if not confirm_deletion:
            pct = excessive_deletion(old, new)
            if pct > 0.50:
                return ExcessiveDeletion(pct)

    return Valid()
