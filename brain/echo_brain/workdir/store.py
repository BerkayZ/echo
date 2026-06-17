"""WorkdirStore - SQLite persistence for the workdir semantic index.

Three tables in ``~/Library/Application Support/Echo/memory/workdir.db``:

  workdir_files   - one row per indexed file (path, hashes, L0/L1 text, status)
  workdir_chunks  - chunk-level embedding store (cascade-deleted with their file)
  workdir_meta    - key/value store for watcher checkpoints (last_fsevent_id, etc.)

Schema version is stored in workdir_meta under key ``schema_version``.

Vector search: Python-side cosine similarity over packed float32 BLOBs (no
sqlite-vec dependency on this DB - cosine over a few thousand chunks is fast
enough in Python; sqlite-vec remains on the shared embeddings_cache.db).

Connection model: connection-per-operation, all sync work inside
``asyncio.to_thread``.  Single ``asyncio.Lock`` guards initialisation; all
reads/writes are individually thread-safe via SQLite's WAL mode.
"""
from __future__ import annotations

import asyncio
import logging
import math
import pathlib
import sqlite3
from datetime import datetime, timezone
from typing import Any

from echo_brain.workdir.hasher import blob_to_vec, vec_to_blob

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# DB path (same parent directory as spend.db and embeddings_cache.db)
# ---------------------------------------------------------------------------

_DEFAULT_WORKDIR_DB = (
    pathlib.Path.home()
    / "Library"
    / "Application Support"
    / "Echo"
    / "memory"
    / "workdir.db"
)

# ---------------------------------------------------------------------------
# Schema migrations
# To add a new version: append to _MIGRATIONS dict.
# ---------------------------------------------------------------------------

_DDL_V1 = """\
CREATE TABLE IF NOT EXISTS workdir_files (
    path             TEXT PRIMARY KEY,
    content_sha256   TEXT NOT NULL,
    size_bytes       INTEGER NOT NULL,
    mtime            REAL NOT NULL,
    last_synced_at   TEXT NOT NULL,
    l0_abstract      TEXT NOT NULL DEFAULT '',
    l1_overview      TEXT NOT NULL DEFAULT '',
    file_type        TEXT NOT NULL,
    sync_status      TEXT NOT NULL CHECK(sync_status IN
                         ('indexed','pending','skipped','failed','unindexed'))
);

CREATE TABLE IF NOT EXISTS workdir_chunks (
    chunk_id         TEXT PRIMARY KEY,
    file_path        TEXT NOT NULL REFERENCES workdir_files(path) ON DELETE CASCADE,
    chunk_index      INTEGER NOT NULL,
    text             TEXT NOT NULL,
    embedding        BLOB NOT NULL,
    token_count      INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_workdir_chunks_path ON workdir_chunks(file_path);

CREATE TABLE IF NOT EXISTS workdir_meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
"""

# Registry: schema_version -> DDL to run when upgrading TO that version.
# V1 is the bootstrap: run its DDL unconditionally on first open.
_MIGRATIONS: dict[int, str] = {
    1: _DDL_V1,
}
_CURRENT_SCHEMA_VERSION = max(_MIGRATIONS)

_SCHEMA_VERSION_KEY = "schema_version"

# ---------------------------------------------------------------------------
# Domain errors
# ---------------------------------------------------------------------------


class WorkdirStoreError(Exception):
    """Raised on unrecoverable WorkdirStore DB errors."""


# ---------------------------------------------------------------------------
# WorkdirStore
# ---------------------------------------------------------------------------


class WorkdirStore:
    """Async SQLite persistence for the workdir semantic index.

    Usage::

        store = WorkdirStore()
        await store.initialize()
        await store.upsert_file(path="/abs/path/to/file.md", ...)
        results = await store.vector_search(query_embedding=[...], k=8)

    All public methods are coroutines; blocking SQLite work runs in threads.
    """

    def __init__(self, db_path: pathlib.Path | None = None) -> None:
        self._db_path: pathlib.Path = db_path or _DEFAULT_WORKDIR_DB
        self._init_lock = asyncio.Lock()
        self._initialized = False

    # ------------------------------------------------------------------
    # Connection helpers
    # ------------------------------------------------------------------

    def _open_conn(self) -> sqlite3.Connection:
        """Open a fresh WAL-mode connection.  Caller must close."""
        conn = sqlite3.connect(str(self._db_path), check_same_thread=False)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA foreign_keys=ON")
        conn.execute("PRAGMA synchronous=NORMAL")
        return conn

    # ------------------------------------------------------------------
    # Initialization / migration
    # ------------------------------------------------------------------

    async def initialize(self) -> None:
        """Create the DB and run migrations.  Safe to call multiple times."""
        async with self._init_lock:
            if self._initialized:
                return
            await asyncio.to_thread(self._sync_init)
            self._initialized = True

    def _sync_init(self) -> None:
        """Synchronous init + migration (runs in thread)."""
        self._db_path.parent.mkdir(parents=True, exist_ok=True)
        conn = self._open_conn()
        try:
            # Bootstrap V1 (IF NOT EXISTS guards are idempotent)
            conn.executescript(_MIGRATIONS[1])
            conn.commit()

            # Read current schema version from workdir_meta
            row = conn.execute(
                "SELECT value FROM workdir_meta WHERE key = ?",
                (_SCHEMA_VERSION_KEY,),
            ).fetchone()
            current: int = int(row["value"]) if row is not None else 0

            if current == 0:
                # First-ever open: record V1
                conn.execute(
                    "INSERT OR IGNORE INTO workdir_meta (key, value) VALUES (?, ?)",
                    (_SCHEMA_VERSION_KEY, str(_CURRENT_SCHEMA_VERSION)),
                )
                conn.commit()
                current = _CURRENT_SCHEMA_VERSION
                logger.info("workdir_store.init schema_version=%d path=%s", current, self._db_path)
            else:
                # Apply any pending migrations > current
                for v in sorted(_MIGRATIONS):
                    if v <= current:
                        continue
                    logger.info("workdir_store.migrate applying_version=%d", v)
                    conn.executescript(_MIGRATIONS[v])
                    conn.execute(
                        "UPDATE workdir_meta SET value = ? WHERE key = ?",
                        (str(v), _SCHEMA_VERSION_KEY),
                    )
                    conn.commit()
                    current = v
                    logger.info("workdir_store.migrate completed_version=%d", v)

        finally:
            conn.close()

    # ------------------------------------------------------------------
    # workdir_files CRUD
    # ------------------------------------------------------------------

    async def upsert_file(
        self,
        *,
        path: str,
        content_sha256: str,
        size_bytes: int,
        mtime: float,
        file_type: str,
        sync_status: str,
        l0_abstract: str = "",
        l1_overview: str = "",
        last_synced_at: str | None = None,
    ) -> None:
        """Insert or replace a file record.

        Args:
            path:           Absolute, normalized file path (primary key).
            content_sha256: SHA-256 of normalized file content.
            size_bytes:     File size in bytes.
            mtime:          Filesystem mtime as Unix float.
            file_type:      One of 'markdown', 'code', 'text', 'binary', etc.
            sync_status:    One of 'indexed', 'pending', 'skipped', 'failed',
                            'unindexed'.
            l0_abstract:    Generated L0 abstract text (default empty).
            l1_overview:    Generated L1 overview text (default empty).
            last_synced_at: ISO8601 timestamp string (default: now UTC).
        """
        if last_synced_at is None:
            last_synced_at = datetime.now(timezone.utc).isoformat()
        await asyncio.to_thread(
            self._sync_upsert_file,
            path,
            content_sha256,
            size_bytes,
            mtime,
            file_type,
            sync_status,
            l0_abstract,
            l1_overview,
            last_synced_at,
        )

    def _sync_upsert_file(
        self,
        path: str,
        content_sha256: str,
        size_bytes: int,
        mtime: float,
        file_type: str,
        sync_status: str,
        l0_abstract: str,
        l1_overview: str,
        last_synced_at: str,
    ) -> None:
        conn = self._open_conn()
        try:
            conn.execute(
                """
                INSERT INTO workdir_files
                    (path, content_sha256, size_bytes, mtime, last_synced_at,
                     l0_abstract, l1_overview, file_type, sync_status)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(path) DO UPDATE SET
                    content_sha256 = excluded.content_sha256,
                    size_bytes     = excluded.size_bytes,
                    mtime          = excluded.mtime,
                    last_synced_at = excluded.last_synced_at,
                    l0_abstract    = excluded.l0_abstract,
                    l1_overview    = excluded.l1_overview,
                    file_type      = excluded.file_type,
                    sync_status    = excluded.sync_status
                """,
                (
                    path,
                    content_sha256,
                    size_bytes,
                    mtime,
                    last_synced_at,
                    l0_abstract,
                    l1_overview,
                    file_type,
                    sync_status,
                ),
            )
            conn.commit()
            logger.debug("workdir_store.upsert_file path=%s status=%s", path, sync_status)
        finally:
            conn.close()

    async def delete_file(self, path: str) -> None:
        """Delete a file record and cascade-delete its chunks.

        Args:
            path: Absolute file path (primary key).
        """
        await asyncio.to_thread(self._sync_delete_file, path)

    def _sync_delete_file(self, path: str) -> None:
        conn = self._open_conn()
        try:
            conn.execute("DELETE FROM workdir_files WHERE path = ?", (path,))
            conn.commit()
            logger.info("workdir_store.delete_file path=%s", path)
        finally:
            conn.close()

    async def get_file(self, path: str) -> dict[str, Any] | None:
        """Return a file record as a dict, or None if not found.

        Args:
            path: Absolute file path (primary key).

        Returns:
            Dict with keys matching the workdir_files columns, or None.
        """
        return await asyncio.to_thread(self._sync_get_file, path)

    def _sync_get_file(self, path: str) -> dict[str, Any] | None:
        conn = self._open_conn()
        try:
            row = conn.execute(
                "SELECT * FROM workdir_files WHERE path = ?", (path,)
            ).fetchone()
            return dict(row) if row is not None else None
        finally:
            conn.close()

    async def list_files(self) -> list[dict[str, Any]]:
        """Return all file records as a list of dicts."""
        return await asyncio.to_thread(self._sync_list_files)

    def _sync_list_files(self) -> list[dict[str, Any]]:
        conn = self._open_conn()
        try:
            rows = conn.execute("SELECT * FROM workdir_files ORDER BY path").fetchall()
            return [dict(r) for r in rows]
        finally:
            conn.close()

    async def count_files(self) -> int:
        """Return the total number of file records."""
        return await asyncio.to_thread(self._sync_count_files)

    def _sync_count_files(self) -> int:
        conn = self._open_conn()
        try:
            row = conn.execute("SELECT COUNT(*) AS n FROM workdir_files").fetchone()
            return int(row["n"]) if row else 0
        finally:
            conn.close()

    async def total_size_bytes(self) -> int:
        """Return the sum of size_bytes across all file records."""
        return await asyncio.to_thread(self._sync_total_size_bytes)

    def _sync_total_size_bytes(self) -> int:
        conn = self._open_conn()
        try:
            row = conn.execute(
                "SELECT COALESCE(SUM(size_bytes), 0) AS total FROM workdir_files"
            ).fetchone()
            return int(row["total"]) if row else 0
        finally:
            conn.close()

    # ------------------------------------------------------------------
    # workdir_chunks CRUD
    # ------------------------------------------------------------------

    async def upsert_chunk(
        self,
        *,
        file_path: str,
        chunk_index: int,
        text: str,
        embedding: list[float],
        token_count: int,
    ) -> None:
        """Insert or replace a chunk record.

        chunk_id is derived as ``"{file_path}::{chunk_index}"``.

        Args:
            file_path:   Parent file path (must exist in workdir_files).
            chunk_index: Zero-based chunk index within the file.
            text:        Chunk text content.
            embedding:   1536-dim float embedding vector.
            token_count: Estimated token count for the chunk.
        """
        chunk_id = f"{file_path}::{chunk_index}"
        blob = vec_to_blob(embedding)
        await asyncio.to_thread(
            self._sync_upsert_chunk, chunk_id, file_path, chunk_index, text, blob, token_count
        )

    def _sync_upsert_chunk(
        self,
        chunk_id: str,
        file_path: str,
        chunk_index: int,
        text: str,
        embedding_blob: bytes,
        token_count: int,
    ) -> None:
        conn = self._open_conn()
        try:
            conn.execute(
                """
                INSERT INTO workdir_chunks
                    (chunk_id, file_path, chunk_index, text, embedding, token_count)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(chunk_id) DO UPDATE SET
                    text        = excluded.text,
                    embedding   = excluded.embedding,
                    token_count = excluded.token_count
                """,
                (chunk_id, file_path, chunk_index, text, embedding_blob, token_count),
            )
            conn.commit()
            logger.debug(
                "workdir_store.upsert_chunk chunk_id=%s token_count=%d",
                chunk_id,
                token_count,
            )
        finally:
            conn.close()

    async def delete_chunks_for_file(self, path: str) -> None:
        """Explicitly delete all chunks for *path*.

        The ON DELETE CASCADE on workdir_chunks.file_path handles deletion
        when the parent file row is deleted via delete_file().  Call this
        when you want to clear chunks without removing the file record
        (e.g., before re-embedding).

        Args:
            path: Absolute file path.
        """
        await asyncio.to_thread(self._sync_delete_chunks, path)

    def _sync_delete_chunks(self, path: str) -> None:
        conn = self._open_conn()
        try:
            conn.execute("DELETE FROM workdir_chunks WHERE file_path = ?", (path,))
            conn.commit()
            logger.debug("workdir_store.delete_chunks path=%s", path)
        finally:
            conn.close()

    # ------------------------------------------------------------------
    # Vector search
    # ------------------------------------------------------------------

    async def vector_search(
        self,
        query_embedding: list[float],
        k: int = 8,
    ) -> list[dict[str, Any]]:
        """Return the top-k most similar chunks by cosine similarity.

        All embeddings are assumed to be L2-normalised (Titan v2 with
        normalize=True), so cosine similarity equals the dot product.
        This is computed in Python over all stored chunks.  Suitable for
        workdir sizes up to a few thousand chunks; larger corpora should
        migrate to sqlite-vec.

        Args:
            query_embedding: 1536-dim float query vector (should be normalised).
            k:               Number of top results to return (default 8).

        Returns:
            List of dicts (up to k) sorted by descending similarity, each with:
              - chunk_id, file_path, chunk_index, text, token_count
              - similarity (float, cosine similarity score)
              - path, content_sha256, l0_abstract, l1_overview, file_type,
                sync_status, size_bytes, mtime, last_synced_at
                (joined from workdir_files)
        """
        return await asyncio.to_thread(self._sync_vector_search, query_embedding, k)

    def _sync_vector_search(
        self,
        query_embedding: list[float],
        k: int,
    ) -> list[dict[str, Any]]:
        """Synchronous body of vector_search.  Runs in a thread."""
        conn = self._open_conn()
        try:
            rows = conn.execute(
                """
                SELECT
                    c.chunk_id, c.file_path, c.chunk_index, c.text,
                    c.embedding, c.token_count,
                    f.content_sha256, f.l0_abstract, f.l1_overview,
                    f.file_type, f.sync_status, f.size_bytes, f.mtime,
                    f.last_synced_at
                FROM workdir_chunks c
                JOIN workdir_files f ON f.path = c.file_path
                WHERE f.sync_status = 'indexed'
                """
            ).fetchall()
        finally:
            conn.close()

        if not rows:
            return []

        # Compute dot-product (= cosine for normalised vectors) in Python
        scored: list[tuple[float, dict[str, Any]]] = []
        q_mag = _vec_magnitude(query_embedding)
        for row in rows:
            blob = bytes(row["embedding"])
            chunk_vec = blob_to_vec(blob)
            sim = _cosine_similarity(query_embedding, chunk_vec, q_mag)
            result: dict[str, Any] = {
                "chunk_id": row["chunk_id"],
                "file_path": row["file_path"],
                "chunk_index": row["chunk_index"],
                "text": row["text"],
                "token_count": row["token_count"],
                "similarity": sim,
                "content_sha256": row["content_sha256"],
                "l0_abstract": row["l0_abstract"],
                "l1_overview": row["l1_overview"],
                "file_type": row["file_type"],
                "sync_status": row["sync_status"],
                "size_bytes": row["size_bytes"],
                "mtime": row["mtime"],
                "last_synced_at": row["last_synced_at"],
            }
            scored.append((sim, result))

        scored.sort(key=lambda t: t[0], reverse=True)
        return [r for _, r in scored[:k]]

    # ------------------------------------------------------------------
    # workdir_meta key/value
    # ------------------------------------------------------------------

    async def get_meta(self, key: str) -> str | None:
        """Return the meta value for *key*, or None if not set.

        Used for persisting watcher checkpoints like ``last_fsevent_id``.
        """
        return await asyncio.to_thread(self._sync_get_meta, key)

    def _sync_get_meta(self, key: str) -> str | None:
        conn = self._open_conn()
        try:
            row = conn.execute(
                "SELECT value FROM workdir_meta WHERE key = ?", (key,)
            ).fetchone()
            return str(row["value"]) if row is not None else None
        finally:
            conn.close()

    async def set_meta(self, key: str, value: str) -> None:
        """Set *key* -> *value* in workdir_meta (upsert).

        Args:
            key:   Meta key string (e.g. 'last_fsevent_id').
            value: Value string.
        """
        await asyncio.to_thread(self._sync_set_meta, key, value)

    def _sync_set_meta(self, key: str, value: str) -> None:
        conn = self._open_conn()
        try:
            conn.execute(
                "INSERT INTO workdir_meta (key, value) VALUES (?, ?) "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                (key, value),
            )
            conn.commit()
            logger.debug("workdir_store.set_meta key=%s", key)
        finally:
            conn.close()


# ---------------------------------------------------------------------------
# Cosine similarity helpers
# ---------------------------------------------------------------------------


def _vec_magnitude(v: list[float]) -> float:
    """Return the L2 magnitude of *v*."""
    return math.sqrt(sum(x * x for x in v))


def _cosine_similarity(a: list[float], b: list[float], a_mag: float | None = None) -> float:
    """Return cosine similarity between *a* and *b*.

    If *a_mag* is provided (pre-computed magnitude of *a*), it is reused
    to avoid redundant sqrt computation in the hot loop.
    """
    dot = sum(x * y for x, y in zip(a, b))
    mag_a = a_mag if a_mag is not None else _vec_magnitude(a)
    mag_b = _vec_magnitude(b)
    if mag_a == 0.0 or mag_b == 0.0:
        return 0.0
    return dot / (mag_a * mag_b)


# ---------------------------------------------------------------------------
# Module-level singleton (one per process)
# ---------------------------------------------------------------------------

_store: WorkdirStore | None = None
_store_lock: asyncio.Lock | None = None


def _get_store_lock() -> asyncio.Lock:
    global _store_lock
    if _store_lock is None:
        _store_lock = asyncio.Lock()
    return _store_lock


async def get_workdir_store(
    db_path: pathlib.Path | None = None,
) -> WorkdirStore:
    """Return the module-level WorkdirStore singleton, initializing on first call.

    Args:
        db_path: Override DB path (used in tests).

    Returns:
        Initialized WorkdirStore instance.
    """
    global _store
    async with _get_store_lock():
        if _store is None:
            _store = WorkdirStore(db_path=db_path)
            await _store.initialize()
    return _store
