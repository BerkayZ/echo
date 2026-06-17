"""L0/L1 summary generators for the workdir semantic index.

Two LLM-powered generators using ``BedrockClient.invoke_haiku``:

  ``generate_l0_abstract`` - ~100-token single-paragraph abstract
                              "what is this file for"
  ``generate_l1_overview``  - ~1500-token structured overview with purpose,
                              key sections, and important cross-references

Both follow the snapshot-and-clear cost-recording pattern from
``context/summarizer.py`` and share the same ``DEFAULT_REFLECTION_MODEL_ID``
(Haiku) constant from ``llm/bedrock.py``.

Input truncation: if ``file_content`` would push the input over ~50k tokens
(200k chars at 4 chars/token), it is truncated with a notice so Haiku never
sees a prompt that risks hitting its context window.

Robustness: if called with garbage (binary content, empty strings, etc.) the
functions return a sentinel ``[unindexable: <path>]`` string instead of crashing.
"""
from __future__ import annotations

import logging
from typing import Any, TYPE_CHECKING

if TYPE_CHECKING:
    from echo_brain.llm.bedrock import BedrockClient

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Input budget (4 chars ~= 1 token; 50k token target -> 200k chars)
# ---------------------------------------------------------------------------

_MAX_INPUT_CHARS = 200_000  # ~50k tokens
_TRUNCATION_NOTICE = "\n\n[... content truncated for context budget ...]\n"

# ---------------------------------------------------------------------------
# Shared redaction directive - injected into ALL Haiku prompts.
# Second line of defense: even if a secret-bearing file slips past the
# name-based ignore rules and the content scanner, Haiku is explicitly
# instructed to redact secrets rather than quote them.
# ---------------------------------------------------------------------------

_REDACTION_DIRECTIVE = (
    "IMPORTANT: If the file contains anything resembling a credential, API key, "
    "private key, password, secret token, or other authentication material, "
    "replace the actual value with `[REDACTED]` in your output. Never quote "
    "the raw secret value. When in doubt, redact."
)

# ---------------------------------------------------------------------------
# L0 constants
# ---------------------------------------------------------------------------

_L0_MAX_TOKENS = 150  # ~100 tokens output + headroom
_L0_SYSTEM = (
    # Redaction directive placed at the top for high salience
    _REDACTION_DIRECTIVE
    + " "
    "You are a precise technical file analyst. "
    "Given a file path and its content, write ONE concise paragraph (≤100 tokens) "
    "describing ONLY the PURPOSE and ROLE of this file - what it does, what system "
    "it belongs to, and why it exists. "
    "Do NOT restate the file's content. Do NOT use bullet points. "
    "Focus on intent and function, not implementation details."
)

# ---------------------------------------------------------------------------
# L1 constants
# ---------------------------------------------------------------------------

_L1_MAX_TOKENS = 2000  # ~1500 tokens output + headroom
_L1_SYSTEM = (
    # Redaction directive placed at the top for high salience
    _REDACTION_DIRECTIVE
    + " "
    "You are a precise technical file analyst. "
    "Given a file path and its content, write a structured Markdown overview "
    "covering: (1) **Purpose** - what this file does and why it exists, "
    "(2) **Key sections** — the most important classes, functions, or sections "
    "with one-line descriptions, "
    "(3) **Cross-references** — other files, modules, or systems this file "
    "depends on or is depended on by. "
    "Target ≤1500 tokens. Be specific and terse. Do NOT pad with filler."
)

# ---------------------------------------------------------------------------
# Domain errors
# ---------------------------------------------------------------------------


class LayerGenerationError(Exception):
    """Raised when L0/L1 generation fails unrecoverably."""


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _truncate_content(content: str) -> tuple[str, bool]:
    """Truncate *content* to _MAX_INPUT_CHARS if needed.

    Returns:
        (truncated_content, was_truncated) tuple.
    """
    if len(content) <= _MAX_INPUT_CHARS:
        return content, False
    truncated = content[:_MAX_INPUT_CHARS] + _TRUNCATION_NOTICE
    return truncated, True


def _is_likely_binary(content: str) -> bool:
    """Return True if *content* looks like binary data."""
    if not content:
        return False
    # Heuristic: if more than 10% of the first 512 chars are null bytes or
    # non-printable control chars (excluding common whitespace), treat as binary.
    sample = content[:512]
    non_printable = sum(
        1 for c in sample if ord(c) < 32 and c not in "\t\n\r"
    )
    return non_printable / max(len(sample), 1) > 0.10


def _build_user_message(file_path: str, content: str) -> str:
    """Build the user message body for L0/L1 prompts."""
    return f"File: {file_path}\n\n```\n{content}\n```"


def _record_spend(
    bedrock: "BedrockClient",
    spend_tracker: Any | None,
    caller_name: str,
) -> None:
    """Snapshot last_usage, clear it, and record to spend_tracker (non-fatal).

    Mirrors the snapshot-and-clear pattern in context/summarizer.py _summarize.
    The clear is unconditional so stale data never bleeds into subsequent calls.
    """
    usage: dict[str, Any] | None = getattr(bedrock, "last_usage", None)
    bedrock.last_usage = None  # always clear, even if spend_tracker is None
    if spend_tracker is None or usage is None:
        return
    try:
        import asyncio  # noqa: PLC0415
        from echo_brain.llm.bedrock import DEFAULT_REFLECTION_MODEL_ID as _HAIKU_ID  # noqa: PLC0415

        # Spend recording is async; schedule it as a fire-and-forget coroutine.
        # Using asyncio.ensure_future (if a loop is running) means we don't need
        # to await here and can keep this helper sync-callable from async context.
        coro = spend_tracker.record_converse_cost(
            model_id=_HAIKU_ID,
            input_tokens=int(usage.get("inputTokens", 0)),
            output_tokens=int(usage.get("outputTokens", 0)),
        )
        try:
            loop = asyncio.get_running_loop()
            loop.create_task(coro)
        except RuntimeError:
            # No running loop - best-effort fire-and-forget abandoned.
            # This should not happen in normal async call paths.
            logger.warning("%s.spend_record_no_loop (non-fatal)", caller_name)
    except Exception as exc:  # non-fatal: tracker failure must not break caller
        logger.warning("%s.spend_record_failed (non-fatal): %s", caller_name, exc)


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------


async def generate_l0_abstract(
    *,
    bedrock: "BedrockClient",
    file_path: str,
    file_content: str,
    spend_tracker: Any | None = None,
) -> str:
    """Generate a ~100-token abstract: 'what is this file for'.

    Single paragraph, ≤100 tokens output.  System prompt makes Haiku focus on
    purpose/role rather than restating content.

    If called with binary or otherwise unindexable content, returns a sentinel
    string ``[unindexable: <file_path>]`` rather than crashing.

    Args:
        bedrock:       BedrockClient instance (must have credentials set).
        file_path:     Absolute path of the file being indexed.
        file_content:  Decoded text content of the file.
        spend_tracker: Optional SpendTracker for cost recording.

    Returns:
        Plain-text abstract paragraph, or sentinel on failure.
    """
    if _is_likely_binary(file_content) or not file_content.strip():
        logger.debug("layers.l0_skip_binary path=%s", file_path)
        return f"[unindexable: {file_path}]"

    content, was_truncated = _truncate_content(file_content)
    if was_truncated:
        logger.info("layers.l0_truncated path=%s original_chars=%d", file_path, len(file_content))

    user_text = _build_user_message(file_path, content)
    messages: list[dict[str, Any]] = [
        {"role": "user", "content": [{"text": user_text}]}
    ]

    try:
        result = await bedrock.invoke_haiku(
            messages=messages,
            system=_L0_SYSTEM,
            max_tokens=_L0_MAX_TOKENS,
        )
        _record_spend(bedrock, spend_tracker, "layers.generate_l0_abstract")
        logger.info("layers.l0_generated path=%s chars=%d", file_path, len(result))
        return result
    except Exception as exc:  # broad: surface sentinel on any failure so indexer can continue
        # Non-fatal: individual file generation failure must not stop the batch.
        # Caller (indexer) should mark the file as 'failed' and continue.
        logger.warning(
            "layers.l0_failed path=%s error=%s: %s",
            file_path, type(exc).__name__, exc,
        )
        return f"[unindexable: {file_path}]"


async def generate_l1_overview(
    *,
    bedrock: "BedrockClient",
    file_path: str,
    file_content: str,
    spend_tracker: Any | None = None,
) -> str:
    """Generate a ~1500-token overview: purpose, key sections, important cross-refs.

    Markdown formatted.  Uses Haiku with maxTokens=2000 to leave headroom above
    the ~1500-token target output.

    If called with binary or otherwise unindexable content, returns a sentinel
    string ``[unindexable: <file_path>]`` rather than crashing.

    Args:
        bedrock:       BedrockClient instance (must have credentials set).
        file_path:     Absolute path of the file being indexed.
        file_content:  Decoded text content of the file.
        spend_tracker: Optional SpendTracker for cost recording.

    Returns:
        Markdown-formatted overview, or sentinel on failure.
    """
    if _is_likely_binary(file_content) or not file_content.strip():
        logger.debug("layers.l1_skip_binary path=%s", file_path)
        return f"[unindexable: {file_path}]"

    content, was_truncated = _truncate_content(file_content)
    if was_truncated:
        logger.info("layers.l1_truncated path=%s original_chars=%d", file_path, len(file_content))

    user_text = _build_user_message(file_path, content)
    messages: list[dict[str, Any]] = [
        {"role": "user", "content": [{"text": user_text}]}
    ]

    try:
        result = await bedrock.invoke_haiku(
            messages=messages,
            system=_L1_SYSTEM,
            max_tokens=_L1_MAX_TOKENS,
        )
        _record_spend(bedrock, spend_tracker, "layers.generate_l1_overview")
        logger.info("layers.l1_generated path=%s chars=%d", file_path, len(result))
        return result
    except Exception as exc:  # broad: surface sentinel on any failure so indexer can continue
        logger.warning(
            "layers.l1_failed path=%s error=%s: %s",
            file_path, type(exc).__name__, exc,
        )
        return f"[unindexable: {file_path}]"
