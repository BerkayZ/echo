"""Semantic memory: facts CRUD + sqlite-vec vector ops.

SemanticStore
-------------
Manages the ``facts`` table, the ``fact_vectors`` vec0 virtual table, and the
``facts_fts`` FTS5 index in ``semantic.db``.

Schema:
- ``facts``: content, category, confidence, source_turn_id, created_at,
             last_referenced_at, superseded_by, embedding_model_id,
             fts_rowid (v2).
- ``fact_vectors``: vec0(fact_id TEXT PK, embedding FLOAT[1536]).
- ``facts_fts``: contentless FTS5 over facts.content.

Write rule:
- Cosine >= 0.92 against same-category facts: supersede (preference/context)
  or skip duplicate (fact).
- Confidence floor: skip if < 0.5.

All public methods are ``async``; blocking SQLite calls run in
``asyncio.to_thread``.

DB path: ``~/Library/Application Support/Echo/memory/semantic.db``.

Migration pattern
-----------------
``_MIGRATIONS: dict[int, str]`` maps schema version to DDL script.
``_migrate()`` iterates ``sorted(_MIGRATIONS)`` and applies any version greater
than the current ``schema_version``. To add v3: append
``_MIGRATIONS[3] = "<DDL>"`` - no other changes needed.

FTS5 rowid reverse-lookup
--------------------------
v1 used a full table scan to map FTS5 rowid to fact id. v2 adds an
``fts_rowid INTEGER`` column to ``facts`` (same ``hash(id) & 0x7FFFFFFF``
formula) with a UNIQUE index ``idx_facts_fts_rowid``. The FTS5 search joins
``WHERE facts.fts_rowid = fts.rowid``, giving O(log N) indexed lookup.

Hash collision policy: the UNIQUE index means the first inserted fact wins on
collision. Collision probability at N=50k facts is ~0.3% (birthday bound on
a 31-bit hash): accepted residual, documented here.
"""
from __future__ import annotations

import asyncio
import logging
import math
import sqlite3
import struct
import uuid
from datetime import datetime, timezone
from pathlib import Path

from pydantic import BaseModel

from echo_brain.context.db import create_fts5_table, enable_vec0, open_db

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Domain errors
# ---------------------------------------------------------------------------


class SemanticError(Exception):
    """Raised when a semantic memory operation fails."""


# ---------------------------------------------------------------------------
# Default DB path
# ---------------------------------------------------------------------------

_DEFAULT_DB_PATH = (
    Path.home()
    / "Library"
    / "Application Support"
    / "Echo"
    / "memory"
    / "semantic.db"
)

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

_EMBED_DIM = 1536
_SUPERSEDE_THRESHOLD = 0.92
_CONFIDENCE_FLOOR = 0.5
_VALID_CATEGORIES = frozenset({"preference", "fact", "context"})

# ---------------------------------------------------------------------------
# Pydantic models
# ---------------------------------------------------------------------------

Category = str  # "preference" | "fact" | "context"


class Fact(BaseModel):
    """A semantic fact record."""

    id: str
    content: str
    category: str
    confidence: float
    source_turn_id: str | None = None
    created_at: datetime
    last_referenced_at: datetime
    superseded_by: str | None = None
    embedding_model_id: str | None = None


class FactWithScore(BaseModel):
    """A fact with a relevance score (from vector or FTS search)."""

    fact: Fact
    score: float


# ---------------------------------------------------------------------------
# Schema migrations
# ---------------------------------------------------------------------------
# Migration entry: (ddl_script, python_post_fn | None).
# - ddl_script: passed to conn.executescript() inside a savepoint.
# - python_post_fn: optional callable(conn) for logic that requires Python,
#   e.g. backfilling columns whose values can't be computed in pure SQL.
# To add v3: append to _MIGRATIONS - no other changes needed.
#   _MIGRATIONS[3] = ("<DDL>", None)   # or ("<DDL>", _post_v3)
# ---------------------------------------------------------------------------

_DDL_V1 = """\
CREATE TABLE IF NOT EXISTS schema_version (
    version INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS facts (
    id                  TEXT PRIMARY KEY,
    content             TEXT NOT NULL,
    category            TEXT NOT NULL,
    confidence          REAL NOT NULL,
    source_turn_id      TEXT,
    created_at          TIMESTAMP NOT NULL,
    last_referenced_at  TIMESTAMP NOT NULL,
    superseded_by       TEXT,
    embedding_model_id  TEXT
);

CREATE INDEX IF NOT EXISTS idx_facts_category_active
    ON facts (category) WHERE superseded_by IS NULL;

CREATE INDEX IF NOT EXISTS idx_facts_last_referenced
    ON facts (last_referenced_at DESC) WHERE superseded_by IS NULL;
"""

# v2: add fts_rowid column for O(log N) FTS rowid to fact_id reverse lookup.
# SQLite has no md5 built-in, so the column is added via DDL and backfilled by
# _post_v2_semantic() which recomputes the same hash formula used at write time.
# UNIQUE index enforces one-winner-per-hash (see collision policy in module docstring).
_DDL_V2 = """\
ALTER TABLE facts ADD COLUMN fts_rowid INTEGER;
CREATE UNIQUE INDEX IF NOT EXISTS idx_facts_fts_rowid ON facts (fts_rowid);
"""


def _post_v2_semantic(conn: sqlite3.Connection) -> None:
    """Backfill fts_rowid for any pre-existing facts rows (migration v1 to v2).

    Uses the same md5-based formula as _sync_write_fact so FTS rowids remain
    consistent. On hash collision during backfill, the later fact's rowid cell
    stays NULL (UNIQUE index rejects duplicates). Those facts become unfindable
    via FTS reverse-lookup, which is the same degradation as the pre-v2 scan
    for the collision loser.
    """
    import hashlib  # noqa: PLC0415

    rows = conn.execute("SELECT id FROM facts WHERE fts_rowid IS NULL").fetchall()
    for row in rows:
        fid: str = row["id"]
        rowid = int(hashlib.md5(fid.encode()).hexdigest(), 16) & 0x7FFFFFFF
        try:
            with conn:
                conn.execute(
                    "UPDATE facts SET fts_rowid = ? WHERE id = ?",
                    (rowid, fid),
                )
        except sqlite3.IntegrityError:
            # Hash collision: leave fts_rowid NULL for this fact (documented residual).
            logger.warning(
                "semantic.v2_backfill: hash collision for fact_id=%s rowid=%d; "
                "fts_rowid left NULL (fact un-findable via FTS reverse-lookup)",
                fid,
                rowid,
            )


# Registry: version → (ddl_script, optional_python_post).
# _migrate() applies all versions > current in sorted order.
_MIGRATIONS: dict[int, tuple[str, object]] = {
    1: (_DDL_V1, None),
    2: (_DDL_V2, _post_v2_semantic),
}

_SCHEMA_VERSION = max(_MIGRATIONS)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _now_iso() -> str:
    return datetime.now(tz=timezone.utc).isoformat()


def _parse_dt(value: str) -> datetime:
    dt = datetime.fromisoformat(value)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt


def _vec_to_blob(vec: list[float]) -> bytes:
    return struct.pack(f"<{len(vec)}f", *vec)


def _blob_to_vec(blob: bytes) -> list[float]:
    n = len(blob) // 4
    return list(struct.unpack(f"<{n}f", blob))


def _cosine_similarity(a: list[float], b: list[float]) -> float:
    """Compute cosine similarity between two vectors.

    Both inputs should be normalised (unit length) so this reduces to
    dot-product; kept general for correctness.
    """
    if len(a) != len(b):
        return 0.0
    dot = sum(x * y for x, y in zip(a, b))
    norm_a = math.sqrt(sum(x * x for x in a))
    norm_b = math.sqrt(sum(x * x for x in b))
    if norm_a == 0.0 or norm_b == 0.0:
        return 0.0
    return dot / (norm_a * norm_b)


def _row_to_fact(row: sqlite3.Row) -> Fact:
    return Fact(
        id=row["id"],
        content=row["content"],
        category=row["category"],
        confidence=float(row["confidence"]),
        source_turn_id=row["source_turn_id"],
        created_at=_parse_dt(row["created_at"]),
        last_referenced_at=_parse_dt(row["last_referenced_at"]),
        superseded_by=row["superseded_by"],
        embedding_model_id=row["embedding_model_id"],
    )


# ---------------------------------------------------------------------------
# Fact negation heuristic (for "fact" category supersession)
# ---------------------------------------------------------------------------

_NEGATION_TOKENS = frozenset(
    {
        "not",
        "no",
        "no longer",
        "actually",
        "changed to",
        "changed",
        "updated to",
        "now",
        "but",
        "however",
        "wrong",
        "incorrect",
        "mistaken",
    }
)


def _looks_like_update(new_content: str) -> bool:
    """Return True if the new content looks like it negates/updates an old fact."""
    lower = new_content.lower()
    return any(tok in lower for tok in _NEGATION_TOKENS)


def _build_fts_prefix_query(query_text: str) -> str:
    """Convert free-text query to FTS5 prefix-match expression.

    Splits on whitespace, strips FTS5 special characters from each token, and
    appends ``*`` so e.g. "hiking" matches "hiking" even with inflected forms.

    Returns empty string if no valid tokens (caller should skip the query).
    """
    import re  # noqa: PLC0415
    clean = re.sub(r'[\"():^*]', ' ', query_text)
    tokens = [t.strip() for t in clean.split() if t.strip()]
    if not tokens:
        return ""
    return " ".join(f"{t}*" for t in tokens)


# ---------------------------------------------------------------------------
# SemanticStore
# ---------------------------------------------------------------------------


class SemanticStore:
    """Manages semantic (facts) memory in SQLite + sqlite-vec.

    Usage::

        store = SemanticStore()
        await store.initialise()
        fact_id = await store.upsert(
            content="User prefers dark mode",
            category="preference",
            confidence=0.9,
            source_turn_id=turn_id,
            embedding=vec,
        )
        results = await store.vector_search(query_vec, k=10)
        results = await store.fts_search("dark mode", k=10)
    """

    def __init__(
        self,
        path: str | Path | None = None,
        model_id: str | None = None,
    ) -> None:
        raw = path if path is not None else _DEFAULT_DB_PATH
        self._path: Path = Path(str(raw))
        self._model_id = model_id or "amazon.titan-embed-text-v2:0"
        self._memory_conn: sqlite3.Connection | None = None

    @property
    def db_path(self) -> Path:
        return self._path

    def _is_memory(self) -> bool:
        return str(self._path) == ":memory:"

    def _open_conn(self) -> tuple[sqlite3.Connection, bool]:
        if self._is_memory():
            if self._memory_conn is None:
                self._memory_conn = self._make_conn(":memory:")
                enable_vec0(self._memory_conn)
            return self._memory_conn, False
        conn = self._make_conn(self._path)
        enable_vec0(conn)
        return conn, True

    def _make_conn(self, path: str | Path) -> sqlite3.Connection:
        conn = open_db(path)
        return conn

    # ------------------------------------------------------------------
    # Initialisation
    # ------------------------------------------------------------------

    async def initialise(self) -> None:
        """Create DB directory + apply schema migrations."""
        await asyncio.to_thread(self._sync_init)

    def _sync_init(self) -> None:
        if not self._is_memory():
            self._path.parent.mkdir(parents=True, exist_ok=True)
        conn, should_close = self._open_conn()
        try:
            self._migrate(conn)
        finally:
            if should_close:
                conn.close()

    def _migrate(self, conn: sqlite3.Connection) -> None:
        """Apply schema migrations idempotently.

        Iterates ``_MIGRATIONS`` in version order and applies any version
        greater than the stored ``schema_version``. After each DDL script, the
        optional Python post-function is called for logic that requires Python,
        e.g. md5-based backfills. ``schema_version`` is updated after each step
        so a crash mid-migration leaves the DB at the last completed version.

        To add v3: append ``_MIGRATIONS[3] = ("<DDL>", None)`` and re-open.
        """
        # Bootstrap: v1 DDL creates the schema_version table, so we must
        # run it before querying the version. For subsequent opens the
        # IF NOT EXISTS guards make it a no-op.
        v1_ddl, _v1_post = _MIGRATIONS[1]
        with conn:
            conn.executescript(v1_ddl)

        # vec0 outside transaction (some sqlite builds disallow DDL in transaction)
        conn.execute(
            "CREATE VIRTUAL TABLE IF NOT EXISTS fact_vectors USING vec0("
            "  fact_id TEXT PRIMARY KEY,"
            f"  embedding FLOAT[{_EMBED_DIM}]"
            ")"
        )

        # FTS5 contentless mirror
        create_fts5_table(conn, "facts_fts", ["content"])

        # Read current version (NULL → 0 means schema_version row not yet seeded)
        row = conn.execute("SELECT version FROM schema_version").fetchone()
        current: int = int(row["version"]) if row is not None else 0

        # Seed version row if missing (first-ever open)
        if row is None:
            with conn:
                conn.execute(
                    "INSERT INTO schema_version (version) VALUES (1)",
                )
            current = 1

        # Apply any pending migrations above the current version.
        for v in sorted(_MIGRATIONS):
            if v <= current:
                continue
            ddl, post_fn = _MIGRATIONS[v]
            logger.info("semantic.migrate applying v%d", v)
            with conn:
                conn.executescript(ddl)
            if post_fn is not None:
                assert callable(post_fn)
                post_fn(conn)  # type: ignore[call-arg]
            with conn:
                conn.execute("UPDATE schema_version SET version = ?", (v,))
            current = v
            logger.info("semantic.migrate completed v%d", v)

    # ------------------------------------------------------------------
    # upsert
    # ------------------------------------------------------------------

    async def upsert(
        self,
        content: str,
        category: str,
        confidence: float,
        source_turn_id: str | None,
        embedding: list[float],
    ) -> str | None:
        """Insert or supersede a fact.

        Returns the new fact_id if written, or None if skipped (duplicate or
        confidence floor).

        Rules:
        - Drop if confidence < 0.5.
        - Drop if category is invalid.
        - Cosine >= 0.92 against existing same-category facts:
          - preference/context: mark old as superseded_by new.
          - fact: supersede if content looks like an update; else skip.
        - Below 0.92: write as a new fact.
        """
        if confidence < _CONFIDENCE_FLOOR:
            logger.debug(
                "semantic.upsert skipped: confidence=%.2f < floor=%.2f content=%r",
                confidence,
                _CONFIDENCE_FLOOR,
                content[:60],
            )
            return None

        if category not in _VALID_CATEGORIES:
            logger.warning("semantic.upsert invalid category=%r; skipping", category)
            return None

        fact_id: str | None = await asyncio.to_thread(
            self._sync_upsert,
            content,
            category,
            confidence,
            source_turn_id,
            embedding,
        )
        return fact_id

    def _sync_upsert(
        self,
        content: str,
        category: str,
        confidence: float,
        source_turn_id: str | None,
        embedding: list[float],
    ) -> str | None:
        conn, should_close = self._open_conn()
        try:
            # Find similar existing active facts in same category via vector search
            similar = self._sync_vector_search_category(
                conn, embedding, k=3, category=category
            )

            for existing_id, score, _existing_content in similar:
                if score >= _SUPERSEDE_THRESHOLD:
                    if category in ("preference", "context"):
                        # Supersede old fact
                        new_id = str(uuid.uuid4())
                        self._sync_write_fact(
                            conn, new_id, content, category, confidence,
                            source_turn_id, embedding,
                        )
                        with conn:
                            conn.execute(
                                "UPDATE facts SET superseded_by = ? WHERE id = ?",
                                (new_id, existing_id),
                            )
                        logger.debug(
                            "semantic.superseded old=%s new=%s category=%s",
                            existing_id, new_id, category,
                        )
                        return new_id
                    else:  # "fact" category
                        if _looks_like_update(content):
                            # Supersede old
                            new_id = str(uuid.uuid4())
                            self._sync_write_fact(
                                conn, new_id, content, category, confidence,
                                source_turn_id, embedding,
                            )
                            with conn:
                                conn.execute(
                                    "UPDATE facts SET superseded_by = ? WHERE id = ?",
                                    (new_id, existing_id),
                                )
                            logger.debug(
                                "semantic.superseded(fact) old=%s new=%s",
                                existing_id, new_id,
                            )
                            return new_id
                        else:
                            # Skip duplicate
                            logger.debug(
                                "semantic.skip_duplicate similarity=%.3f category=%s",
                                score, category,
                            )
                            return None

            # No similar enough fact found → write as new
            new_id = str(uuid.uuid4())
            self._sync_write_fact(
                conn, new_id, content, category, confidence,
                source_turn_id, embedding,
            )
            return new_id
        finally:
            if should_close:
                conn.close()

    def _sync_write_fact(
        self,
        conn: sqlite3.Connection,
        fact_id: str,
        content: str,
        category: str,
        confidence: float,
        source_turn_id: str | None,
        embedding: list[float],
    ) -> None:
        """Write a new fact row + vector + FTS entry atomically.

        fts_rowid is stored in the facts row so FTS searches can join on
        ``WHERE facts.fts_rowid = fts.rowid`` in O(log N) instead of scanning.
        """
        import hashlib  # noqa: PLC0415

        now = _now_iso()
        blob = _vec_to_blob(embedding)

        # Stable rowid: md5(fact_id) masked to a positive 31-bit int.
        rowid = int(hashlib.md5(fact_id.encode()).hexdigest(), 16) & 0x7FFFFFFF

        with conn:
            conn.execute(
                "INSERT INTO facts "
                "(id, content, category, confidence, source_turn_id, "
                " created_at, last_referenced_at, superseded_by, embedding_model_id,"
                " fts_rowid) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?, ?)",
                (
                    fact_id, content, category, confidence, source_turn_id,
                    now, now, self._model_id, rowid,
                ),
            )
            conn.execute(
                "INSERT OR REPLACE INTO fact_vectors (fact_id, embedding) VALUES (?, ?)",
                (fact_id, blob),
            )
            conn.execute(
                "INSERT OR REPLACE INTO facts_fts (rowid, content) VALUES (?, ?)",
                (rowid, content),
            )

    # ------------------------------------------------------------------
    # vector_search
    # ------------------------------------------------------------------

    def _sync_vector_search_category(
        self,
        conn: sqlite3.Connection,
        query_vec: list[float],
        k: int,
        category: str | None,
    ) -> list[tuple[str, float, str]]:
        """Return (fact_id, cosine_score, content) tuples from vec0 KNN."""
        blob = _vec_to_blob(query_vec)
        rows = conn.execute(
            "SELECT fv.fact_id, fv.distance "
            "FROM fact_vectors fv "
            f"WHERE fv.embedding MATCH ? AND k = ?",
            (blob, k * 3),  # over-fetch then filter
        ).fetchall()

        results: list[tuple[str, float, str]] = []
        for row in rows:
            fact_id: str = row["fact_id"]
            # sqlite-vec returns raw L2 distance; for correctness we fetch the
            # stored vector and compute cosine similarity directly.
            if category is not None:
                fact_row = conn.execute(
                    "SELECT id, content, superseded_by FROM facts "
                    "WHERE id = ? AND superseded_by IS NULL AND category = ?",
                    (fact_id, category),
                ).fetchone()
            else:
                fact_row = conn.execute(
                    "SELECT id, content, superseded_by FROM facts "
                    "WHERE id = ? AND superseded_by IS NULL",
                    (fact_id,),
                ).fetchone()
            if fact_row is None:
                continue

            vec_row = conn.execute(
                "SELECT embedding FROM fact_vectors WHERE fact_id = ?",
                (fact_id,),
            ).fetchone()
            if vec_row is None:
                continue

            stored_vec = _blob_to_vec(bytes(vec_row["embedding"]))
            score = _cosine_similarity(query_vec, stored_vec)
            results.append((fact_id, score, fact_row["content"]))

        results.sort(key=lambda x: x[1], reverse=True)
        return results[:k]

    async def vector_search(
        self,
        query_vec: list[float],
        k: int = 10,
        category: str | None = None,
    ) -> list[FactWithScore]:
        """Return top-k facts by cosine similarity to query_vec.

        Only returns active (non-superseded) facts.

        Args:
            query_vec: 1536-dim query embedding.
            k:         Maximum number of results.
            category:  Optional category filter.

        Returns:
            List of FactWithScore ordered by descending score.
        """
        return await asyncio.to_thread(
            self._sync_vector_search_full, query_vec, k, category
        )

    def _sync_vector_search_full(
        self,
        query_vec: list[float],
        k: int,
        category: str | None,
    ) -> list[FactWithScore]:
        conn, should_close = self._open_conn()
        try:
            hits = self._sync_vector_search_category(conn, query_vec, k, category)
            results: list[FactWithScore] = []
            for fact_id, score, _content in hits:
                fact_row = conn.execute(
                    "SELECT * FROM facts WHERE id = ?", (fact_id,)
                ).fetchone()
                if fact_row is None:
                    continue
                results.append(FactWithScore(fact=_row_to_fact(fact_row), score=score))
            return results
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # fts_search
    # ------------------------------------------------------------------

    async def fts_search(
        self,
        query_text: str,
        k: int = 10,
    ) -> list[FactWithScore]:
        """Return top-k facts by FTS5 BM25 score.

        Only returns active (non-superseded) facts.
        BM25 returns negative scores; we negate so higher is better.

        Args:
            query_text: FTS5 match query.
            k:          Maximum number of results.

        Returns:
            List of FactWithScore ordered by descending score.
        """
        return await asyncio.to_thread(self._sync_fts_search, query_text, k)

    def _sync_fts_search(
        self, query_text: str, k: int
    ) -> list[FactWithScore]:
        conn, should_close = self._open_conn()
        try:
            fts_query = _build_fts_prefix_query(query_text)
            if not fts_query:
                return []
            # Join FTS5 rowid to facts.fts_rowid (UNIQUE indexed, O(log N)).
            # facts.fts_rowid is populated at write time and backfilled by the v2
            # migration. The join implicitly filters to active facts via
            # superseded_by IS NULL.
            rows = conn.execute(
                "SELECT f.*, -bm25(facts_fts) as score "
                "FROM facts_fts "
                "JOIN facts f ON f.fts_rowid = facts_fts.rowid "
                "WHERE facts_fts MATCH ? "
                "  AND f.superseded_by IS NULL "
                "ORDER BY bm25(facts_fts) "
                "LIMIT ?",
                (fts_query, k),
            ).fetchall()

            results: list[FactWithScore] = [
                FactWithScore(fact=_row_to_fact(row), score=float(row["score"]))
                for row in rows
            ]
            results.sort(key=lambda x: x.score, reverse=True)
            return results
        except sqlite3.OperationalError as exc:
            # FTS query parse error (bad syntax) - return empty
            logger.warning("semantic.fts_search error: %s", exc)
            return []
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # mark_superseded
    # ------------------------------------------------------------------

    async def mark_superseded(self, old_id: str, new_id: str) -> None:
        """Mark *old_id* as superseded by *new_id*."""
        await asyncio.to_thread(self._sync_mark_superseded, old_id, new_id)

    def _sync_mark_superseded(self, old_id: str, new_id: str) -> None:
        conn, should_close = self._open_conn()
        try:
            with conn:
                conn.execute(
                    "UPDATE facts SET superseded_by = ? WHERE id = ?",
                    (new_id, old_id),
                )
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # by_id
    # ------------------------------------------------------------------

    async def by_id(self, fact_id: str) -> Fact | None:
        """Return a fact by id, or None if not found."""
        return await asyncio.to_thread(self._sync_by_id, fact_id)

    def _sync_by_id(self, fact_id: str) -> Fact | None:
        conn, should_close = self._open_conn()
        try:
            row = conn.execute(
                "SELECT * FROM facts WHERE id = ?", (fact_id,)
            ).fetchone()
            return _row_to_fact(row) if row else None
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # bump_last_referenced
    # ------------------------------------------------------------------

    async def bump_last_referenced(self, fact_ids: list[str]) -> None:
        """Update last_referenced_at for the given fact ids (best-effort)."""
        if not fact_ids:
            return
        try:
            await asyncio.to_thread(self._sync_bump_last_referenced, fact_ids)
        except Exception as exc:  # non-fatal
            logger.warning("semantic.bump_last_referenced failed: %s", exc)

    def _sync_bump_last_referenced(self, fact_ids: list[str]) -> None:
        conn, should_close = self._open_conn()
        try:
            now = _now_iso()
            placeholders = ",".join("?" * len(fact_ids))
            with conn:
                conn.execute(
                    f"UPDATE facts SET last_referenced_at = ? "
                    f"WHERE id IN ({placeholders})",
                    [now, *fact_ids],
                )
        finally:
            if should_close:
                conn.close()
