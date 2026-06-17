"""soul.md loader: parse and reload.

Soul dataclass:
  Frozen. Holds frontmatter (SoulFrontmatter), five section bodies (str),
  raw_text (lossless round-trip), and _yaml (ruamel CommentedMap handle).

parse_soul(text):
  1. Split frontmatter at byte-0 "---\\n" ... closing "---\\n" fence.
  2. ruamel.yaml round-trip parse to CommentedMap to SoulFrontmatter (Pydantic).
  3. Line-based H1 heading split to partition body into 5 sections.
  4. Validate body structure via schema.py.
  5. Raise SoulParseError(ValidationResult) on any failure.

serialize(soul): lossless round-trip via raw_text + ruamel handle for
  frontmatter mutations only (used by the editor to bump version/timestamps).

ensure_default_soul(workdir):
  If workdir/soul.md is absent, copies the bundled default and returns the
  loaded Soul.

Migration seam: if schema_version < CURRENT_SCHEMA_VERSION, the loader should
  call run_migrations() here before constructing SoulFrontmatter.
  Not implemented in v1 (only one version exists); the seam is documented.
"""
from __future__ import annotations

import logging
import shutil
from dataclasses import dataclass
from io import StringIO
from pathlib import Path
from typing import Any

from ruamel.yaml import YAML

from echo_brain.soul.schema import (
    CANONICAL_SECTIONS,
    SoulFrontmatter,
    ValidationResult,
    _validate_body_structure,  # type: ignore[reportPrivateUsage]
)

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Domain error
# ---------------------------------------------------------------------------


class SoulParseError(Exception):
    """Raised by parse_soul() on any parse/schema failure.

    Carries the ValidationResult so the caller can decide on fallback.
    The brain must never run with a None/partial soul: on SoulParseError,
    keep the last-known-good in memory.
    """

    def __init__(self, result: ValidationResult, raw: str = "") -> None:
        super().__init__(str(result))
        self.result = result
        self.raw = raw


# ---------------------------------------------------------------------------
# Soul dataclass
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class Soul:
    """Parsed, validated soul.md.

    Attributes:
        frontmatter:         Parsed + validated SoulFrontmatter Pydantic model.
        identity:            Body of the '# Identity' section (raw markdown).
        operating_principles: Body of '# Operating Principles' section (raw md).
        known_preferences:   Body of '# Known Preferences' section.
        active_directives:   Body of '# Active Directives' section.
        notes_to_self:       Body of '# Notes to Self' section.
        raw_text:            Exact original bytes-as-str (lossless, for diffs,
                             backups, and round-trips).
        _yaml:               ruamel CommentedMap (opaque round-trip handle;
                             used by the editor to mutate frontmatter while
                             preserving formatting and comments).
    """

    frontmatter: SoulFrontmatter
    identity: str
    operating_principles: str
    known_preferences: str
    active_directives: str
    notes_to_self: str
    raw_text: str
    _yaml: Any  # ruamel.yaml CommentedMap; opaque to callers


# ---------------------------------------------------------------------------
# Parse pipeline
# ---------------------------------------------------------------------------

_YAML_RT: YAML = YAML(typ="rt")  # round-trip mode


def _split_frontmatter(text: str) -> tuple[str, str]:
    """Split text into (frontmatter_yaml, body_markdown).

    The file must start with '---\\n' at byte 0. The closing '---' line
    terminates the YAML block. Raises SoulParseError on format failure.
    """
    from echo_brain.soul.schema import InvalidSchema  # noqa: PLC0415

    if not text.startswith("---\n"):
        raise SoulParseError(
            InvalidSchema("missing frontmatter: file must start with '---\\n'"),
            raw=text,
        )

    # Find the closing "---" fence
    rest = text[4:]  # skip the opening "---\n"
    idx = rest.find("\n---\n")
    if idx == -1:
        # Try trailing "---" at end of file (no trailing newline after it)
        if rest.endswith("\n---"):
            idx = len(rest) - 4
            yaml_block = rest[:idx]
            body = ""
        else:
            raise SoulParseError(
                InvalidSchema("missing frontmatter closing '---' fence"),
                raw=text,
            )
    else:
        yaml_block = rest[:idx]
        body = rest[idx + 5:]  # skip "\n---\n"

    return yaml_block, body


def _parse_sections_with_mistune(body: str) -> tuple[dict[str, str], list[str]]:
    """Partition body into H1-headed sections using line-based splitting.

    Returns (sections_dict, section_order) where:
      sections_dict: {heading_text: body_text} for each H1 heading found.
      section_order: list of heading texts in document order.

    Body text is the raw markdown between consecutive H1 headings (ATX style).
    """
    # Line-based splitting (no markdown library dependency).
    sections: dict[str, str] = {}
    section_order: list[str] = []

    # Parse line by line looking for ATX H1 headings (# <text>).
    import re  # noqa: PLC0415
    _H1_RE = re.compile(r"^#\s+(.+)$")
    lines = body.split("\n")

    current_heading = None
    current_body_lines: list[str] = []

    for line in lines:
        m = _H1_RE.match(line)
        if m:
            heading_text = m.group(1).strip()
            # Save previous section
            if current_heading is not None:
                sections[current_heading] = "\n".join(current_body_lines).strip()
                section_order.append(current_heading)
            elif current_body_lines:
                # Text before first heading: ignore (frontmatter already consumed)
                pass
            current_heading = heading_text
            current_body_lines = []
        else:
            current_body_lines.append(line)

    # Save last section
    if current_heading is not None:
        sections[current_heading] = "\n".join(current_body_lines).strip()
        section_order.append(current_heading)

    return sections, section_order


def parse_soul(text: str) -> Soul:
    """Parse a soul.md text string into a validated Soul object.

    Raises:
        SoulParseError: on any parse or validation failure. The .result
            attribute contains the ValidationResult for logging/fallback.

    Never returns a partial Soul: either a fully validated Soul or raises.
    """
    from echo_brain.soul.schema import InvalidSchema  # noqa: PLC0415

    # Step 1: Split frontmatter
    try:
        yaml_block, body = _split_frontmatter(text)
    except SoulParseError:
        raise
    except Exception as exc:
        raise SoulParseError(InvalidSchema(f"frontmatter split error: {exc}"), raw=text) from exc

    # Step 2: ruamel.yaml round-trip parse
    try:
        cm = _YAML_RT.load(StringIO(yaml_block))
    except Exception as exc:
        raise SoulParseError(InvalidSchema(f"YAML parse error: {exc}"), raw=text) from exc

    if cm is None:
        raise SoulParseError(InvalidSchema("YAML block is empty"), raw=text)

    # Migration seam: if schema_version < CURRENT_SCHEMA_VERSION, run migrations.
    # In v1 no migrations exist.
    # if cm.get("schema_version", CURRENT_SCHEMA_VERSION) < CURRENT_SCHEMA_VERSION:
    #     from echo_brain.soul.schema import _SOUL_MIGRATIONS
    #     run_migrations(cm, _SOUL_MIGRATIONS)

    # Step 3: Pydantic validation of frontmatter.
    # ruamel CommentedMap acts like a dict for Pydantic model_validate.
    try:
        fm = SoulFrontmatter.model_validate(dict(cm))
    except Exception as exc:
        raise SoulParseError(
            InvalidSchema(f"frontmatter schema error: {exc}"), raw=text
        ) from exc

    # Step 4: Parse sections from body
    try:
        sections, section_order = _parse_sections_with_mistune(body)
    except Exception as exc:
        raise SoulParseError(InvalidSchema(f"body parse error: {exc}"), raw=text) from exc

    # Step 5: Validate body structure.
    struct_result = _validate_body_structure(sections, section_order)
    from echo_brain.soul.schema import Valid  # noqa: PLC0415
    if not isinstance(struct_result, Valid):
        raise SoulParseError(struct_result, raw=text)

    # Build Soul
    return Soul(
        frontmatter=fm,
        identity=sections.get("Identity", ""),
        operating_principles=sections.get("Operating Principles", ""),
        known_preferences=sections.get("Known Preferences", ""),
        active_directives=sections.get("Active Directives", ""),
        notes_to_self=sections.get("Notes to Self", ""),
        raw_text=text,
        _yaml=cm,
    )


def load_soul(path: Path) -> Soul:
    """Read soul.md from disk and parse it.

    Raises:
        SoulParseError: if the file content fails to parse/validate.
        OSError: if the file cannot be read.
    """
    text = path.read_text(encoding="utf-8")
    return parse_soul(text)


# ---------------------------------------------------------------------------
# Serializer - lossless round-trip (used by editor for frontmatter mutations)
# ---------------------------------------------------------------------------


def serialize(soul: Soul) -> str:
    """Serialize a Soul back to its soul.md text form.

    For pure reads: returns soul.raw_text unchanged.
    After the editor mutates frontmatter via the ruamel handle (_yaml),
    it calls this to render the new text.

    Body sections are taken from raw_text (everything after the first closing
    '---' fence): only the frontmatter block is re-rendered. This keeps body
    formatting byte-faithful.
    """
    # Render frontmatter via ruamel (preserves comments/ordering)
    buf = StringIO()
    _YAML_RT.dump(soul._yaml, buf)  # type: ignore[reportPrivateUsage]
    yaml_text = buf.getvalue()

    # Extract body from raw_text (after the opening "---\n" + yaml block + "\n---\n")
    try:
        _, body = _split_frontmatter(soul.raw_text)
    except SoulParseError:
        # Fallback: body is everything after the second "---"
        body = ""

    # Reconstruct in canonical order
    body_lines: list[str] = []
    for section in CANONICAL_SECTIONS:
        body_lines.append(f"# {section}")
        body_lines.append("")
        body_text = getattr(soul, _section_attr(section), "")
        if body_text:
            body_lines.append(body_text)
        body_lines.append("")

    # Use the raw body when available (preserves formatting); reconstruct only for new souls.
    if body.strip():
        reconstructed_body = body
    else:
        reconstructed_body = "\n".join(body_lines)

    return f"---\n{yaml_text}---\n\n{reconstructed_body.lstrip()}"


def _section_attr(section_name: str) -> str:
    """Map canonical section name to Soul dataclass attribute name."""
    mapping: dict[str, str] = {
        "Identity": "identity",
        "Operating Principles": "operating_principles",
        "Known Preferences": "known_preferences",
        "Active Directives": "active_directives",
        "Notes to Self": "notes_to_self",
    }
    return mapping.get(section_name, "")


# ---------------------------------------------------------------------------
# Default soul (ensure_default_soul)
# ---------------------------------------------------------------------------

_DEFAULT_SOUL_FILENAME = "default_soul.md"
_DEFAULT_SOUL_PATH = Path(__file__).parent / _DEFAULT_SOUL_FILENAME


def _find_most_recent_valid_history(history_dir: Path) -> Soul | None:
    """Scan soul.history/ for the most-recent valid soul.

    Returns the Soul from the highest-numbered valid v<N>.md, or None if
    no valid history exists. Never raises; errors are logged.
    """
    if not history_dir.exists():
        return None

    # Collect v<N>.md files, sorted by N descending (most recent first)
    candidates: list[tuple[int, Path]] = []
    for p in history_dir.iterdir():
        if p.is_file() and p.stem.startswith("v"):
            try:
                n = int(p.stem[1:])
                candidates.append((n, p))
            except ValueError:
                continue
    candidates.sort(key=lambda t: t[0], reverse=True)

    for n, path in candidates:
        try:
            soul = parse_soul(path.read_text(encoding="utf-8"))
            logger.info("soul.ensure_default: found valid history at v%d (%s)", n, path)
            return soul
        except (SoulParseError, OSError) as exc:
            logger.debug("soul.ensure_default: history v%d invalid (%s), skipping", n, exc)

    return None


def ensure_default_soul(workdir: Path) -> Soul:
    """Ensure workdir/soul.md exists; write the bundled default if absent.

    Returns the loaded Soul (either the existing one or the freshly-written
    default).

    On parse failure of an existing soul.md:
    1. Do NOT overwrite the user's (possibly recoverable) corrupt file.
    2. Prefer the most-recent valid soul.history/v<N>.md.
    3. Fall back to the bundled default only if no valid history exists.

    Args:
        workdir: The Echo workdir path (e.g. ~/Library/Application Support/Echo/workdir).

    Returns:
        A valid Soul loaded from workdir/soul.md (or history, or the bundled default).
    """
    soul_path = workdir / "soul.md"
    history_dir = workdir / "soul.history"

    if not soul_path.exists():
        logger.info("soul.ensure_default: soul.md absent; writing bundled default")
        shutil.copy(_DEFAULT_SOUL_PATH, soul_path)

    try:
        return load_soul(soul_path)
    except SoulParseError as exc:
        logger.error(
            "soul.ensure_default: failed to parse existing soul.md (%s); "
            "trying soul.history/ before falling back to bundled default "
            "(not overwriting user file)",
            exc,
        )
        # Prefer most-recent valid history over bundled default
        history_soul = _find_most_recent_valid_history(history_dir)
        if history_soul is not None:
            logger.info(
                "soul.ensure_default: using valid history soul v%d (live soul.md is corrupt)",
                history_soul.frontmatter.version,
            )
            return history_soul
        # Fall back to bundled default (no valid history)
        logger.warning(
            "soul.ensure_default: no valid history found; loading bundled default in memory"
        )
        return parse_soul(_DEFAULT_SOUL_PATH.read_text(encoding="utf-8"))
    except OSError as exc:
        logger.error(
            "soul.ensure_default: could not read soul.md (%s); "
            "loading bundled default",
            exc,
        )
        return parse_soul(_DEFAULT_SOUL_PATH.read_text(encoding="utf-8"))
