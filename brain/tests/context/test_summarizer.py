"""Tests for context/summarizer.py.

Coverage:
- should_summarize returns True for turn count > 30.
- should_summarize returns True for token count > 50 000.
- should_summarize returns True for idle gap >= 2 hours.
- should_summarize returns False when all thresholds below limit.
- maybe_summarize calls bedrock.invoke_haiku and episodic.set_summary.
- maybe_summarize is non-fatal: returns False if Haiku raises.
- Section-header validation: retry with stricter system on bad output.
- Summary trimmed to 4 000 chars if Haiku returns very long output.
- SESSION_SUMMARIZER_SYSTEM constant present and non-empty.
"""
from __future__ import annotations

import asyncio
from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from echo_brain.context.summarizer import (
    EpisodicSummarizer,
    SESSION_SUMMARIZER_SYSTEM,
    SummarizerError,
    _TURNS_THRESHOLD,
    _TOKEN_THRESHOLD,
    _IDLE_HOURS_THRESHOLD,
    _MAX_SUMMARY_CHARS,
)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _now() -> datetime:
    return datetime.now(tz=timezone.utc)


_GOOD_SUMMARY = """\
# Topics
User asked about Python async patterns.

# Decisions made
Decided to use asyncio.gather for parallel tasks.

# Action items
- [ ] Refactor retrieval pipeline.

# Open questions
None at this time.
"""

_BAD_SUMMARY = "Here is a summary without any required headers."


def _make_episodic(
    turns_count: int = 0,
    token_count: int = 0,
    last_active: datetime | None = None,
    prior_summary: str | None = None,
    turns_list: list[MagicMock] | None = None,
) -> MagicMock:
    episodic = MagicMock()
    episodic.turns_since_summary = AsyncMock(return_value=turns_count)
    episodic.unsummarized_token_count = AsyncMock(return_value=token_count)
    episodic.last_active_at = AsyncMock(return_value=last_active)
    episodic.get_summary = AsyncMock(return_value=prior_summary)
    episodic.turns_since_summary_list = AsyncMock(return_value=turns_list or [])
    episodic.set_summary = AsyncMock(return_value=None)
    return episodic


def _make_bedrock(response: str = _GOOD_SUMMARY) -> MagicMock:
    bedrock = MagicMock()
    bedrock.invoke_haiku = AsyncMock(return_value=response)
    return bedrock


# ---------------------------------------------------------------------------
# SESSION_SUMMARIZER_SYSTEM constant
# ---------------------------------------------------------------------------


def test_phase3_summarizer_system_present() -> None:
    assert SESSION_SUMMARIZER_SYSTEM
    assert len(SESSION_SUMMARIZER_SYSTEM) > 50


def test_phase3_summarizer_system_mentions_sections() -> None:
    assert "Topics" in SESSION_SUMMARIZER_SYSTEM
    assert "Decisions" in SESSION_SUMMARIZER_SYSTEM
    assert "Action items" in SESSION_SUMMARIZER_SYSTEM
    assert "Open questions" in SESSION_SUMMARIZER_SYSTEM


# ---------------------------------------------------------------------------
# should_summarize - threshold checks
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_should_summarize_turns_threshold() -> None:
    episodic = _make_episodic(turns_count=_TURNS_THRESHOLD + 1)
    s = EpisodicSummarizer()
    assert await s.should_summarize("conv-1", episodic) is True


@pytest.mark.asyncio
async def test_should_summarize_token_threshold() -> None:
    episodic = _make_episodic(
        turns_count=0,
        token_count=_TOKEN_THRESHOLD + 1,
    )
    s = EpisodicSummarizer()
    assert await s.should_summarize("conv-1", episodic) is True


@pytest.mark.asyncio
async def test_should_summarize_idle_threshold() -> None:
    stale_time = _now() - timedelta(hours=_IDLE_HOURS_THRESHOLD + 0.5)
    episodic = _make_episodic(
        turns_count=0,
        token_count=0,
        last_active=stale_time,
    )
    s = EpisodicSummarizer()
    assert await s.should_summarize("conv-1", episodic) is True


@pytest.mark.asyncio
async def test_should_summarize_below_all_thresholds_returns_false() -> None:
    recent_time = _now() - timedelta(minutes=10)
    episodic = _make_episodic(
        turns_count=5,
        token_count=1_000,
        last_active=recent_time,
    )
    s = EpisodicSummarizer()
    assert await s.should_summarize("conv-1", episodic) is False


@pytest.mark.asyncio
async def test_should_summarize_exactly_at_turns_threshold_false() -> None:
    """Threshold is strictly > (not >=)."""
    episodic = _make_episodic(turns_count=_TURNS_THRESHOLD)
    s = EpisodicSummarizer()
    # 30 turns is NOT above 30; need 31+
    assert await s.should_summarize("conv-1", episodic) is False


@pytest.mark.asyncio
async def test_should_summarize_no_last_active_skips_idle_check() -> None:
    episodic = _make_episodic(turns_count=0, token_count=0, last_active=None)
    s = EpisodicSummarizer()
    assert await s.should_summarize("conv-1", episodic) is False


# ---------------------------------------------------------------------------
# maybe_summarize - normal path
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_maybe_summarize_returns_true_and_writes_summary() -> None:
    episodic = _make_episodic(turns_count=35)
    bedrock = _make_bedrock(_GOOD_SUMMARY)
    s = EpisodicSummarizer()

    result = await s.maybe_summarize("conv-1", episodic, bedrock)
    assert result is True
    episodic.set_summary.assert_called_once()
    written = episodic.set_summary.call_args[0][1]
    assert "Topics" in written


@pytest.mark.asyncio
async def test_maybe_summarize_returns_false_when_no_trigger() -> None:
    episodic = _make_episodic(turns_count=5, token_count=100)
    bedrock = _make_bedrock()
    s = EpisodicSummarizer()

    result = await s.maybe_summarize("conv-1", episodic, bedrock)
    assert result is False
    bedrock.invoke_haiku.assert_not_called()
    episodic.set_summary.assert_not_called()


@pytest.mark.asyncio
async def test_maybe_summarize_non_fatal_on_bedrock_error() -> None:
    episodic = _make_episodic(turns_count=35)
    bedrock = MagicMock()
    bedrock.invoke_haiku = AsyncMock(side_effect=Exception("Bedrock down"))
    s = EpisodicSummarizer()

    result = await s.maybe_summarize("conv-1", episodic, bedrock)
    assert result is False  # non-fatal
    episodic.set_summary.assert_not_called()


# ---------------------------------------------------------------------------
# Section header validation + retry
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_maybe_summarize_retries_on_missing_headers() -> None:
    """First call returns bad output; second call (retry) returns good output."""
    episodic = _make_episodic(turns_count=35)

    call_count = 0

    async def _fake_invoke(**kwargs: object) -> str:
        nonlocal call_count
        call_count += 1
        if call_count == 1:
            return _BAD_SUMMARY
        return _GOOD_SUMMARY

    bedrock = MagicMock()
    bedrock.invoke_haiku = AsyncMock(side_effect=_fake_invoke)
    s = EpisodicSummarizer()

    result = await s.maybe_summarize("conv-1", episodic, bedrock)
    assert result is True
    assert call_count == 2
    # Final written summary should be the good one
    written = episodic.set_summary.call_args[0][1]
    assert "Topics" in written


@pytest.mark.asyncio
async def test_maybe_summarize_accepts_first_result_if_retry_fails() -> None:
    """If retry also raises, the first (bad) result is accepted."""
    episodic = _make_episodic(turns_count=35)

    call_count = 0

    async def _fake_invoke(**kwargs: object) -> str:
        nonlocal call_count
        call_count += 1
        if call_count == 1:
            return _BAD_SUMMARY
        raise Exception("Retry also failed")

    bedrock = MagicMock()
    bedrock.invoke_haiku = AsyncMock(side_effect=_fake_invoke)
    s = EpisodicSummarizer()

    result = await s.maybe_summarize("conv-1", episodic, bedrock)
    # First call result was accepted (non-fatal retry)
    assert result is True
    written = episodic.set_summary.call_args[0][1]
    assert "Here is a summary" in written


# ---------------------------------------------------------------------------
# Summary trimming
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_summary_trimmed_to_max_chars() -> None:
    long_summary = (
        "# Topics\nLots of text.\n\n"
        "# Decisions made\nDecisions.\n\n"
        "# Action items\nItems.\n\n"
        "# Open questions\nNone.\n\n"
        + "x" * (_MAX_SUMMARY_CHARS + 2000)
    )
    episodic = _make_episodic(turns_count=35)
    bedrock = _make_bedrock(long_summary)
    s = EpisodicSummarizer()

    await s.maybe_summarize("conv-1", episodic, bedrock)
    written = episodic.set_summary.call_args[0][1]
    assert len(written) <= _MAX_SUMMARY_CHARS


# ---------------------------------------------------------------------------
# Prior summary included in new call
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_prior_summary_included_in_haiku_call() -> None:
    episodic = _make_episodic(
        turns_count=35,
        prior_summary="Previous summary content here.",
    )
    bedrock = _make_bedrock(_GOOD_SUMMARY)
    s = EpisodicSummarizer()

    await s.maybe_summarize("conv-1", episodic, bedrock)

    # The messages sent to invoke_haiku should include the prior summary.
    # Bedrock Converse uses content as a list of content blocks; flatten the
    # text fields so this assertion is robust against the block layout.
    call_kwargs = bedrock.invoke_haiku.call_args
    messages = call_kwargs.kwargs.get("messages") or call_kwargs[1].get("messages") or call_kwargs[0][0]
    raw_content = messages[0]["content"]
    if isinstance(raw_content, list):
        user_content = "".join(
            str(block.get("text", "")) for block in raw_content if isinstance(block, dict)
        )
    else:
        user_content = str(raw_content)
    assert "Prior summary" in user_content or "previous" in user_content.lower()
