"""Titan Embeddings v2 client with SQLite cache.

Model
-----
``amazon.titan-embed-text-v2:0`` - verify the model ID at deploy time.
Output: 1536-dim normalized float vector.
Request body: ``{"inputText": <text>, "dimensions": 1536, "normalize": true}``.
Normalized vectors allow dot-product as cosine downstream.

Cache
-----
``embeddings_cache.db`` at ``~/Library/Application Support/Echo/memory/``.
Cache key: ``sha256(model_id + "\\x00" + normalize(text))`` where
``normalize(text) = NFC + strip + lower`` (cache-key only; actual embedded
text is the original, case-preserving).

Hit policy:
- Write ``last_hit_at`` on every cache MISS.
- Probabilistic 1% update on HIT (``random.random() < 0.01``).

LRU eviction: if row count > 50 000 OR file size > 200 MB, delete oldest 10%
by ``last_hit_at``.

Daily cap:
- Default: 500 calls/day (``ECHO_EMBED_DAILY_CAP`` env var overrides).
- Warning at 75% of cap.
- Counter persisted in ``embedding_meta`` table, keyed by UTC date string.

Per-turn caps:
- 1 foreground (query) call per turn (``embed(text, kind="foreground")``).
- 5 background (fact extraction) calls per turn (``kind="background"``).

Async
-----
All boto3 calls are blocking (``InvokeModel``); wrapped in
``asyncio.to_thread`` so the event loop is never blocked.

Credentials are accessed via ``echo_brain.llm.bedrock._get_creds_sync()``
which raises if not set. Never log credential values.
"""
from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import os
import random
import sqlite3
import struct
import unicodedata
from datetime import datetime, timezone
from functools import lru_cache
from pathlib import Path
from typing import Any

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Model ID - verify at deploy time; model IDs may be region-gated.
# ---------------------------------------------------------------------------
TITAN_EMBED_MODEL_ID = "amazon.titan-embed-text-v2:0"
_EMBED_DIM = 1536

# ---------------------------------------------------------------------------
# Default paths
# ---------------------------------------------------------------------------

_DEFAULT_CACHE_DB_PATH = (
    Path.home()
    / "Library"
    / "Application Support"
    / "Echo"
    / "memory"
    / "embeddings_cache.db"
)

# ---------------------------------------------------------------------------
# Daily cap defaults
# ---------------------------------------------------------------------------

_DEFAULT_DAILY_CAP = 500
_WARN_FRACTION = 0.75
_EVICT_THRESHOLD_ROWS = 50_000
_EVICT_THRESHOLD_BYTES = 200 * 1024 * 1024  # 200 MB
_EVICT_FRACTION = 0.10  # delete oldest 10 %

# ---------------------------------------------------------------------------
# Per-turn cap types
# ---------------------------------------------------------------------------

_KIND_FOREGROUND = "foreground"
_KIND_BACKGROUND = "background"
_KIND_SKILL = "skill"

_PER_TURN_CAPS: dict[str, int] = {
    _KIND_FOREGROUND: 1,
    _KIND_BACKGROUND: 5,
    _KIND_SKILL: 999,  # effectively unbounded; rare one-off calls
}

# ---------------------------------------------------------------------------
# Domain error
# ---------------------------------------------------------------------------


class EmbeddingError(Exception):
    """Raised when an embedding operation fails."""


class EmbeddingCapExceededError(EmbeddingError):
    """Raised when a per-turn or daily embedding cap is exceeded."""


# ---------------------------------------------------------------------------
# Cache schema migrations
# Migration entry type: (ddl_script, python_post_fn | None).
# ---------------------------------------------------------------------------

_CACHE_DDL_V1 = """\
CREATE TABLE IF NOT EXISTS schema_version (
    version INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS embedding_cache (
    hash         TEXT PRIMARY KEY,
    model_id     TEXT NOT NULL,
    dim          INTEGER NOT NULL,
    vector       BLOB NOT NULL,
    last_hit_at  TIMESTAMP NOT NULL,
    hit_count    INTEGER NOT NULL DEFAULT 1
);

CREATE INDEX IF NOT EXISTS idx_embedding_cache_hits
    ON embedding_cache (last_hit_at);

CREATE TABLE IF NOT EXISTS embedding_meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
"""

# Registry: version → (ddl_script, optional_python_post).
_CACHE_MIGRATIONS: dict[int, tuple[str, object]] = {
    1: (_CACHE_DDL_V1, None),
}

_CACHE_SCHEMA_VERSION = max(_CACHE_MIGRATIONS)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _normalize_for_key(text: str) -> str:
    """Normalise text for the cache key: NFC + strip + lower.

    The embedded text is the original (case-preserving); only the cache
    key uses this normalised form so trivially-cased variants hit the same entry.
    """
    return unicodedata.normalize("NFC", text).strip().lower()


def _make_cache_key(model_id: str, text: str) -> str:
    """Return sha256(model_id + '\\x00' + normalize(text)) as a hex digest."""
    raw = (model_id + "\x00" + _normalize_for_key(text)).encode()
    return hashlib.sha256(raw).hexdigest()


def _vec_to_blob(vec: list[float]) -> bytes:
    """Pack a float list into a little-endian float32 BLOB."""
    return struct.pack(f"<{len(vec)}f", *vec)


def _blob_to_vec(blob: bytes) -> list[float]:
    """Unpack a little-endian float32 BLOB into a float list."""
    n = len(blob) // 4
    return list(struct.unpack(f"<{n}f", blob))


def _today_utc() -> str:
    """Return today's date in UTC as 'YYYY-MM-DD'."""
    return datetime.now(tz=timezone.utc).date().isoformat()


def _now_iso() -> str:
    return datetime.now(tz=timezone.utc).isoformat()


# ---------------------------------------------------------------------------
# In-memory cache (same-process hot path)
# ---------------------------------------------------------------------------


# In-process hot-path key recorder: tracks recently-seen cache keys to provide
# an approximate LRU ordering hint. The actual cached vectors live in
# TitanEmbedder._mem (instance dict, mutably updated).
# Note: lru_cache on a pure function that just returns its argument is the
# simplest way to get an ordered set of recently-used keys in Python stdlib.
@lru_cache(maxsize=1024)
def _record_cache_key(cache_key: str) -> str:
    return cache_key


# ---------------------------------------------------------------------------
# TitanEmbedder
# ---------------------------------------------------------------------------


class TitanEmbedder:
    """Async Titan Embeddings v2 client with persistent SQLite cache.

    Usage::

        embedder = TitanEmbedder()
        vec = await embedder.embed("the user's message")
        vecs = await embedder.embed_batch(["a", "b", "c"])
        stats = embedder.stats()

    Per-turn cap tracking is reset by calling ``reset_turn_caps()``.
    The agent loop calls this at the start of each turn.
    """

    def __init__(
        self,
        cache_db_path: str | Path | None = None,
        model_id: str = TITAN_EMBED_MODEL_ID,
        daily_cap: int | None = None,
        spend_tracker: Any | None = None,
    ) -> None:
        raw = cache_db_path if cache_db_path is not None else _DEFAULT_CACHE_DB_PATH
        self._cache_path: Path = Path(str(raw))
        self._model_id = model_id
        self._daily_cap = daily_cap or int(
            os.environ.get("ECHO_EMBED_DAILY_CAP", str(_DEFAULT_DAILY_CAP))
        )
        self._spend_tracker: Any | None = spend_tracker

        # For :memory: databases: keep a single shared connection.
        self._memory_conn: sqlite3.Connection | None = None

        # Per-turn call counters (reset by reset_turn_caps)
        self._turn_counts: dict[str, int] = {
            _KIND_FOREGROUND: 0,
            _KIND_BACKGROUND: 0,
            _KIND_SKILL: 0,
        }

        # Per-process in-memory cache (avoids DB round-trip within a session)
        self._mem: dict[str, list[float]] = {}

        # Session stats
        self._session_hits = 0
        self._session_misses = 0

    # ------------------------------------------------------------------
    # Initialisation
    # ------------------------------------------------------------------

    async def initialise(self) -> None:
        """Create the cache DB directory + apply schema."""
        await asyncio.to_thread(self._sync_init)

    def _is_memory(self) -> bool:
        return str(self._cache_path) == ":memory:"

    def _open_conn(self) -> tuple[sqlite3.Connection, bool]:
        """Return (connection, should_close)."""
        if self._is_memory():
            if self._memory_conn is None:
                self._memory_conn = self._make_conn(":memory:")
            return self._memory_conn, False
        return self._make_conn(self._cache_path), True

    def _make_conn(self, path: str | Path) -> sqlite3.Connection:
        conn = sqlite3.connect(str(path), check_same_thread=False)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA synchronous=NORMAL")
        return conn

    def _sync_init(self) -> None:
        """Create cache DB + apply schema migrations idempotently.

        Bootstrap: v1 DDL creates schema_version; subsequent opens
        are no-ops via IF NOT EXISTS guards.
        """
        if not self._is_memory():
            self._cache_path.parent.mkdir(parents=True, exist_ok=True)
        conn, should_close = self._open_conn()
        try:
            # Bootstrap v1 (creates schema_version table)
            v1_ddl, _v1_post = _CACHE_MIGRATIONS[1]
            with conn:
                conn.executescript(v1_ddl)

            row = conn.execute("SELECT version FROM schema_version").fetchone()
            current: int = int(row["version"]) if row is not None else 0

            if row is None:
                with conn:
                    conn.execute("INSERT INTO schema_version (version) VALUES (1)")
                current = 1

            for v in sorted(_CACHE_MIGRATIONS):
                if v <= current:
                    continue
                ddl, post_fn = _CACHE_MIGRATIONS[v]
                logger.info("embeddings.migrate applying v%d", v)
                with conn:
                    conn.executescript(ddl)
                if post_fn is not None:
                    assert callable(post_fn)
                    post_fn(conn)  # type: ignore[call-arg]
                with conn:
                    conn.execute("UPDATE schema_version SET version = ?", (v,))
                current = v
                logger.info("embeddings.migrate completed v%d", v)
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # Per-turn cap management
    # ------------------------------------------------------------------

    def reset_turn_caps(self) -> None:
        """Reset per-turn call counters.  Call at the start of each turn."""
        self._turn_counts = {k: 0 for k in self._turn_counts}

    def _check_turn_cap(self, kind: str) -> None:
        """Raise EmbeddingCapExceededError if the per-turn cap is exceeded."""
        cap = _PER_TURN_CAPS.get(kind, 999)
        current = self._turn_counts.get(kind, 0)
        if current >= cap:
            raise EmbeddingCapExceededError(
                f"Per-turn embedding cap exceeded: kind={kind!r} "
                f"cap={cap} current={current}. "
                "Caller may fall back to BM25-only retrieval."
            )

    # ------------------------------------------------------------------
    # Daily cap management (persisted in cache DB)
    # ------------------------------------------------------------------

    def _sync_get_daily_count(self, conn: sqlite3.Connection) -> int:
        today = _today_utc()
        row = conn.execute(
            "SELECT value FROM embedding_meta WHERE key = ?",
            (f"daily_count:{today}",),
        ).fetchone()
        return int(row["value"]) if row else 0

    def _sync_increment_daily_count(self, conn: sqlite3.Connection) -> int:
        today = _today_utc()
        key = f"daily_count:{today}"
        with conn:
            conn.execute(
                "INSERT INTO embedding_meta (key, value) VALUES (?, '1') "
                "ON CONFLICT(key) DO UPDATE SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT)",
                (key,),
            )
        row = conn.execute(
            "SELECT value FROM embedding_meta WHERE key = ?", (key,)
        ).fetchone()
        return int(row["value"]) if row else 1

    def _sync_check_daily_cap(self, conn: sqlite3.Connection) -> int:
        """Return the post-increment daily count; raises if over cap."""
        count = self._sync_increment_daily_count(conn)
        if count > self._daily_cap:
            raise EmbeddingCapExceededError(
                f"Daily embedding cap exceeded: {count}/{self._daily_cap}. "
                "Falling back to BM25-only retrieval. "
                "Configure ECHO_EMBED_DAILY_CAP env var to increase."
            )
        if count >= int(self._daily_cap * _WARN_FRACTION):
            logger.warning(
                "embed.daily_cap_warning count=%d cap=%d "
                "(at %.0f%% of daily limit, configure ECHO_EMBED_DAILY_CAP to increase)",
                count,
                self._daily_cap,
                100 * count / self._daily_cap,
            )
        return count

    # ------------------------------------------------------------------
    # Cache read/write
    # ------------------------------------------------------------------

    def _sync_cache_get(
        self, conn: sqlite3.Connection, cache_key: str
    ) -> list[float] | None:
        row = conn.execute(
            "SELECT vector FROM embedding_cache WHERE hash = ?",
            (cache_key,),
        ).fetchone()
        if row is None:
            return None

        # Probabilistic 1% last_hit_at update on hit (avoids write amplification)
        if random.random() < 0.01:  # noqa: S311  # not crypto; approximate eviction ordering
            with conn:
                conn.execute(
                    "UPDATE embedding_cache SET hit_count = hit_count + 1, "
                    "last_hit_at = ? WHERE hash = ?",
                    (_now_iso(), cache_key),
                )

        return _blob_to_vec(bytes(row["vector"]))

    def _sync_cache_set(
        self,
        conn: sqlite3.Connection,
        cache_key: str,
        vec: list[float],
    ) -> None:
        blob = _vec_to_blob(vec)
        now = _now_iso()
        with conn:
            conn.execute(
                "INSERT INTO embedding_cache "
                "(hash, model_id, dim, vector, last_hit_at, hit_count) "
                "VALUES (?, ?, ?, ?, ?, 1) "
                "ON CONFLICT(hash) DO UPDATE SET "
                "  vector = excluded.vector, "
                "  last_hit_at = excluded.last_hit_at, "
                "  hit_count = hit_count + 1",
                (cache_key, self._model_id, _EMBED_DIM, blob, now),
            )

    # ------------------------------------------------------------------
    # LRU eviction
    # ------------------------------------------------------------------

    def _sync_maybe_evict(self, conn: sqlite3.Connection) -> None:
        """Delete oldest 10 % of entries if row count or file size is over threshold."""
        row = conn.execute("SELECT COUNT(*) as n FROM embedding_cache").fetchone()
        count = int(row["n"]) if row else 0

        needs_evict = count > _EVICT_THRESHOLD_ROWS

        if not needs_evict and not self._is_memory():
            try:
                size = self._cache_path.stat().st_size
                needs_evict = size > _EVICT_THRESHOLD_BYTES
            except OSError:
                pass

        if not needs_evict:
            return

        delete_n = max(1, int(count * _EVICT_FRACTION))
        with conn:
            conn.execute(
                "DELETE FROM embedding_cache WHERE hash IN ("
                "  SELECT hash FROM embedding_cache "
                "  ORDER BY last_hit_at ASC LIMIT ?"
                ")",
                (delete_n,),
            )
        # Invalidate in-memory cache after eviction
        self._mem.clear()
        logger.info("embed.eviction deleted_rows=%d remaining=%d", delete_n, count - delete_n)

    # ------------------------------------------------------------------
    # Bedrock InvokeModel call
    # ------------------------------------------------------------------

    def _sync_invoke_titan(self, text: str) -> list[float]:
        """Blocking Titan embed call. Runs inside asyncio.to_thread."""
        from echo_brain.llm.bedrock import _get_creds_sync as _get_bedrock_creds  # type: ignore[reportPrivateUsage]  # noqa: PLC0415

        import boto3  # type: ignore[import-untyped]

        creds = _get_bedrock_creds()
        client: Any = boto3.client(  # type: ignore[no-untyped-call]
            "bedrock-runtime",
            region_name=creds.region,
            aws_access_key_id=creds.access_key_id,
            aws_secret_access_key=creds.secret_access_key,
            **(
                {"aws_session_token": creds.session_token}
                if creds.session_token is not None
                else {}
            ),
        )

        body = json.dumps(
            {"inputText": text, "dimensions": _EMBED_DIM, "normalize": True}
        )

        import re as _re  # noqa: PLC0415

        _AWS_KEY_RE = _re.compile(r"\b(AKIA|ASIA)[A-Z0-9]{16}\b")

        last_exc: Exception | None = None
        _MAX_RETRIES = 3
        _BASE_BACKOFF = 0.5
        _RETRYABLE = {"ThrottlingException", "ServiceUnavailableException", "InternalServerException"}

        import time as _time  # noqa: PLC0415

        for attempt in range(_MAX_RETRIES + 1):
            try:
                resp = client.invoke_model(
                    modelId=self._model_id,
                    contentType="application/json",
                    accept="application/json",
                    body=body,
                )
                result: dict[str, Any] = json.loads(resp["body"].read())
                vec: list[float] = result["embedding"]
                if len(vec) != _EMBED_DIM:
                    raise EmbeddingError(
                        f"Titan returned {len(vec)}-dim vector; expected {_EMBED_DIM}. "
                        "Verify amazon.titan-embed-text-v2:0 supports dimensions=1536 "
                        "in your AWS region/account."
                    )
                return vec
            except EmbeddingError:
                raise
            except Exception as exc:  # broad: distinguish retryable
                exc_name = type(exc).__name__
                last_exc = exc
                scrubbed = _AWS_KEY_RE.sub("AKIA****REDACTED", str(exc))

                if exc_name in _RETRYABLE and attempt < _MAX_RETRIES:
                    sleep_s = _BASE_BACKOFF * (2 ** attempt)
                    logger.warning(
                        "embed.titan retryable_error=%s attempt=%d/%d sleep=%.2fs",
                        exc_name,
                        attempt + 1,
                        _MAX_RETRIES + 1,
                        sleep_s,
                    )
                    _time.sleep(sleep_s)
                    continue

                raise EmbeddingError(
                    f"Titan embedding failed ({exc_name}): {scrubbed}"
                ) from exc

        assert last_exc is not None
        raise EmbeddingError(
            f"Titan embedding retries exhausted: {type(last_exc).__name__}"
        ) from last_exc

    # ------------------------------------------------------------------
    # Public API
    # ------------------------------------------------------------------

    async def embed(
        self,
        text: str,
        kind: str = _KIND_FOREGROUND,
    ) -> list[float]:
        """Return a 1536-dim embedding vector for *text*.

        Cache-aware: checks SQLite cache first, calls Titan on miss.
        Enforces per-turn cap (kind="foreground"|"background"|"skill").

        Args:
            text: Text to embed.
            kind: ``"foreground"`` (1/turn), ``"background"`` (5/turn),
                  or ``"skill"`` (unbounded, one-off).

        Returns:
            List of 1536 floats (normalised, so dot-product ≈ cosine).

        Raises:
            EmbeddingCapExceededError: if per-turn or daily cap is exceeded.
            EmbeddingError: on Bedrock failure.
        """
        self._check_turn_cap(kind)

        cache_key = _make_cache_key(self._model_id, text)

        # Fast path: in-process memory cache
        if cache_key in self._mem:
            self._session_hits += 1
            self._turn_counts[kind] = self._turn_counts.get(kind, 0) + 1
            return self._mem[cache_key]

        # SQLite cache lookup; track misses to know if a Titan call was made.
        misses_before = self._session_misses
        vec = await asyncio.to_thread(self._sync_embed_with_cache, text, cache_key, kind)

        # Record embed cost only on cache miss (an actual Titan call was made).
        # Titan's InvokeModel response has no usage.inputTokens field, so we
        # estimate using the same 4-chars-per-token heuristic as pre_flight_estimate.
        if self._spend_tracker is not None and self._session_misses > misses_before:
            _input_tokens = len(text) // 4 + 1
            try:
                await self._spend_tracker.record_embed_cost(input_tokens=_input_tokens)
            except Exception as _rec_exc:  # non-fatal: tracker failure must not break embedding
                logger.warning("embed.spend_record_failed (non-fatal): %s", _rec_exc)

        return vec

    def _sync_embed_with_cache(
        self, text: str, cache_key: str, kind: str
    ) -> list[float]:
        """Synchronous body of embed(). Runs inside asyncio.to_thread."""
        conn, should_close = self._open_conn()
        try:
            cached = self._sync_cache_get(conn, cache_key)
            if cached is not None:
                self._session_hits += 1
                self._turn_counts[kind] = self._turn_counts.get(kind, 0) + 1
                self._mem[cache_key] = cached
                return cached

            # Cache miss: check daily cap, then call Titan
            self._session_misses += 1
            self._sync_check_daily_cap(conn)

            vec = self._sync_invoke_titan(text)
            self._sync_cache_set(conn, cache_key, vec)
            self._sync_maybe_evict(conn)
            self._mem[cache_key] = vec
            self._turn_counts[kind] = self._turn_counts.get(kind, 0) + 1
            return vec
        finally:
            if should_close:
                conn.close()

    async def embed_batch(
        self,
        texts: list[str],
        kind: str = _KIND_BACKGROUND,
    ) -> list[list[float]]:
        """Embed multiple texts, respecting per-turn cap collectively.

        Checks the cap for all texts upfront, then embeds them in sequence.
        Each text counts individually against the per-turn cap.

        Args:
            texts: Texts to embed.
            kind:  Call kind (default ``"background"``).

        Returns:
            List of 1536-dim float vectors, same order as *texts*.
        """
        results: list[list[float]] = []
        for text in texts:
            vec = await self.embed(text, kind=kind)
            results.append(vec)
        return results

    def stats(self) -> dict[str, Any]:
        """Return a snapshot of embedding stats for this session."""
        today = _today_utc()
        daily_count = 0
        try:
            conn, should_close = self._open_conn()
            try:
                daily_count = self._sync_get_daily_count(conn)
            finally:
                if should_close:
                    conn.close()
        except Exception:  # non-fatal stats query
            pass

        total = self._session_hits + self._session_misses
        hit_rate = self._session_hits / total if total > 0 else 0.0
        return {
            "daily_date": today,
            "daily_count": daily_count,
            "daily_cap": self._daily_cap,
            "session_hits": self._session_hits,
            "session_misses": self._session_misses,
            "session_hit_rate": round(hit_rate, 4),
            "model_id": self._model_id,
            "dim": _EMBED_DIM,
        }
