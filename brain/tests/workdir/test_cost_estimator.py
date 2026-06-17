"""Tests for workdir cost estimator.

Pure-function tests - no I/O beyond reading file sizes.
All assertions verify the math using the same pricing constants imported
from spend_tracker.py (no magic numbers hardcoded in this test).
"""
from __future__ import annotations

import pathlib
import tempfile
from unittest.mock import AsyncMock, MagicMock

import pytest

from echo_brain.workdir.cost_estimator import (
    WorkdirBatchEstimate,
    estimate_batch,
    check_against_cap,
    _L0_OUTPUT_TOKENS,
    _L1_OUTPUT_TOKENS,
    _CHARS_PER_TOKEN,
    _CHARS_PER_CHUNK,
)
from echo_brain.llm.spend_tracker import (
    SpendTracker,
    _HAIKU_INPUT_PER_TOKEN as _HAIKU_IN,
    _HAIKU_OUTPUT_PER_TOKEN as _HAIKU_OUT,
    _TITAN_EMBED_PER_TOKEN as _TITAN_EMBED,
)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _write_file(directory: pathlib.Path, name: str, size_bytes: int) -> pathlib.Path:
    """Create a file of exactly *size_bytes* in *directory*."""
    p = directory / name
    p.write_bytes(b"x" * size_bytes)
    return p


def _expected_cost(file_size_bytes: int) -> tuple[int, int, int, float]:
    """Return (haiku_in, haiku_out, titan_tokens, usd) for a single file."""
    file_tokens = file_size_bytes // _CHARS_PER_TOKEN + 1
    chunk_count = max(1, file_size_bytes // _CHARS_PER_CHUNK)
    # L0 + L1 both use the same input prompt (the file content)
    haiku_in = file_tokens * 2
    haiku_out = _L0_OUTPUT_TOKENS + _L1_OUTPUT_TOKENS
    titan_tokens = chunk_count * 800  # 800 tokens per chunk
    usd = (haiku_in * _HAIKU_IN + haiku_out * _HAIKU_OUT) + titan_tokens * _TITAN_EMBED
    return haiku_in, haiku_out, titan_tokens, usd


# ---------------------------------------------------------------------------
# Basic structure
# ---------------------------------------------------------------------------


def test_estimate_batch_returns_dataclass(tmp_path: pathlib.Path) -> None:
    """estimate_batch returns a WorkdirBatchEstimate instance."""
    p = _write_file(tmp_path, "file.py", 1000)
    result = estimate_batch([p])
    assert isinstance(result, WorkdirBatchEstimate)


def test_estimate_batch_empty_list() -> None:
    """estimate_batch with no paths returns zero-cost estimate."""
    result = estimate_batch([])
    assert result.file_count == 0
    assert result.chunk_count == 0
    assert result.haiku_input_tokens == 0
    assert result.haiku_output_tokens == 0
    assert result.titan_embed_tokens == 0
    assert result.estimated_usd == pytest.approx(0.0)


def test_estimate_batch_file_count_matches(tmp_path: pathlib.Path) -> None:
    """estimate_batch.file_count equals len(paths)."""
    paths = [_write_file(tmp_path, f"f{i}.py", 100 * (i + 1)) for i in range(5)]
    result = estimate_batch(paths)
    assert result.file_count == 5


# ---------------------------------------------------------------------------
# Math verification - single file
# ---------------------------------------------------------------------------


def test_estimate_batch_single_file_math(tmp_path: pathlib.Path) -> None:
    """Verify haiku_input_tokens, haiku_output_tokens, titan_embed_tokens, usd
    for a single 4000-byte file (predictable math)."""
    size = 4000  # 4000 bytes → 1001 file_tokens, 1 chunk
    p = _write_file(tmp_path, "single.py", size)
    result = estimate_batch([p])

    exp_haiku_in, exp_haiku_out, exp_titan, exp_usd = _expected_cost(size)

    assert result.haiku_input_tokens == exp_haiku_in
    assert result.haiku_output_tokens == exp_haiku_out
    assert result.titan_embed_tokens == exp_titan
    assert result.estimated_usd == pytest.approx(exp_usd, rel=1e-9)


def test_estimate_batch_large_file_multiple_chunks(tmp_path: pathlib.Path) -> None:
    """A 32000-byte file should produce 10 chunks (32000 // 3200 = 10)."""
    size = 32000
    p = _write_file(tmp_path, "large.py", size)
    result = estimate_batch([p])

    expected_chunks = max(1, size // _CHARS_PER_CHUNK)  # 10
    assert result.chunk_count == expected_chunks
    assert result.titan_embed_tokens == expected_chunks * 800


def test_estimate_batch_tiny_file_at_least_one_chunk(tmp_path: pathlib.Path) -> None:
    """A 1-byte file still gets chunk_count >= 1 (max(1, ...) guard)."""
    p = _write_file(tmp_path, "tiny.txt", 1)
    result = estimate_batch([p])
    assert result.chunk_count >= 1
    assert result.titan_embed_tokens >= 800


# ---------------------------------------------------------------------------
# Additive math - multi-file
# ---------------------------------------------------------------------------


def test_estimate_batch_multi_file_totals(tmp_path: pathlib.Path) -> None:
    """Totals for N files = sum of individual estimates."""
    sizes = [1000, 5000, 10000]
    paths = [_write_file(tmp_path, f"f{i}.py", s) for i, s in enumerate(sizes)]
    result = estimate_batch(paths)

    total_haiku_in = sum(_expected_cost(s)[0] for s in sizes)
    total_haiku_out = sum(_expected_cost(s)[1] for s in sizes)
    total_titan = sum(_expected_cost(s)[2] for s in sizes)
    total_usd = sum(_expected_cost(s)[3] for s in sizes)

    assert result.haiku_input_tokens == total_haiku_in
    assert result.haiku_output_tokens == total_haiku_out
    assert result.titan_embed_tokens == total_titan
    assert result.estimated_usd == pytest.approx(total_usd, rel=1e-9)


# ---------------------------------------------------------------------------
# breakdown_by_filetype
# ---------------------------------------------------------------------------


def test_estimate_batch_breakdown_by_filetype(tmp_path: pathlib.Path) -> None:
    """breakdown_by_filetype counts files per extension."""
    _write_file(tmp_path, "a.md", 100)
    _write_file(tmp_path, "b.md", 200)
    _write_file(tmp_path, "c.py", 300)
    paths = [tmp_path / "a.md", tmp_path / "b.md", tmp_path / "c.py"]

    result = estimate_batch(paths)
    assert result.breakdown_by_filetype[".md"] == 2
    assert result.breakdown_by_filetype[".py"] == 1


def test_estimate_batch_no_extension_key(tmp_path: pathlib.Path) -> None:
    """Files without extensions are grouped under '(no ext)'."""
    p = tmp_path / "Makefile"
    p.write_bytes(b"all:\n\techo ok\n")
    result = estimate_batch([p])
    assert result.breakdown_by_filetype.get("(no ext)", 0) == 1


# ---------------------------------------------------------------------------
# Missing files are skipped gracefully
# ---------------------------------------------------------------------------


def test_estimate_batch_missing_file_skipped(tmp_path: pathlib.Path) -> None:
    """estimate_batch skips files that cannot be stat'd (no crash)."""
    missing = tmp_path / "does_not_exist.py"
    existing = _write_file(tmp_path, "real.py", 1000)

    # Should not raise; missing file is logged and skipped
    result = estimate_batch([missing, existing])
    # file_count counts paths given, not paths stat'd successfully
    assert result.file_count == 2
    # But the missing file contributes 0 to costs
    exp_haiku_in, _, _, _ = _expected_cost(1000)
    assert result.haiku_input_tokens == exp_haiku_in


# ---------------------------------------------------------------------------
# USD is non-negative
# ---------------------------------------------------------------------------


def test_estimate_batch_usd_non_negative(tmp_path: pathlib.Path) -> None:
    """Estimated USD must always be >= 0."""
    paths = [_write_file(tmp_path, f"f{i}.py", i * 100 + 1) for i in range(10)]
    result = estimate_batch(paths)
    assert result.estimated_usd >= 0.0


# ---------------------------------------------------------------------------
# check_against_cap
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_check_against_cap_within_budget() -> None:
    """check_against_cap returns (False, '') when estimate is within cap."""
    tracker = MagicMock(spec=SpendTracker)
    tracker.get_current_total = AsyncMock(return_value=0.0)
    tracker.should_prompt_user = MagicMock(return_value=(False, ""))

    estimate = WorkdirBatchEstimate(
        file_count=1,
        chunk_count=1,
        haiku_input_tokens=100,
        haiku_output_tokens=50,
        titan_embed_tokens=100,
        estimated_usd=0.001,
        breakdown_by_filetype={},
    )

    would_exceed, reason = await check_against_cap(estimate, tracker)
    assert not would_exceed
    assert reason == ""


@pytest.mark.asyncio
async def test_check_against_cap_exceeds_budget() -> None:
    """check_against_cap returns (True, reason) when estimate would exceed cap."""
    tracker = MagicMock(spec=SpendTracker)
    tracker.get_current_total = AsyncMock(return_value=49.99)
    tracker.should_prompt_user = MagicMock(
        return_value=(True, "This turn may push over the $50.00 cap")
    )

    estimate = WorkdirBatchEstimate(
        file_count=100,
        chunk_count=500,
        haiku_input_tokens=50_000,
        haiku_output_tokens=10_000,
        titan_embed_tokens=200_000,
        estimated_usd=5.0,
        breakdown_by_filetype={},
    )

    would_exceed, reason = await check_against_cap(estimate, tracker)
    assert would_exceed
    assert "cap" in reason.lower()


@pytest.mark.asyncio
async def test_check_against_cap_tracker_failure_allows_sync() -> None:
    """If SpendTracker raises, check_against_cap defaults to (False, '') - sync allowed."""
    tracker = MagicMock(spec=SpendTracker)
    tracker.get_current_total = AsyncMock(side_effect=RuntimeError("DB locked"))

    estimate = WorkdirBatchEstimate(
        file_count=1,
        chunk_count=1,
        haiku_input_tokens=100,
        haiku_output_tokens=50,
        titan_embed_tokens=100,
        estimated_usd=0.001,
        breakdown_by_filetype={},
    )

    # Must not raise; defaults to allowing the sync
    would_exceed, reason = await check_against_cap(estimate, tracker)
    assert not would_exceed
    assert reason == ""
