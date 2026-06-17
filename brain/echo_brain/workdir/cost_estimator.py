"""Pre-flight USD cost estimator for workdir sync batches.

Provides:
  ``WorkdirBatchEstimate`` - dataclass with per-model token counts + USD total
  ``estimate_batch``       - pure function, no I/O beyond reading file sizes
  ``check_against_cap``    - wraps SpendTracker.should_prompt_user

Pricing constants are imported from ``llm/spend_tracker.py`` - not duplicated.

Token estimation heuristics (matching spend_tracker.pre_flight_estimate):
  - File input tokens:  ``len(content_chars) // 4 + 1``  (4 chars/token)
  - Chunks per file:    ``max(1, file_chars // 3200)``    (800 tok x 4 chars)
  - L0 output:         ~100 tokens per file
  - L1 output:         ~1500 tokens per file
  - L0+L1 input:        file_tokens (prompt is the file content) x 2 calls
  - Titan embed:        sum of chunk token counts x 1 embed call per chunk
"""
from __future__ import annotations

import logging
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from echo_brain.llm.spend_tracker import SpendTracker

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Import pricing constants (not duplicated - shared source of truth)
# ---------------------------------------------------------------------------

from echo_brain.llm.spend_tracker import (  # noqa: E402
    _HAIKU_INPUT_PER_TOKEN as _HAIKU_IN,
    _HAIKU_OUTPUT_PER_TOKEN as _HAIKU_OUT,
    _TITAN_EMBED_PER_TOKEN as _TITAN_EMBED,
)

# ---------------------------------------------------------------------------
# Estimation constants
# ---------------------------------------------------------------------------

# L0 generation: ~100 tokens output per file
_L0_OUTPUT_TOKENS = 100
# L1 generation: ~1500 tokens output per file
_L1_OUTPUT_TOKENS = 1500
# Chars per token (4-char heuristic, same as spend_tracker.pre_flight_estimate)
_CHARS_PER_TOKEN = 4
# Chars per chunk (800 tokens × 4 chars/token)
_CHARS_PER_CHUNK = 3200

# ---------------------------------------------------------------------------
# Domain errors
# ---------------------------------------------------------------------------


class CostEstimatorError(Exception):
    """Raised when cost estimation cannot proceed."""


# ---------------------------------------------------------------------------
# WorkdirBatchEstimate dataclass
# ---------------------------------------------------------------------------


@dataclass(slots=True)
class WorkdirBatchEstimate:
    """Cost estimate for a workdir sync batch.

    Attributes:
        file_count:             Number of files in the batch.
        chunk_count:            Estimated total chunk count across all files.
        haiku_input_tokens:     Total Haiku input tokens (L0 + L1 prompts × files).
        haiku_output_tokens:    Total Haiku output tokens (~100 L0 + ~1500 L1 × files).
        titan_embed_tokens:     Total Titan embed tokens (sum of chunk token counts).
        estimated_usd:          Total estimated USD cost.
        breakdown_by_filetype:  Mapping of extension -> file count (e.g. {'.md': 12}).
    """

    file_count: int
    chunk_count: int
    haiku_input_tokens: int
    haiku_output_tokens: int
    titan_embed_tokens: int
    estimated_usd: float
    breakdown_by_filetype: dict[str, int] = field(default_factory=dict)


# ---------------------------------------------------------------------------
# estimate_batch - pure function
# ---------------------------------------------------------------------------


def estimate_batch(
    paths: list[Path],
    *,
    chunk_token_estimate_fn: Callable[[Path], int] | None = None,
) -> WorkdirBatchEstimate:
    """Estimate USD cost for a sync batch.

    Pure function - performs no I/O beyond reading file sizes via
    ``Path.stat()``.  Missing or unreadable files are skipped with a warning.

    For each file:
      - Input tokens:   ``len(file_content_chars) // 4 + 1``
        (approximated from file size in bytes as a worst-case upper bound;
        UTF-8 average ~1.1 bytes/char, so byte_size // 4 is conservative)
      - Chunk count:    ``max(1, file_chars // 3200)``
      - L0 Haiku call: file_input_tokens input + ~100 output
      - L1 Haiku call: file_input_tokens input + ~1500 output
      - Titan embed:    chunk_token_count × chunk_count

    Args:
        paths:                  List of absolute file paths to estimate.
        chunk_token_estimate_fn: Optional override for chunk token count per
                                 path (used in tests; default: size-based
                                 heuristic).

    Returns:
        WorkdirBatchEstimate with all fields populated.
    """
    total_haiku_in = 0
    total_haiku_out = 0
    total_titan = 0
    total_chunks = 0
    breakdown: dict[str, int] = {}

    for path in paths:
        ext = path.suffix.lower() if path.suffix else "(no ext)"
        breakdown[ext] = breakdown.get(ext, 0) + 1

        # Estimate file size in chars (bytes ÷ 1 as conservative proxy)
        try:
            stat = path.stat()
            file_bytes = stat.st_size
        except OSError as exc:
            logger.warning("cost_estimator.stat_failed path=%s error=%s", path, exc)
            continue

        # Token estimates (4 chars/token heuristic)
        file_tokens = file_bytes // _CHARS_PER_TOKEN + 1

        if chunk_token_estimate_fn is not None:
            try:
                chunk_tokens = chunk_token_estimate_fn(path)
            except Exception as exc:  # non-fatal: fall back to heuristic
                logger.warning(
                    "cost_estimator.chunk_fn_failed path=%s error=%s (using heuristic)",
                    path, exc,
                )
                chunk_tokens = max(1, file_bytes // _CHARS_PER_CHUNK)
        else:
            chunk_tokens = max(1, file_bytes // _CHARS_PER_CHUNK)

        # Two Haiku calls per file: L0 + L1, both take the file as input
        total_haiku_in += file_tokens * 2
        total_haiku_out += _L0_OUTPUT_TOKENS + _L1_OUTPUT_TOKENS

        # Titan embed: one call per chunk, each chunk ~800 tokens
        # chunk_tokens here is chunk COUNT (number of chunks)
        chunk_count = chunk_tokens
        # Each chunk is ~800 tokens; titan billed per input token of the chunk text
        titan_tokens_per_chunk = 800  # 800 tokens per chunk (800 tok × 4 chars = 3200 chars)
        total_titan += chunk_count * titan_tokens_per_chunk
        total_chunks += chunk_count

        logger.debug(
            "cost_estimator.file path=%s file_tokens=%d chunks=%d",
            path, file_tokens, chunk_count,
        )

    # Compute USD
    haiku_cost = (
        total_haiku_in * _HAIKU_IN
        + total_haiku_out * _HAIKU_OUT
    )
    titan_cost = total_titan * _TITAN_EMBED
    total_usd = haiku_cost + titan_cost

    estimate = WorkdirBatchEstimate(
        file_count=len(paths),
        chunk_count=total_chunks,
        haiku_input_tokens=total_haiku_in,
        haiku_output_tokens=total_haiku_out,
        titan_embed_tokens=total_titan,
        estimated_usd=total_usd,
        breakdown_by_filetype=breakdown,
    )

    logger.info(
        "cost_estimator.batch_estimate files=%d chunks=%d usd=%.6f",
        len(paths), total_chunks, total_usd,
    )
    return estimate


# ---------------------------------------------------------------------------
# check_against_cap
# ---------------------------------------------------------------------------


async def check_against_cap(
    estimate: WorkdirBatchEstimate,
    spend_tracker: "SpendTracker",
) -> tuple[bool, str]:
    """Return (would_exceed_cap, reason).

    Wraps ``spend_tracker.should_prompt_user`` with the current MTD total.
    If the estimated batch cost would push month-to-date over the cap,
    returns ``(True, reason)`` so the caller can surface a budget prompt.

    Args:
        estimate:      Batch cost estimate from ``estimate_batch``.
        spend_tracker: Initialized SpendTracker instance.

    Returns:
        ``(True, reason_string)`` if cap would be exceeded;
        ``(False, "")`` if within budget.
    """
    try:
        current_total = await spend_tracker.get_current_total()
        would_exceed, reason = spend_tracker.should_prompt_user(
            estimated_cost=estimate.estimated_usd,
            current_total_usd=current_total,
        )
        if would_exceed:
            logger.info(
                "cost_estimator.cap_exceeded estimated_usd=%.6f current_total=%.6f",
                estimate.estimated_usd, current_total,
            )
        return would_exceed, reason
    except Exception as exc:  # non-fatal: cap check failure defaults to allowing the sync
        logger.warning(
            "cost_estimator.cap_check_failed (non-fatal, allowing sync): %s", exc
        )
        return False, ""
