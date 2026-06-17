"""Tests for context/embeddings.py.

Coverage:
- embed roundtrip with mocked Bedrock (cache miss path).
- Cache hit returns same vector without Bedrock call.
- Daily-cap enforcement: over cap raises EmbeddingCapExceededError.
- Warning at 75% of cap logged.
- Per-turn cap enforcement.
- embed_batch returns list of vecs.
- stats() returns expected keys.
"""
from __future__ import annotations

import struct
from pathlib import Path
from typing import Any
from unittest.mock import MagicMock, patch

import pytest

from echo_brain.context.embeddings import (
    EmbeddingCapExceededError,
    TitanEmbedder,
    _make_cache_key,
    _normalize_for_key,
    _vec_to_blob,
    _blob_to_vec,
)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

_DIM = 1536


def _fake_vec(seed: float = 0.5) -> list[float]:
    return [seed] * _DIM


def _fake_embedder(tmp_path: Path, daily_cap: int = 500) -> TitanEmbedder:
    return TitanEmbedder(
        cache_db_path=":memory:",
        model_id="amazon.titan-embed-text-v2:0",
        daily_cap=daily_cap,
    )


def _mock_invoke_titan(vec: list[float]) -> Any:
    """Return a mock that replaces _sync_invoke_titan."""
    m = MagicMock(return_value=vec)
    return m


# ---------------------------------------------------------------------------
# Normalisation / key helpers
# ---------------------------------------------------------------------------


def test_normalize_for_key_strips_and_lowercases() -> None:
    assert _normalize_for_key("  Hello WORLD  ") == "hello world"


def test_normalize_for_key_nfc() -> None:
    # Combining character should normalise to precomposed
    import unicodedata

    nfd = "é"  # e + combining acute
    nfc = unicodedata.normalize("NFC", nfd)
    assert _normalize_for_key(nfd) == nfc.lower()


def test_make_cache_key_deterministic() -> None:
    k1 = _make_cache_key("model-id", "hello")
    k2 = _make_cache_key("model-id", "hello")
    assert k1 == k2


def test_make_cache_key_case_insensitive_for_same_text() -> None:
    k1 = _make_cache_key("m", "Hello")
    k2 = _make_cache_key("m", "hello")
    assert k1 == k2


def test_make_cache_key_differs_by_model() -> None:
    k1 = _make_cache_key("model-a", "text")
    k2 = _make_cache_key("model-b", "text")
    assert k1 != k2


def test_vec_blob_roundtrip() -> None:
    v = [float(i) for i in range(_DIM)]
    assert _blob_to_vec(_vec_to_blob(v)) == pytest.approx(v, abs=1e-5)


# ---------------------------------------------------------------------------
# embed: cache miss + hit
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_embed_cache_miss_calls_bedrock() -> None:
    embedder = _fake_embedder(Path("."))
    await embedder.initialise()
    vec = _fake_vec(0.1)

    with patch.object(embedder, "_sync_invoke_titan", return_value=vec):
        result = await embedder.embed("hello", kind="foreground")

    assert result == pytest.approx(vec, abs=1e-5)
    assert embedder._session_misses == 1


@pytest.mark.asyncio
async def test_embed_cache_hit_skips_bedrock() -> None:
    embedder = _fake_embedder(Path("."))
    await embedder.initialise()
    vec = _fake_vec(0.2)

    call_count = 0

    def _fake_invoke(text: str) -> list[float]:
        nonlocal call_count
        call_count += 1
        return vec

    with patch.object(embedder, "_sync_invoke_titan", side_effect=_fake_invoke):
        # First call: cache miss
        r1 = await embedder.embed("hello", kind="foreground")
        embedder.reset_turn_caps()
        # Second call: should be in-process mem cache
        r2 = await embedder.embed("hello", kind="foreground")

    assert r1 == pytest.approx(vec, abs=1e-5)
    assert r2 == pytest.approx(vec, abs=1e-5)
    assert call_count == 1  # Bedrock called only once
    assert embedder._session_hits >= 1


# ---------------------------------------------------------------------------
# Daily cap
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_daily_cap_exceeded_raises() -> None:
    embedder = _fake_embedder(Path("."), daily_cap=3)
    await embedder.initialise()
    vec = _fake_vec(0.3)

    with patch.object(embedder, "_sync_invoke_titan", return_value=vec):
        for _ in range(3):
            embedder.reset_turn_caps()
            await embedder.embed(f"unique text {_}", kind="foreground")

        embedder.reset_turn_caps()
        with pytest.raises(EmbeddingCapExceededError, match="Daily embedding cap exceeded"):
            await embedder.embed("one more unique text", kind="foreground")


@pytest.mark.asyncio
async def test_daily_cap_warning_at_75_percent(caplog: pytest.LogCaptureFixture) -> None:
    import logging

    embedder = _fake_embedder(Path("."), daily_cap=4)
    await embedder.initialise()
    vec = _fake_vec(0.4)

    with patch.object(embedder, "_sync_invoke_titan", return_value=vec):
        import logging

        with caplog.at_level(logging.WARNING, logger="echo_brain.context.embeddings"):
            # 3rd call is at 75% of 4 → should warn
            for i in range(3):
                embedder.reset_turn_caps()
                await embedder.embed(f"text_{i}", kind="foreground")

    assert any("daily_cap_warning" in r.message for r in caplog.records)


# ---------------------------------------------------------------------------
# Per-turn cap
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_per_turn_foreground_cap() -> None:
    embedder = _fake_embedder(Path("."))
    await embedder.initialise()
    vec = _fake_vec()

    with patch.object(embedder, "_sync_invoke_titan", return_value=vec):
        await embedder.embed("first", kind="foreground")
        with pytest.raises(EmbeddingCapExceededError, match="Per-turn"):
            await embedder.embed("second", kind="foreground")


@pytest.mark.asyncio
async def test_per_turn_background_cap_is_5() -> None:
    embedder = _fake_embedder(Path("."))
    await embedder.initialise()
    vec = _fake_vec()

    with patch.object(embedder, "_sync_invoke_titan", return_value=vec):
        for i in range(5):
            await embedder.embed(f"unique_bg_{i}", kind="background")

        with pytest.raises(EmbeddingCapExceededError, match="Per-turn"):
            await embedder.embed("unique_bg_6", kind="background")


@pytest.mark.asyncio
async def test_reset_turn_caps_allows_reuse() -> None:
    embedder = _fake_embedder(Path("."))
    await embedder.initialise()
    vec = _fake_vec()

    with patch.object(embedder, "_sync_invoke_titan", return_value=vec):
        await embedder.embed("first", kind="foreground")
        embedder.reset_turn_caps()
        # After reset, another foreground call should work
        r = await embedder.embed("second_unique", kind="foreground")
    assert r == pytest.approx(vec, abs=1e-5)


# ---------------------------------------------------------------------------
# embed_batch
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_embed_batch_returns_list() -> None:
    embedder = _fake_embedder(Path("."))
    await embedder.initialise()
    vec = _fake_vec()

    with patch.object(embedder, "_sync_invoke_titan", return_value=vec):
        results = await embedder.embed_batch(["a", "b", "c"], kind="background")

    assert len(results) == 3
    for r in results:
        assert len(r) == _DIM


# ---------------------------------------------------------------------------
# stats
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_stats_returns_expected_keys() -> None:
    embedder = _fake_embedder(Path("."))
    await embedder.initialise()
    s = embedder.stats()
    assert "daily_count" in s
    assert "daily_cap" in s
    assert "session_hits" in s
    assert "session_misses" in s
    assert "session_hit_rate" in s
    assert "model_id" in s
    assert s["dim"] == 1536


# ---------------------------------------------------------------------------
# Migration pattern tests for embeddings cache
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_cache_schema_version_is_1_after_fresh_open() -> None:
    """Fresh cache DB must have schema_version == 1."""
    from echo_brain.context.embeddings import _CACHE_SCHEMA_VERSION

    embedder = _fake_embedder(Path("."))
    await embedder.initialise()

    conn = embedder._memory_conn
    assert conn is not None
    row = conn.execute("SELECT version FROM schema_version").fetchone()
    assert row is not None
    assert int(row["version"]) == _CACHE_SCHEMA_VERSION


@pytest.mark.asyncio
async def test_cache_schema_version_idempotent_on_reinit() -> None:
    """Re-calling initialise() must not raise and must keep version == 1."""
    from echo_brain.context.embeddings import _CACHE_SCHEMA_VERSION

    embedder = _fake_embedder(Path("."))
    await embedder.initialise()
    await embedder.initialise()  # second call; must be a no-op

    conn = embedder._memory_conn
    assert conn is not None
    row = conn.execute("SELECT version FROM schema_version").fetchone()
    assert row is not None
    assert int(row["version"]) == _CACHE_SCHEMA_VERSION


@pytest.mark.asyncio
async def test_cache_simulated_v2_migration_runs_once_and_bumps_version() -> None:
    """Monkeypatching _CACHE_MIGRATIONS with a no-op v2 must apply it exactly once."""
    import echo_brain.context.embeddings as emb_mod

    original = dict(emb_mod._CACHE_MIGRATIONS)
    v2_run_count = 0

    def _post_v2(conn: object) -> None:
        nonlocal v2_run_count
        v2_run_count += 1

    try:
        emb_mod._CACHE_MIGRATIONS[2] = ("-- no-op v2\n", _post_v2)
        emb_mod._CACHE_SCHEMA_VERSION = 2

        embedder = TitanEmbedder(cache_db_path=":memory:")
        await embedder.initialise()

        conn = embedder._memory_conn
        assert conn is not None
        row = conn.execute("SELECT version FROM schema_version").fetchone()
        assert row is not None
        assert int(row["version"]) == 2
        assert v2_run_count == 1, "v2 post-fn must run exactly once"

        # Re-init must NOT re-run v2
        await embedder.initialise()
        assert v2_run_count == 1, "v2 must not re-run on second initialise()"

    finally:
        emb_mod._CACHE_MIGRATIONS.clear()
        emb_mod._CACHE_MIGRATIONS.update(original)
        emb_mod._CACHE_SCHEMA_VERSION = max(original)
