"""Type-aware file chunker for workdir semantic indexing.

Provides:
  ``Chunk``       - dataclass for a single text chunk
  ``chunk_file``  - type-aware splitter producing at most 800 token (~3200 char) chunks

Splitting strategy by file type:
  - 'markdown': split on H1/H2/H3 headers first; sub-split on token limit.
  - 'code':     split on top-level def/class/fn/func boundaries (regex); fall
                back to line-group splitting if no boundaries found or still too large.
  - 'text':     split on blank lines (paragraphs); sub-split on token limit.
  - default:    hard-split by token count.

Always returns >= 1 chunk (even for an empty string - one empty chunk).

Token count heuristic: ``len(text) // 4`` (same 4-chars-per-token convention
used by cost_estimator.py and spend_tracker.py).
"""
from __future__ import annotations

import logging
import re
from dataclasses import dataclass

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

_CHARS_PER_TOKEN = 4  # same heuristic as cost_estimator + spend_tracker

# Regex: top-level code boundary markers (language-agnostic patterns)
# Order matters: try longer / more specific first.
_CODE_BOUNDARY_RE = re.compile(
    r"^(?:"
    r"(?:async\s+)?def\s+"        # Python function
    r"|(?:async\s+)?class\s+"     # Python class
    r"|func\s+"                   # Swift / Go / Kotlin
    r"|fn\s+"                     # Rust
    r"|function\s+"               # JS/TS
    r"|(?:public|private|protected|static|override|internal|open|fileprivate)[\s\w]*\s+(?:func|class|struct|enum|protocol|extension|var|let|const|def|function)\s+"  # Swift/Kotlin/Java modifiers
    r"|struct\s+"                 # Rust / Go / C / Swift
    r"|enum\s+"                   # many languages
    r"|impl\s+"                   # Rust
    r"|interface\s+"              # Java / TS
    r"|extension\s+"              # Swift
    r"|protocol\s+"               # Swift
    r")",
    re.MULTILINE,
)

# Markdown header regex (H1, H2, H3)
_MD_HEADER_RE = re.compile(r"^#{1,3}\s+", re.MULTILINE)


# ---------------------------------------------------------------------------
# Domain model
# ---------------------------------------------------------------------------


@dataclass(slots=True)
class Chunk:
    """A single text chunk produced by chunk_file.

    Attributes:
        index:       Zero-based index within the file.
        text:        Chunk text content.
        token_count: Estimated token count (len(text) // 4).
    """

    index: int
    text: str
    token_count: int


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------


def chunk_file(content: str, file_type: str, *, max_tokens: int = 800) -> list[Chunk]:
    """Split *content* into chunks of at most *max_tokens* tokens.

    Args:
        content:    Full text content of the file.
        file_type:  One of 'markdown' | 'code' | 'text' | any other string.
        max_tokens: Maximum token count per chunk (default 800).

    Returns:
        List of Chunk objects (at least one, even for empty content).
    """
    max_chars = max_tokens * _CHARS_PER_TOKEN

    if file_type == "markdown":
        raw_sections = _split_markdown(content)
    elif file_type == "code":
        raw_sections = _split_code(content)
    elif file_type == "text":
        raw_sections = _split_text(content)
    else:
        # Hard-split by character count
        raw_sections = _hard_split(content, max_chars)

    # Sub-split any section still over max_chars
    final_texts: list[str] = []
    for section in raw_sections:
        if len(section) <= max_chars:
            final_texts.append(section)
        else:
            final_texts.extend(_hard_split(section, max_chars))

    # Filter out empty strings but guarantee at least one chunk
    final_texts = [t for t in final_texts if t.strip()]
    if not final_texts:
        final_texts = [content or ""]

    chunks: list[Chunk] = []
    for i, text in enumerate(final_texts):
        chunks.append(
            Chunk(
                index=i,
                text=text,
                token_count=max(1, len(text) // _CHARS_PER_TOKEN),
            )
        )

    logger.debug(
        "chunker.chunk_file file_type=%s input_chars=%d chunks=%d",
        file_type, len(content), len(chunks),
    )
    return chunks


# ---------------------------------------------------------------------------
# Splitter implementations
# ---------------------------------------------------------------------------


def _split_markdown(content: str) -> list[str]:
    """Split on H1/H2/H3 header lines.

    Each header and its following text form a section.  Text before the first
    header is a section in its own right.
    """
    matches = list(_MD_HEADER_RE.finditer(content))
    if not matches:
        return [content]

    sections: list[str] = []
    prev_end = 0

    for m in matches:
        start = m.start()
        if start > prev_end:
            before = content[prev_end:start].strip()
            if before:
                sections.append(before)
        prev_end = start

    # Remainder after the last match
    remainder = content[prev_end:].strip()
    if remainder:
        sections.append(remainder)

    return sections or [content]


def _split_code(content: str) -> list[str]:
    """Split on top-level function/class/struct/impl boundaries.

    If no boundaries are found, falls back to _split_by_line_groups.
    """
    lines = content.splitlines(keepends=True)
    if not lines:
        return [content]

    boundary_indices: list[int] = [0]
    for i, line in enumerate(lines):
        if i > 0 and _CODE_BOUNDARY_RE.match(line):
            boundary_indices.append(i)

    if len(boundary_indices) <= 1:
        # No code boundaries found - fall back to line-group splitting
        return _split_by_line_groups(lines)

    sections: list[str] = []
    for j, start_idx in enumerate(boundary_indices):
        end_idx = boundary_indices[j + 1] if j + 1 < len(boundary_indices) else len(lines)
        section = "".join(lines[start_idx:end_idx]).strip()
        if section:
            sections.append(section)

    return sections or [content]


def _split_text(content: str) -> list[str]:
    """Split on blank lines (paragraph boundaries)."""
    # A blank line is one or more lines containing only whitespace
    paragraphs = re.split(r"\n\s*\n", content)
    result = [p.strip() for p in paragraphs if p.strip()]
    return result or [content]


def _split_by_line_groups(lines: list[str], group_size: int = 50) -> list[str]:
    """Group lines into fixed-size line groups (fallback for code without boundaries)."""
    if not lines:
        return [""]
    groups: list[str] = []
    for i in range(0, len(lines), group_size):
        group = "".join(lines[i : i + group_size]).strip()
        if group:
            groups.append(group)
    return groups or ["".join(lines)]


def _hard_split(content: str, max_chars: int) -> list[str]:
    """Split *content* into chunks of at most *max_chars* characters.

    Tries to break on newline boundaries where possible to avoid splitting
    in the middle of a line.
    """
    if not content:
        return [content]

    parts: list[str] = []
    start = 0
    n = len(content)

    while start < n:
        end = start + max_chars
        if end >= n:
            parts.append(content[start:])
            break

        # Try to find the last newline within the window to avoid mid-line splits
        newline_pos = content.rfind("\n", start, end)
        if newline_pos > start:
            end = newline_pos + 1  # include the newline in the current chunk

        chunk = content[start:end]
        if chunk:
            parts.append(chunk)
        start = end

    return parts or [content]
