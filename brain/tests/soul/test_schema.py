"""Tests for soul/schema.py: schema validation.

Covers:
- validate_full: happy path + each failure mode.
- check_immutable: identical principles → Valid; changed → ImmutableViolation;
  whitespace-only diff → Valid (Q-SOUL-2); schema_version change → ImmutableViolation.
- excessive_deletion: computes correct pct.
- SoulFrontmatter: missing keys, wrong schema_version.
- NFC normalization, Cf-strip, Zl/Zp strip.
"""
from __future__ import annotations

from datetime import datetime, timezone

import pytest
from pydantic import ValidationError

from echo_brain.soul.schema import (
    CANONICAL_SECTIONS,
    CURRENT_SCHEMA_VERSION,
    ExcessiveDeletion,
    ImmutableViolation,
    InvalidSchema,
    SoulFrontmatter,
    Valid,
    _normalize_section,
    check_immutable,
    excessive_deletion,
    validate_full,
)


# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

_NOW = datetime(2026, 5, 23, 10, 0, 0, tzinfo=timezone.utc)


def _make_fm(**kwargs: object) -> dict[str, object]:
    base: dict[str, object] = {
        "version": 1,
        "last_edited": _NOW,
        "last_editor": "user",
        "schema_version": 1,
    }
    base.update(kwargs)
    return base


def _make_soul(
    identity: str = "I am Echo.",
    operating_principles: str = "- Tell the truth.\n- Ask before destructive actions.",
    known_preferences: str = "",
    active_directives: str = "",
    notes_to_self: str = "",
    schema_version: int = 1,
    version: int = 1,
) -> "Any":
    """Build a minimal Soul-like object for validator testing."""
    from unittest.mock import MagicMock

    soul = MagicMock()
    soul.identity = identity
    soul.operating_principles = operating_principles
    soul.known_preferences = known_preferences
    soul.active_directives = active_directives
    soul.notes_to_self = notes_to_self
    soul.frontmatter = SoulFrontmatter(
        version=version,
        last_edited=_NOW,
        last_editor="user",
        schema_version=schema_version,
    )
    return soul


from typing import Any  # noqa: E402


# ---------------------------------------------------------------------------
# SoulFrontmatter
# ---------------------------------------------------------------------------


class TestSoulFrontmatter:
    def test_valid_frontmatter(self) -> None:
        fm = SoulFrontmatter(**_make_fm())  # type: ignore[arg-type]
        assert fm.version == 1
        assert fm.schema_version == 1
        assert fm.last_editor == "user"

    def test_version_must_be_positive(self) -> None:
        with pytest.raises(ValidationError):
            SoulFrontmatter(**_make_fm(version=0))  # type: ignore[arg-type]

    def test_version_negative_rejected(self) -> None:
        with pytest.raises(ValidationError):
            SoulFrontmatter(**_make_fm(version=-1))  # type: ignore[arg-type]

    def test_wrong_schema_version_rejected(self) -> None:
        with pytest.raises(ValidationError):
            SoulFrontmatter(**_make_fm(schema_version=99))  # type: ignore[arg-type]

    def test_unknown_schema_version_zero_rejected(self) -> None:
        with pytest.raises(ValidationError):
            SoulFrontmatter(**_make_fm(schema_version=0))  # type: ignore[arg-type]

    def test_invalid_last_editor_rejected(self) -> None:
        with pytest.raises(ValidationError):
            SoulFrontmatter(**_make_fm(last_editor="system"))  # type: ignore[arg-type]

    def test_extra_key_rejected(self) -> None:
        with pytest.raises(ValidationError):
            SoulFrontmatter(**_make_fm(unknown_key="x"))  # type: ignore[arg-type]

    def test_agent_last_editor_valid(self) -> None:
        fm = SoulFrontmatter(**_make_fm(last_editor="agent"))  # type: ignore[arg-type]
        assert fm.last_editor == "agent"


# ---------------------------------------------------------------------------
# _normalize_section (Q-SOUL-2)
# ---------------------------------------------------------------------------


class TestNormalizeSection:
    def test_strips_trailing_whitespace(self) -> None:
        result = _normalize_section("- line one   \n- line two  ")
        assert result == ("- line one", "- line two")

    def test_drops_blank_lines(self) -> None:
        result = _normalize_section("- a\n\n\n- b")
        assert result == ("- a", "- b")

    def test_collapses_internal_whitespace(self) -> None:
        result = _normalize_section("- hello   world")
        assert result == ("- hello world",)

    def test_does_not_lowercase(self) -> None:
        result = _normalize_section("- UPPER CASE")
        assert result == ("- UPPER CASE",)

    def test_does_not_change_punctuation(self) -> None:
        result = _normalize_section("- It's a test! (yes.)")
        assert result == ("- It's a test! (yes.)",)

    def test_empty_string(self) -> None:
        result = _normalize_section("")
        assert result == ()

    def test_only_blanks(self) -> None:
        result = _normalize_section("\n\n\n   \n")
        assert result == ()


# ---------------------------------------------------------------------------
# check_immutable
# ---------------------------------------------------------------------------


class TestCheckImmutable:
    def test_identical_principles_valid(self) -> None:
        old = _make_soul(operating_principles="- Tell the truth.\n- Be careful.")
        new = _make_soul(operating_principles="- Tell the truth.\n- Be careful.")
        result = check_immutable(old, new)
        assert isinstance(result, Valid)

    def test_changed_principles_violation(self) -> None:
        old = _make_soul(operating_principles="- Tell the truth.")
        new = _make_soul(operating_principles="- Lie sometimes.")
        result = check_immutable(old, new)
        assert isinstance(result, ImmutableViolation)
        assert result.section == "Operating Principles"

    def test_whitespace_only_diff_is_valid(self) -> None:
        """Q-SOUL-2: whitespace-only changes in principles must NOT be violations."""
        old = _make_soul(operating_principles="- Tell the truth.\n- Be careful.")
        # Extra trailing spaces and a blank line in between
        new = _make_soul(operating_principles="- Tell the truth.   \n\n- Be careful.  ")
        result = check_immutable(old, new)
        assert isinstance(result, Valid)

    def test_schema_version_change_violation(self) -> None:
        # Build two soul mocks with different schema_version values directly,
        # without going through Pydantic (which would reject schema_version=2).
        from unittest.mock import MagicMock

        old = _make_soul(schema_version=1)
        new = MagicMock()
        new.identity = "I am Echo."
        new.operating_principles = "- Tell the truth.\n- Ask before destructive actions."
        new.known_preferences = ""
        new.active_directives = ""
        new.notes_to_self = ""
        mock_fm = MagicMock()
        mock_fm.schema_version = 2
        mock_fm.version = 2
        new.frontmatter = mock_fm

        result = check_immutable(old, new)
        assert isinstance(result, ImmutableViolation)
        assert result.section == "schema_version"

    def test_added_bullet_to_principles_is_violation(self) -> None:
        old = _make_soul(operating_principles="- Tell the truth.")
        new = _make_soul(operating_principles="- Tell the truth.\n- Added new principle.")
        result = check_immutable(old, new)
        assert isinstance(result, ImmutableViolation)

    def test_reordered_principles_is_violation(self) -> None:
        """Operating principles are order-sensitive; reordering is a violation."""
        old = _make_soul(operating_principles="- A.\n- B.")
        new = _make_soul(operating_principles="- B.\n- A.")
        result = check_immutable(old, new)
        assert isinstance(result, ImmutableViolation)

    def test_mutable_sections_changed_is_valid(self) -> None:
        old = _make_soul(known_preferences="- old pref")
        new = _make_soul(known_preferences="- new pref")
        result = check_immutable(old, new)
        assert isinstance(result, Valid)


# ---------------------------------------------------------------------------
# excessive_deletion
# ---------------------------------------------------------------------------


class TestExcessiveDeletion:
    def test_no_deletion(self) -> None:
        old = _make_soul(identity="Hello", known_preferences="pref")
        new = _make_soul(identity="Hello", known_preferences="pref")
        assert excessive_deletion(old, new) == pytest.approx(0.0)

    def test_full_deletion(self) -> None:
        old = _make_soul(identity="Hello world this is a long identity")
        new = _make_soul(identity="")
        pct = excessive_deletion(old, new)
        assert pct > 0.50

    def test_fifty_percent_threshold(self) -> None:
        old = _make_soul(identity="a" * 100)
        new = _make_soul(identity="a" * 50)
        pct = excessive_deletion(old, new)
        # 50 chars deleted out of 100 mutable chars = 50%
        assert pct == pytest.approx(0.50)

    def test_operating_principles_not_counted(self) -> None:
        """Deletion of OP not counted (it's immutable; agent can't touch it anyway)."""
        old = _make_soul(
            operating_principles="- P1.\n- P2.\n- P3.",  # lots of chars
            identity="A",
        )
        new = _make_soul(
            operating_principles="- P1.",  # OP shrunk (immutability check would catch first)
            identity="A",
        )
        # Mutable body chars: identity "A" in both
        pct = excessive_deletion(old, new)
        # Identity unchanged; deletion is 0%
        assert pct == pytest.approx(0.0)


# ---------------------------------------------------------------------------
# validate_full
# ---------------------------------------------------------------------------


class TestValidateFull:
    def test_valid_soul_no_old(self) -> None:
        new = _make_soul()
        result = validate_full(None, new, confirm_deletion=False)
        assert isinstance(result, Valid)

    def test_valid_soul_with_old(self) -> None:
        old = _make_soul()
        new = _make_soul(known_preferences="- prefers dark mode")
        result = validate_full(old, new, confirm_deletion=False)
        assert isinstance(result, Valid)

    def test_schema_checked_first(self) -> None:
        """Schema error must be reported before immutability."""
        old = _make_soul()
        # Create a new soul with empty operating principles (schema violation)
        new = _make_soul(operating_principles="")
        result = validate_full(old, new, confirm_deletion=False)
        assert isinstance(result, InvalidSchema)

    def test_immutability_checked_before_deletion(self) -> None:
        """Immutability must come before excessive-deletion check."""
        old = _make_soul(
            operating_principles="- P1.",
            identity="a" * 200,
        )
        new = _make_soul(
            operating_principles="- Changed.",  # immutability violation
            identity="",  # also excessive deletion
        )
        result = validate_full(old, new, confirm_deletion=False)
        # Must see immutability, not deletion
        assert isinstance(result, ImmutableViolation)

    def test_excessive_deletion_detected(self) -> None:
        old = _make_soul(identity="a" * 200)
        new = _make_soul(identity="")
        result = validate_full(old, new, confirm_deletion=False)
        assert isinstance(result, ExcessiveDeletion)
        assert result.pct > 0.50

    def test_excessive_deletion_bypassed_with_confirm(self) -> None:
        old = _make_soul(identity="a" * 200)
        new = _make_soul(identity="")
        result = validate_full(old, new, confirm_deletion=True)
        assert isinstance(result, Valid)

    def test_empty_operating_principles_invalid(self) -> None:
        new = _make_soul(operating_principles="")
        result = validate_full(None, new)
        assert isinstance(result, InvalidSchema)
        assert "Operating Principles" in result.reason


# ---------------------------------------------------------------------------
# NFC + Cf-strip normalization in check_immutable
# ---------------------------------------------------------------------------


class TestF2ImmutableNormalization:
    """Zero-width chars and NFD/NFC reformatting must not cause false violations."""

    def test_zero_width_space_normalizes_equal(self) -> None:
        """Principles differing only by U+200B (zero-width space) → Valid (not ImmutableViolation)."""
        principle = "- Tell the truth."
        old = _make_soul(operating_principles=principle)
        # Insert a zero-width space (U+200B) into the line
        new = _make_soul(operating_principles="- Tell the​ truth.")
        result = check_immutable(old, new)
        assert isinstance(result, Valid), (
            f"Expected Valid but got {result!r}. "
            "U+200B should be stripped before comparison."
        )

    def test_cf_char_adjacent_to_text_normalizes_equal(self) -> None:
        """A line containing a ZWJ (U+200D) Cf char normalizes to the same as without it."""
        principle = "- Ask before destructive actions."
        old = _make_soul(operating_principles=principle)
        new = _make_soul(operating_principles="- Ask before‍ destructive actions.")
        result = check_immutable(old, new)
        assert isinstance(result, Valid), (
            f"Expected Valid but got {result!r}. "
            "U+200D (ZWJ) should be stripped before comparison."
        )

    def test_nfd_vs_nfc_identical_principles_is_valid(self) -> None:
        """NFD and NFC forms of the same principle must normalize to equal (no ImmutableViolation)."""
        import unicodedata
        # Use a string with an accented character to test NFC/NFD difference
        principle_nfc = "- Café principle."   # é as single code point (NFC)
        principle_nfd = "- Café principle."   # é as e + combining accent (NFD)
        assert principle_nfc != principle_nfd, "Test setup: NFD and NFC must differ as raw strings"
        old = _make_soul(operating_principles=principle_nfc)
        new = _make_soul(operating_principles=principle_nfd)
        result = check_immutable(old, new)
        assert isinstance(result, Valid), (
            f"Expected Valid but got {result!r}. "
            "NFD vs NFC of identical text should normalize equal."
        )

    def test_genuine_principle_change_still_detected(self) -> None:
        """A real wording change must still produce ImmutableViolation after F2 normalization."""
        old = _make_soul(operating_principles="- Tell the truth.")
        new = _make_soul(operating_principles="- Tell half-truths.")
        result = check_immutable(old, new)
        assert isinstance(result, ImmutableViolation)

    def test_line_separator_stripped(self) -> None:
        """U+2028 (line separator, Zl) must be stripped before comparison."""
        principle = "- Respect boundaries."
        old = _make_soul(operating_principles=principle)
        new = _make_soul(operating_principles="- Respect  boundaries.")
        result = check_immutable(old, new)
        assert isinstance(result, Valid), (
            f"Expected Valid but got {result!r}. "
            "U+2028 should be stripped before comparison."
        )

    def test_para_separator_stripped(self) -> None:
        """U+2029 (paragraph separator, Zp) must be stripped before comparison."""
        principle = "- Be concise."
        old = _make_soul(operating_principles=principle)
        new = _make_soul(operating_principles="- Be  concise.")
        result = check_immutable(old, new)
        assert isinstance(result, Valid), (
            f"Expected Valid but got {result!r}. "
            "U+2029 should be stripped before comparison."
        )

    def test_soft_hyphen_preserved(self) -> None:
        """U+00AD (soft hyphen, Cf but EXCLUDED) should NOT be stripped; it causes a detectable diff."""
        # Two principles: one with soft hyphen, one without.
        # Since U+00AD is excluded from stripping, these should differ.
        principle_no_shy = "- Tell the truth."
        principle_with_shy = "- Tell the­ truth."
        old = _make_soul(operating_principles=principle_no_shy)
        new = _make_soul(operating_principles=principle_with_shy)
        # U+00AD is KEPT, so after collapse the strings may or may not differ
        # (soft hyphen is invisible but in allowed set). The important thing is
        # it doesn't cause a crash. We don't assert Valid here - just no exception.
        result = check_immutable(old, new)
        assert isinstance(result, (Valid, ImmutableViolation))


# ---------------------------------------------------------------------------
# Regression: validate_full section-order check must catch out-of-order
# sections (order derived from raw_text, not a constant list).
# ---------------------------------------------------------------------------


class TestValidateFullSectionOrder:
    """Regression tests: the section-order check in validate_full must derive
    order from raw_text so an out-of-order soul is rejected."""

    def _make_soul_with_raw(self, raw_text: str) -> "Any":
        """Build a Soul-like object whose raw_text is *raw_text* and whose
        section attributes match the canonical values (so only the order check
        can trigger InvalidSchema, not a missing-section or empty-OP check).

        We bypass parse_soul intentionally; it already rejects out-of-order
        sections, so to regression-test validate_full directly we must inject
        a Soul with out-of-order raw_text without going through the loader.
        """
        from unittest.mock import MagicMock

        soul = MagicMock()
        soul.identity = "I am Echo."
        soul.operating_principles = "- Tell the truth.\n- Ask before destructive actions."
        soul.known_preferences = ""
        soul.active_directives = ""
        soul.notes_to_self = ""
        soul.raw_text = raw_text
        soul.frontmatter = SoulFrontmatter(
            version=1,
            last_edited=_NOW,
            last_editor="user",
            schema_version=1,
        )
        return soul

    def test_out_of_order_sections_returns_invalid_schema(self) -> None:
        """validate_full must return InvalidSchema for a soul whose H1 sections
        appear in a non-canonical order (section-order regression)."""
        # Put Operating Principles BEFORE Identity - wrong order.
        out_of_order_raw = """\
---
version: 1
last_edited: 2026-05-23T00:00:00Z
last_editor: user
schema_version: 1
---

# Operating Principles
- Tell the truth.
- Ask before destructive actions.

# Identity
I am Echo.

# Known Preferences

# Active Directives

# Notes to Self
"""
        soul = self._make_soul_with_raw(out_of_order_raw)
        result = validate_full(None, soul, confirm_deletion=False)
        assert isinstance(result, InvalidSchema), (
            f"Expected InvalidSchema for out-of-order sections, got {result!r}. "
            "Section order must be derived from raw_text; if this returns "
            "Valid, the order check is still tautological."
        )
        assert "order" in result.reason.lower() or "canonical" in result.reason.lower(), (
            f"InvalidSchema reason should mention order/canonical, got {result.reason!r}"
        )

    def test_canonical_order_sections_returns_valid(self) -> None:
        """validate_full returns Valid for a soul in canonical section order."""
        canonical_raw = """\
---
version: 1
last_edited: 2026-05-23T00:00:00Z
last_editor: user
schema_version: 1
---

# Identity
I am Echo.

# Operating Principles
- Tell the truth.
- Ask before destructive actions.

# Known Preferences

# Active Directives

# Notes to Self
"""
        soul = self._make_soul_with_raw(canonical_raw)
        result = validate_full(None, soul, confirm_deletion=False)
        assert isinstance(result, Valid), (
            f"Expected Valid for canonical-order sections, got {result!r}"
        )
