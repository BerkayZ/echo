"""Workdir filesystem walker with file-type detection.

Provides:
  ``WorkdirFileInfo``      - per-file metadata dataclass
  ``detect_file_type``     - extension-primary, content-sniffing fallback
  ``looks_secret_bearing`` - content-side secret pattern scanner (8 KB scan)
  ``scan_workdir``         - async recursive scan respecting IgnoreMatcher + size cap

No new dependencies: uses stdlib pathlib + re only.  Content sniffing reads first
8 KB and applies a null-byte / control-char heuristic (no libmagic).

Defense in depth: ``looks_secret_bearing`` is a second layer on top of
``_BUILTIN_DEFAULTS`` in ignore.py.  Either layer alone is sufficient; both
together ensure files that slip past name-based ignores (e.g. non-standard
dotfile naming) are still skipped.
"""
from __future__ import annotations

import asyncio
import logging
import re
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from echo_brain.workdir.ignore import IgnoreMatcher

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Extension maps
# ---------------------------------------------------------------------------

_MARKDOWN_EXTS: frozenset[str] = frozenset({
    ".md", ".markdown", ".mdx", ".mdown", ".mkd", ".rst",
})

_CODE_EXTS: frozenset[str] = frozenset({
    # Python
    ".py", ".pyx", ".pxd",
    # Swift / ObjC
    ".swift", ".m", ".mm", ".h",
    # JS / TS
    ".js", ".jsx", ".ts", ".tsx", ".mjs", ".cjs",
    # Web
    ".html", ".htm", ".css", ".scss", ".sass", ".less",
    # Shell
    ".sh", ".bash", ".zsh", ".fish",
    # Ruby / Go / Rust / C / C++
    ".rb", ".go", ".rs", ".c", ".cc", ".cpp", ".cxx", ".cs",
    # Java / Kotlin
    ".java", ".kt", ".kts",
    # Data / config code
    ".json", ".yaml", ".yml", ".toml", ".xml",
    # Other
    ".lua", ".php", ".scala", ".r", ".R",
})

_TEXT_EXTS: frozenset[str] = frozenset({
    ".txt", ".text", ".csv", ".tsv", ".log",
    ".ini", ".cfg", ".conf", ".env.example",
    ".gitignore", ".echoignore", ".dockerignore", ".editorconfig",
    ".makefile", ".mk",
    # Documentation / data
    ".tex", ".bib",
})

# Threshold for binary-sniff heuristic: fraction of non-printable bytes
_BINARY_THRESHOLD = 0.10
# Sample size for content sniffing
_SNIFF_BYTES = 8192

# ---------------------------------------------------------------------------
# Secret-pattern content scanner
# ---------------------------------------------------------------------------

# Known secret patterns. If any matches in the first _SNIFF_BYTES of a file,
# the file is skipped.  Patterns are intentionally conservative - false
# positives just skip indexing, which is the safe direction.
_SECRET_REGEXES: tuple[re.Pattern[bytes], ...] = (
    re.compile(rb"-----BEGIN ([A-Z ]+ )?PRIVATE KEY-----"),
    re.compile(rb"-----BEGIN PGP PRIVATE KEY BLOCK-----"),
    re.compile(rb"AKIA[0-9A-Z]{16}"),                         # AWS access key id
    re.compile(rb"ASIA[0-9A-Z]{16}"),                         # AWS STS temp key
    re.compile(rb"aws_secret_access_key\s*=\s*[A-Za-z0-9/+=]{40}", re.IGNORECASE),
    re.compile(rb"xox[baprs]-[A-Za-z0-9-]{10,}"),             # Slack tokens
    re.compile(rb"sk-[A-Za-z0-9]{32,}"),                      # OpenAI / Anthropic style
    re.compile(rb"ghp_[A-Za-z0-9]{20,}"),                     # GitHub PAT
    re.compile(rb"github_pat_[A-Za-z0-9_]{20,}"),
    re.compile(rb"gho_[A-Za-z0-9]{20,}"),
    re.compile(rb"glpat-[A-Za-z0-9\-_]{20,}"),                # GitLab PAT
    re.compile(rb"AIza[0-9A-Za-z\-_]{35}"),                   # Google API key
    re.compile(rb"-----BEGIN CERTIFICATE-----"),
)


def looks_secret_bearing(raw_bytes: bytes) -> bool:
    """Return True if the file content (first ~8 KB) matches a known secret pattern.

    Used as a safety net layered on top of _BUILTIN_DEFAULTS in ignore.py.
    Either layer alone is sufficient; both together provide defense in depth.
    False positives cause the file to be skipped from indexing, which is the
    safe direction.

    Args:
        raw_bytes: Raw file bytes (read first _SNIFF_BYTES at call site).

    Returns:
        True if a known secret pattern is found in the sample.
    """
    sample = raw_bytes[:_SNIFF_BYTES]
    return any(rgx.search(sample) for rgx in _SECRET_REGEXES)


# ---------------------------------------------------------------------------
# Domain model
# ---------------------------------------------------------------------------


@dataclass(slots=True)
class WorkdirFileInfo:
    """Per-file metadata returned by scan_workdir.

    Attributes:
        abs_path:   Absolute path to the file.
        rel_path:   Path relative to the workdir root (string, forward slashes).
        size_bytes: File size in bytes from stat().
        mtime:      Last-modified time as Unix float from stat().
        file_type:  One of 'markdown', 'code', 'text', 'binary', or 'unknown'.
    """

    abs_path: Path
    rel_path: str
    size_bytes: int
    mtime: float
    file_type: str


# ---------------------------------------------------------------------------
# File type detection
# ---------------------------------------------------------------------------


def detect_file_type(path: Path) -> str:
    """Return a file-type string based on extension, with content-sniff fallback.

    Priority:
      1. If extension is in a recognised set, return immediately (no I/O).
      2. Otherwise, read the first 8 KB and check for null bytes / control chars.
         If the file reads as binary, return 'binary'.
         If the file is not readable, return 'unknown'.

    Args:
        path: Absolute path to the file.

    Returns:
        One of 'markdown', 'code', 'text', 'binary', or 'unknown'.
    """
    ext = path.suffix.lower()

    if ext in _MARKDOWN_EXTS:
        return "markdown"
    if ext in _CODE_EXTS:
        return "code"
    if ext in _TEXT_EXTS:
        return "text"

    # Extension not recognised - sniff content
    return _sniff_content(path)


def _sniff_content(path: Path) -> str:
    """Read first 8 KB and apply null-byte heuristic.

    Returns 'binary' if more than 10 % of sampled bytes are control characters
    (excluding TAB, LF, CR) or if a null byte is present.  Returns 'text'
    otherwise.  Returns 'unknown' on any I/O error.
    """
    try:
        raw = path.read_bytes()[:_SNIFF_BYTES]
    except OSError as exc:
        logger.debug("walker.sniff_failed path=%s error=%s", path, exc)
        return "unknown"

    if not raw:
        return "text"  # empty file - treat as text

    # Null byte is a definitive binary indicator
    if b"\x00" in raw:
        return "binary"

    # Count non-printable control characters (excluding TAB=9, LF=10, CR=13)
    non_printable = sum(
        1 for b in raw if b < 32 and b not in (9, 10, 13)
    )
    if non_printable / len(raw) > _BINARY_THRESHOLD:
        return "binary"

    return "text"


# ---------------------------------------------------------------------------
# scan_workdir
# ---------------------------------------------------------------------------


async def scan_workdir(
    workdir: Path,
    ignore_matcher: "IgnoreMatcher",
    *,
    max_file_size_bytes: int = 1_048_576,
) -> list[WorkdirFileInfo]:
    """Recursively walk *workdir*, skipping ignored and oversized paths.

    Skips:
      - Paths that IgnoreMatcher.matches() returns True for.
      - Files whose stat().st_size > max_file_size_bytes.
      - Files whose detect_file_type() returns 'binary'.

    The walk is delegated to asyncio.to_thread to avoid blocking the event
    loop on large directories.

    Args:
        workdir:             Root directory to scan.
        ignore_matcher:      Compiled IgnoreMatcher instance.
        max_file_size_bytes: Skip files larger than this (default 1 MB).

    Returns:
        List of WorkdirFileInfo sorted by rel_path (ascending).
    """
    return await asyncio.to_thread(
        _sync_scan_workdir, workdir, ignore_matcher, max_file_size_bytes
    )


def _sync_scan_workdir(
    workdir: Path,
    ignore_matcher: "IgnoreMatcher",
    max_file_size_bytes: int,
) -> list[WorkdirFileInfo]:
    """Synchronous body of scan_workdir; runs inside asyncio.to_thread."""
    results: list[WorkdirFileInfo] = []
    skipped_ignored = 0
    skipped_size = 0
    skipped_binary = 0

    resolved_root = workdir.resolve()

    for abs_path in resolved_root.rglob("*"):
        if not abs_path.is_file():
            continue

        # Skip ignored paths early (cheap before stat)
        if ignore_matcher.matches(abs_path):
            skipped_ignored += 1
            continue

        # Stat the file
        try:
            stat = abs_path.stat()
        except OSError as exc:
            logger.warning("walker.stat_failed path=%s error=%s (skipping)", abs_path, exc)
            continue

        size_bytes = stat.st_size
        mtime = stat.st_mtime

        # Skip oversized files
        if size_bytes > max_file_size_bytes:
            logger.debug(
                "walker.skip_too_large path=%s size=%d cap=%d",
                abs_path, size_bytes, max_file_size_bytes,
            )
            skipped_size += 1
            continue

        # Detect file type (extension-primary, sniff fallback)
        file_type = detect_file_type(abs_path)

        # Skip binary files
        if file_type == "binary":
            skipped_binary += 1
            continue

        # Content-side secret scanner - defense in depth on top of ignore rules.
        # Read first _SNIFF_BYTES in binary mode and test against _SECRET_REGEXES.
        # Skip silently (INFO log) rather than crashing; false positives are safe.
        try:
            raw_sample = abs_path.read_bytes()[:_SNIFF_BYTES]
        except OSError as exc:
            logger.warning(
                "walker.secret_scan_read_failed path=%s error=%s (skipping)", abs_path, exc
            )
            skipped_binary += 1
            continue

        if looks_secret_bearing(raw_sample):
            try:
                rel_for_log = abs_path.relative_to(resolved_root)
            except ValueError:
                rel_for_log = abs_path  # type: ignore[assignment]
            logger.info(
                "walker.secret_pattern_skip path=%s (content matched a secret regex)",
                rel_for_log,
            )
            skipped_binary += 1
            continue

        # Build relative path string
        try:
            rel_path = abs_path.relative_to(resolved_root)
        except ValueError:
            logger.warning(
                "walker.rel_path_failed path=%s root=%s (skipping)", abs_path, resolved_root
            )
            continue

        results.append(
            WorkdirFileInfo(
                abs_path=abs_path,
                rel_path=str(rel_path),
                size_bytes=size_bytes,
                mtime=mtime,
                file_type=file_type,
            )
        )

    results.sort(key=lambda f: f.rel_path)

    logger.info(
        "walker.scan_done workdir=%s found=%d skipped_ignored=%d "
        "skipped_size=%d skipped_binary=%d",
        workdir, len(results), skipped_ignored, skipped_size, skipped_binary,
    )
    return results
