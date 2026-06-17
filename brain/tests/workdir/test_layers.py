"""Tests for workdir L0/L1 layer generators.

Covers:
  - generate_l0_abstract: happy path, binary guard, spend tracker recording
  - generate_l1_overview: happy path, binary guard, spend tracker recording
  - Truncation of oversized content
  - Haiku failure - sentinel string (never raises)
  - SpendTracker recording failure is non-fatal (does not break caller)

SpendTracker is a real instance backed by a tmp SQLite DB so we can assert
on recorded cost.
"""
from __future__ import annotations

import pathlib
import tempfile
from typing import Any
from unittest.mock import AsyncMock, MagicMock

import pytest

from echo_brain.workdir.layers import (
    generate_l0_abstract,
    generate_l1_overview,
    _MAX_INPUT_CHARS,
    _is_likely_binary,
)
from echo_brain.llm.spend_tracker import SpendTracker


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _real_tracker(cap_usd: float = 50.0) -> tuple[SpendTracker, tempfile.TemporaryDirectory]:  # type: ignore[type-arg]
    """Return a SpendTracker backed by a fresh tmp SQLite DB."""
    tmp = tempfile.TemporaryDirectory()
    db_path = pathlib.Path(tmp.name) / "spend.db"
    tracker = SpendTracker(cap_usd=cap_usd, db_path=db_path)
    return tracker, tmp


def _make_bedrock_mock(
    response_text: str = "This file defines the configuration for the project.",
    usage: dict[str, int] | None = None,
    raise_exc: Exception | None = None,
) -> MagicMock:
    """Build a BedrockClient mock whose invoke_haiku returns *response_text*.

    Sets bedrock.last_usage after each call so the spend-recording pattern
    in layers.py can snapshot it.

    Args:
        response_text: Text returned by invoke_haiku.
        usage:         Token usage dict (default: 500 in / 100 out).
        raise_exc:     If set, invoke_haiku raises this exception instead.
    """
    bedrock = MagicMock()
    bedrock.last_usage = None
    _default_usage = usage or {"inputTokens": 500, "outputTokens": 100}

    if raise_exc is not None:
        async def _raise(*args: Any, **kwargs: Any) -> str:
            raise raise_exc

        bedrock.invoke_haiku = AsyncMock(side_effect=_raise)
    else:
        async def _ok(*args: Any, **kwargs: Any) -> str:
            bedrock.last_usage = _default_usage
            return response_text

        bedrock.invoke_haiku = AsyncMock(side_effect=_ok)

    return bedrock


# ---------------------------------------------------------------------------
# generate_l0_abstract - happy path
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_l0_happy_path_returns_text() -> None:
    """generate_l0_abstract returns Haiku's response on a normal text file."""
    bedrock = _make_bedrock_mock(response_text="Defines the CLI entrypoint.")
    result = await generate_l0_abstract(
        bedrock=bedrock,
        file_path="/proj/main.py",
        file_content="def main():\n    pass\n",
    )
    assert result == "Defines the CLI entrypoint."
    bedrock.invoke_haiku.assert_awaited_once()


@pytest.mark.asyncio
async def test_l0_records_spend_on_success() -> None:
    """generate_l0_abstract records Haiku cost to SpendTracker after the call."""
    tracker, tmp = _real_tracker()
    await tracker.initialize()

    bedrock = _make_bedrock_mock(
        response_text="Abstract text.",
        usage={"inputTokens": 400, "outputTokens": 80},
    )

    await generate_l0_abstract(
        bedrock=bedrock,
        file_path="/proj/util.py",
        file_content="# utility module\n",
        spend_tracker=tracker,
    )

    # Give the fire-and-forget task time to execute
    import asyncio
    await asyncio.sleep(0)  # yield so create_task coroutine runs
    await asyncio.sleep(0)  # second yield for the async DB write

    status = await tracker.get_month_status()
    assert status["total_usd"] > 0, "SpendTracker should have recorded cost"
    tmp.cleanup()


@pytest.mark.asyncio
async def test_l0_clears_last_usage_after_call() -> None:
    """generate_l0_abstract always clears bedrock.last_usage (double-count guard)."""
    bedrock = _make_bedrock_mock(usage={"inputTokens": 100, "outputTokens": 50})
    await generate_l0_abstract(
        bedrock=bedrock,
        file_path="/f.py",
        file_content="x = 1\n",
    )
    assert bedrock.last_usage is None


# ---------------------------------------------------------------------------
# generate_l1_overview - happy path
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_l1_happy_path_returns_markdown() -> None:
    """generate_l1_overview returns Haiku's markdown response."""
    md = "## Purpose\nRuns the server.\n\n## Key sections\n- `run()`: starts loop."
    bedrock = _make_bedrock_mock(response_text=md)

    result = await generate_l1_overview(
        bedrock=bedrock,
        file_path="/proj/server.py",
        file_content="def run():\n    ...\n",
    )
    assert result == md
    bedrock.invoke_haiku.assert_awaited_once()


@pytest.mark.asyncio
async def test_l1_records_spend_on_success() -> None:
    """generate_l1_overview records Haiku cost to SpendTracker after the call."""
    tracker, tmp = _real_tracker()
    await tracker.initialize()

    bedrock = _make_bedrock_mock(
        response_text="## Overview\nA config module.",
        usage={"inputTokens": 800, "outputTokens": 1200},
    )

    await generate_l1_overview(
        bedrock=bedrock,
        file_path="/proj/config.py",
        file_content="# config\nDEBUG = False\n",
        spend_tracker=tracker,
    )

    import asyncio
    await asyncio.sleep(0)
    await asyncio.sleep(0)

    status = await tracker.get_month_status()
    assert status["total_usd"] > 0, "SpendTracker should have recorded cost"
    tmp.cleanup()


@pytest.mark.asyncio
async def test_l1_clears_last_usage_after_call() -> None:
    """generate_l1_overview always clears bedrock.last_usage."""
    bedrock = _make_bedrock_mock(usage={"inputTokens": 200, "outputTokens": 900})
    await generate_l1_overview(
        bedrock=bedrock,
        file_path="/f.py",
        file_content="y = 2\n",
    )
    assert bedrock.last_usage is None


# ---------------------------------------------------------------------------
# Binary / empty input → sentinel
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_l0_binary_content_returns_sentinel() -> None:
    """generate_l0_abstract returns sentinel for binary-looking content."""
    binary_content = "\x00\x01\x02\x03" * 200  # 800 bytes of null-heavy content
    bedrock = _make_bedrock_mock()

    result = await generate_l0_abstract(
        bedrock=bedrock,
        file_path="/proj/image.png",
        file_content=binary_content,
    )
    assert result == "[unindexable: /proj/image.png]"
    # Haiku should NOT be called for binary content
    bedrock.invoke_haiku.assert_not_awaited()


@pytest.mark.asyncio
async def test_l1_binary_content_returns_sentinel() -> None:
    """generate_l1_overview returns sentinel for binary-looking content."""
    binary_content = "\x00\x01\x02" * 300
    bedrock = _make_bedrock_mock()

    result = await generate_l1_overview(
        bedrock=bedrock,
        file_path="/bin/data.bin",
        file_content=binary_content,
    )
    assert result == "[unindexable: /bin/data.bin]"
    bedrock.invoke_haiku.assert_not_awaited()


@pytest.mark.asyncio
async def test_l0_empty_content_returns_sentinel() -> None:
    """generate_l0_abstract returns sentinel for empty / whitespace-only content."""
    bedrock = _make_bedrock_mock()

    result = await generate_l0_abstract(
        bedrock=bedrock,
        file_path="/proj/empty.py",
        file_content="   \n\t\n  ",
    )
    assert result == "[unindexable: /proj/empty.py]"
    bedrock.invoke_haiku.assert_not_awaited()


@pytest.mark.asyncio
async def test_l1_empty_content_returns_sentinel() -> None:
    """generate_l1_overview returns sentinel for empty content."""
    bedrock = _make_bedrock_mock()

    result = await generate_l1_overview(
        bedrock=bedrock,
        file_path="/proj/blank.md",
        file_content="",
    )
    assert result == "[unindexable: /proj/blank.md]"
    bedrock.invoke_haiku.assert_not_awaited()


# ---------------------------------------------------------------------------
# Haiku failure → sentinel (non-fatal)
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_l0_haiku_failure_returns_sentinel() -> None:
    """generate_l0_abstract returns sentinel when Haiku raises; does not re-raise."""
    bedrock = _make_bedrock_mock(raise_exc=RuntimeError("Bedrock down"))

    result = await generate_l0_abstract(
        bedrock=bedrock,
        file_path="/proj/broken.py",
        file_content="def foo(): pass\n",
    )
    assert result == "[unindexable: /proj/broken.py]"


@pytest.mark.asyncio
async def test_l1_haiku_failure_returns_sentinel() -> None:
    """generate_l1_overview returns sentinel when Haiku raises; does not re-raise."""
    bedrock = _make_bedrock_mock(raise_exc=ValueError("bad token"))

    result = await generate_l1_overview(
        bedrock=bedrock,
        file_path="/proj/broken.py",
        file_content="x = 42\n",
    )
    assert result == "[unindexable: /proj/broken.py]"


# ---------------------------------------------------------------------------
# SpendTracker failure is non-fatal
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_l0_spend_tracker_failure_non_fatal() -> None:
    """generate_l0_abstract returns the result even if SpendTracker.record raises."""
    bedrock = _make_bedrock_mock(response_text="An abstract.", usage={"inputTokens": 10, "outputTokens": 10})

    bad_tracker = MagicMock()
    bad_tracker.record_converse_cost = AsyncMock(side_effect=Exception("DB exploded"))

    result = await generate_l0_abstract(
        bedrock=bedrock,
        file_path="/proj/x.py",
        file_content="pass\n",
        spend_tracker=bad_tracker,
    )
    # The result must still be returned despite tracker failure
    assert result == "An abstract."


@pytest.mark.asyncio
async def test_l1_spend_tracker_failure_non_fatal() -> None:
    """generate_l1_overview returns the result even if SpendTracker.record raises."""
    bedrock = _make_bedrock_mock(response_text="## Overview", usage={"inputTokens": 10, "outputTokens": 10})

    bad_tracker = MagicMock()
    bad_tracker.record_converse_cost = AsyncMock(side_effect=RuntimeError("tracker broken"))

    result = await generate_l1_overview(
        bedrock=bedrock,
        file_path="/proj/y.py",
        file_content="y = 1\n",
        spend_tracker=bad_tracker,
    )
    assert result == "## Overview"


# ---------------------------------------------------------------------------
# Truncation
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_l0_truncates_oversized_content() -> None:
    """generate_l0_abstract truncates content exceeding _MAX_INPUT_CHARS."""
    # Content just over the limit
    big_content = "a" * (_MAX_INPUT_CHARS + 1000)
    bedrock = _make_bedrock_mock(response_text="Truncated abstract.")

    result = await generate_l0_abstract(
        bedrock=bedrock,
        file_path="/big.py",
        file_content=big_content,
    )
    assert result == "Truncated abstract."

    # Verify Haiku was called with a truncated message (not the full content)
    call_kwargs = bedrock.invoke_haiku.call_args
    assert call_kwargs is not None
    messages = call_kwargs.kwargs.get("messages") or call_kwargs.args[0] if call_kwargs.args else []
    if not messages:
        messages = call_kwargs.kwargs["messages"]
    user_text = messages[0]["content"][0]["text"]
    # The truncated marker should appear in the message
    assert "[... content truncated" in user_text or len(user_text) <= _MAX_INPUT_CHARS + 500


@pytest.mark.asyncio
async def test_l1_truncates_oversized_content() -> None:
    """generate_l1_overview truncates content exceeding _MAX_INPUT_CHARS."""
    big_content = "b" * (_MAX_INPUT_CHARS + 500)
    bedrock = _make_bedrock_mock(response_text="## Truncated overview")

    result = await generate_l1_overview(
        bedrock=bedrock,
        file_path="/huge.md",
        file_content=big_content,
    )
    assert result == "## Truncated overview"
    bedrock.invoke_haiku.assert_awaited_once()


# ---------------------------------------------------------------------------
# _is_likely_binary unit tests
# ---------------------------------------------------------------------------


def test_is_likely_binary_text_is_false() -> None:
    """Normal text is not classified as binary."""
    assert not _is_likely_binary("Hello, world!\nThis is a Python file.\n")


def test_is_likely_binary_null_heavy_is_true() -> None:
    """Content with >10% null bytes is classified as binary."""
    # 50% null bytes - clearly binary
    content = "\x00" * 100 + "a" * 100
    assert _is_likely_binary(content)


def test_is_likely_binary_empty_is_false() -> None:
    """Empty string is not binary (the caller handles empty separately)."""
    assert not _is_likely_binary("")
