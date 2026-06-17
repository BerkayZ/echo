"""Procedural memory: skills CRUD + sqlite-vec vector ops.

ProceduralStore
---------------
Manages the ``skills`` table, the ``skill_vectors`` vec0 virtual table, and
the ``skills_fts`` FTS5 index in ``procedural.db``.

Schema:
- ``skills``: name, description, trigger_keywords, artifact_path,
              artifact_type, success_count, failure_count, created_at,
              last_used_at, embedding_model_id, fts_rowid (v2).
- ``skill_vectors``: vec0(skill_id TEXT PK, embedding FLOAT[1536]).
- ``skills_fts``: contentless FTS5 over skills.description.

Embedding input: ``description + "\\n" + " ".join(trigger_keywords)``.

File layout:
  ``workdir/skills/<skill_name>/manifest.json`` + ``run.js`` or ``macro.json``.

reconcile_with_filesystem(): walks the skills directory, inserts new manifests,
removes orphaned DB rows.

Migration pattern
-----------------
``_MIGRATIONS: dict[int, tuple[str, callable|None]]`` maps schema version to
(DDL script, optional Python post-function). ``_migrate()`` iterates
``sorted(_MIGRATIONS)`` and applies any version > current ``schema_version``.
To add v3: ``_MIGRATIONS[3] = ("<DDL>", None)``.

FTS5 rowid reverse-lookup
--------------------------
v2 adds ``fts_rowid INTEGER`` to ``skills`` with a UNIQUE index. FTS search
joins ``WHERE skills.fts_rowid = fts.rowid`` (O(log N)). Collision policy:
same as semantic.py - first-inserted skill wins; collision loser keeps NULL
fts_rowid and is invisible to FTS reverse-lookup (documented residual).
"""
from __future__ import annotations

import asyncio
import json
import logging
import math
import sqlite3
import struct
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from pydantic import BaseModel

from echo_brain.context.db import create_fts5_table, enable_vec0, open_db

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Domain error
# ---------------------------------------------------------------------------


class ProceduralError(Exception):
    """Raised when a procedural memory operation fails."""


# ---------------------------------------------------------------------------
# Default DB path
# ---------------------------------------------------------------------------

_DEFAULT_DB_PATH = (
    Path.home()
    / "Library"
    / "Application Support"
    / "Echo"
    / "memory"
    / "procedural.db"
)

_EMBED_DIM = 1536
_MIN_SCORE_DEFAULT = 0.75  # minimum cosine for "surface to model"

# ---------------------------------------------------------------------------
# Pydantic models
# ---------------------------------------------------------------------------


class Skill(BaseModel):
    """A procedural skill record."""

    id: str
    name: str
    description: str
    trigger_keywords: list[str]
    artifact_path: str
    artifact_type: str  # "js" | "macro" | "shell"
    success_count: int
    failure_count: int
    created_at: datetime
    last_used_at: datetime | None = None
    embedding_model_id: str | None = None


class SkillWithScore(BaseModel):
    """A skill with a relevance score."""

    skill: Skill
    score: float


# ---------------------------------------------------------------------------
# Schema migrations
# ---------------------------------------------------------------------------
# To add v3: _MIGRATIONS[3] = ("<DDL>", None) - no other changes needed.
# ---------------------------------------------------------------------------

_DDL_V1 = """\
CREATE TABLE IF NOT EXISTS schema_version (
    version INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS skills (
    id                  TEXT PRIMARY KEY,
    name                TEXT NOT NULL,
    description         TEXT NOT NULL,
    trigger_keywords    TEXT NOT NULL DEFAULT '[]',
    artifact_path       TEXT NOT NULL,
    artifact_type       TEXT NOT NULL,
    success_count       INTEGER NOT NULL DEFAULT 0,
    failure_count       INTEGER NOT NULL DEFAULT 0,
    created_at          TIMESTAMP NOT NULL,
    last_used_at        TIMESTAMP,
    embedding_model_id  TEXT
);

CREATE INDEX IF NOT EXISTS idx_skills_last_used
    ON skills (last_used_at DESC);
"""

# v2: add fts_rowid column for O(log N) FTS rowid → skill_id reverse lookup.
# Python post-fn backfills existing rows (md5 not available in SQLite).
_DDL_V2 = """\
ALTER TABLE skills ADD COLUMN fts_rowid INTEGER;
CREATE UNIQUE INDEX IF NOT EXISTS idx_skills_fts_rowid ON skills (fts_rowid);
"""


def _post_v2_procedural(conn: sqlite3.Connection) -> None:
    """Backfill fts_rowid for any pre-existing skills rows (migration v1 to v2).

    Same collision policy as semantic.py: first-inserted wins; collision loser's
    fts_rowid left NULL, becoming invisible to FTS reverse-lookup.
    """
    import hashlib  # noqa: PLC0415

    rows = conn.execute("SELECT id FROM skills WHERE fts_rowid IS NULL").fetchall()
    for row in rows:
        sid: str = row["id"]
        rowid = int(hashlib.md5(sid.encode()).hexdigest(), 16) & 0x7FFFFFFF
        try:
            with conn:
                conn.execute(
                    "UPDATE skills SET fts_rowid = ? WHERE id = ?",
                    (rowid, sid),
                )
        except sqlite3.IntegrityError:
            logger.warning(
                "procedural.v2_backfill: hash collision for skill_id=%s rowid=%d; "
                "fts_rowid left NULL (skill un-findable via FTS reverse-lookup)",
                sid,
                rowid,
            )


# Registry: version → (ddl_script, optional_python_post).
_MIGRATIONS: dict[int, tuple[str, object]] = {
    1: (_DDL_V1, None),
    2: (_DDL_V2, _post_v2_procedural),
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
    if len(a) != len(b):
        return 0.0
    dot = sum(x * y for x, y in zip(a, b))
    norm_a = math.sqrt(sum(x * x for x in a))
    norm_b = math.sqrt(sum(x * x for x in b))
    if norm_a == 0.0 or norm_b == 0.0:
        return 0.0
    return dot / (norm_a * norm_b)


def _row_to_skill(row: sqlite3.Row) -> Skill:
    raw_kw = row["trigger_keywords"]
    keywords: list[str] = json.loads(raw_kw) if raw_kw else []
    raw_last = row["last_used_at"]
    return Skill(
        id=row["id"],
        name=row["name"],
        description=row["description"],
        trigger_keywords=keywords,
        artifact_path=row["artifact_path"],
        artifact_type=row["artifact_type"],
        success_count=int(row["success_count"]),
        failure_count=int(row["failure_count"]),
        created_at=_parse_dt(row["created_at"]),
        last_used_at=_parse_dt(raw_last) if raw_last else None,
        embedding_model_id=row["embedding_model_id"],
    )


def _embed_input_for_skill(description: str, trigger_keywords: list[str]) -> str:
    """Build the embedding input string for a skill."""
    return description + "\n" + " ".join(trigger_keywords)


def _build_fts_prefix_query(query_text: str) -> str:
    """Convert free-text query to FTS5 prefix-match expression.

    Splits on whitespace, strips FTS5 special characters from each token, and
    appends ``*`` so e.g. "pull request" matches "pull requests".

    Returns empty string if no valid tokens (caller should skip the query).
    """
    import re  # noqa: PLC0415
    # Strip FTS5 special chars: double-quotes, colons, parentheses, caret
    clean = re.sub(r'[\"():^*]', ' ', query_text)
    tokens = [t.strip() for t in clean.split() if t.strip()]
    if not tokens:
        return ""
    return " ".join(f"{t}*" for t in tokens)


# ---------------------------------------------------------------------------
# ProceduralStore
# ---------------------------------------------------------------------------


class ProceduralStore:
    """Manages procedural (skills) memory in SQLite + sqlite-vec.

    Usage::

        store = ProceduralStore()
        await store.initialise()
        skill_id = await store.create_skill(
            name="list-prs",
            description="List open PRs in the current GitHub repo via gh CLI.",
            trigger_keywords=["pr", "pull request", "github"],
            artifact_path="workdir/skills/list-prs/script.sh",
            artifact_type="shell",
            embedding=vec,
        )
        results = await store.vector_search(query_vec, k=3)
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
                self._memory_conn = open_db(":memory:")
                enable_vec0(self._memory_conn)
            return self._memory_conn, False
        conn = open_db(self._path)
        enable_vec0(conn)
        return conn, True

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

        Same pattern as semantic.py ``_migrate()``.
        To add v3: append ``_MIGRATIONS[3] = ("<DDL>", None)`` and re-open.
        """
        # Bootstrap v1 DDL (creates schema_version; IF NOT EXISTS guards make
        # subsequent opens no-ops).
        v1_ddl, _v1_post = _MIGRATIONS[1]
        with conn:
            conn.executescript(v1_ddl)

        # vec0 outside transaction (some SQLite builds disallow DDL inside a transaction)
        conn.execute(
            "CREATE VIRTUAL TABLE IF NOT EXISTS skill_vectors USING vec0("
            "  skill_id TEXT PRIMARY KEY,"
            f"  embedding FLOAT[{_EMBED_DIM}]"
            ")"
        )

        create_fts5_table(conn, "skills_fts", ["description"])

        row = conn.execute("SELECT version FROM schema_version").fetchone()
        current: int = int(row["version"]) if row is not None else 0

        if row is None:
            with conn:
                conn.execute("INSERT INTO schema_version (version) VALUES (1)")
            current = 1

        for v in sorted(_MIGRATIONS):
            if v <= current:
                continue
            ddl, post_fn = _MIGRATIONS[v]
            logger.info("procedural.migrate applying v%d", v)
            with conn:
                conn.executescript(ddl)
            if post_fn is not None:
                assert callable(post_fn)
                post_fn(conn)  # type: ignore[call-arg]
            with conn:
                conn.execute("UPDATE schema_version SET version = ?", (v,))
            current = v
            logger.info("procedural.migrate completed v%d", v)

    # ------------------------------------------------------------------
    # create_skill
    # ------------------------------------------------------------------

    async def create_skill(
        self,
        name: str,
        description: str,
        trigger_keywords: list[str],
        artifact_path: str,
        artifact_type: str,
        embedding: list[float],
    ) -> str:
        """Insert a new skill record.

        Args:
            name:              Skill name (slug, e.g. "list-prs").
            description:       Human-readable description.
            trigger_keywords:  Words/phrases that suggest this skill is relevant.
            artifact_path:     Path to the skill artifact (manifest.json dir).
            artifact_type:     "js" | "macro" | "shell".
            embedding:         Pre-computed 1536-dim embedding vector.

        Returns:
            The new skill_id (UUID).
        """
        skill_id: str = await asyncio.to_thread(
            self._sync_create_skill,
            name, description, trigger_keywords, artifact_path, artifact_type, embedding,
        )
        return skill_id

    def _sync_create_skill(
        self,
        name: str,
        description: str,
        trigger_keywords: list[str],
        artifact_path: str,
        artifact_type: str,
        embedding: list[float],
    ) -> str:
        import hashlib  # noqa: PLC0415

        conn, should_close = self._open_conn()
        try:
            skill_id = str(uuid.uuid4())
            now = _now_iso()
            blob = _vec_to_blob(embedding)
            kw_json = json.dumps(trigger_keywords)

            # Stable FTS rowid in the row for O(log N) reverse-lookup.
            rowid = int(hashlib.md5(skill_id.encode()).hexdigest(), 16) & 0x7FFFFFFF

            embed_input = _embed_input_for_skill(description, trigger_keywords)
            _ = embed_input  # stored in description for FTS; full text logged

            with conn:
                conn.execute(
                    "INSERT INTO skills "
                    "(id, name, description, trigger_keywords, artifact_path, "
                    " artifact_type, success_count, failure_count, created_at, "
                    " last_used_at, embedding_model_id, fts_rowid) "
                    "VALUES (?, ?, ?, ?, ?, ?, 0, 0, ?, NULL, ?, ?)",
                    (
                        skill_id, name, description, kw_json, artifact_path,
                        artifact_type, now, self._model_id, rowid,
                    ),
                )
                conn.execute(
                    "INSERT OR REPLACE INTO skill_vectors (skill_id, embedding) "
                    "VALUES (?, ?)",
                    (skill_id, blob),
                )
                conn.execute(
                    "INSERT OR REPLACE INTO skills_fts (rowid, description) VALUES (?, ?)",
                    (rowid, description),
                )
            logger.info("procedural.create_skill id=%s name=%r", skill_id, name)
            return skill_id
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # vector_search
    # ------------------------------------------------------------------

    async def vector_search(
        self,
        query_vec: list[float],
        k: int = 3,
        min_score: float = _MIN_SCORE_DEFAULT,
    ) -> list[SkillWithScore]:
        """Return top-k skills by cosine similarity, filtered by min_score.

        Only skills with cosine >= min_score are returned (surface threshold: 0.75).

        Args:
            query_vec:  1536-dim query vector.
            k:          Maximum number of results.
            min_score:  Minimum cosine similarity threshold.

        Returns:
            List of SkillWithScore ordered by descending score.
        """
        return await asyncio.to_thread(
            self._sync_vector_search, query_vec, k, min_score
        )

    def _sync_vector_search(
        self,
        query_vec: list[float],
        k: int,
        min_score: float,
    ) -> list[SkillWithScore]:
        conn, should_close = self._open_conn()
        try:
            blob = _vec_to_blob(query_vec)
            rows = conn.execute(
                "SELECT sv.skill_id FROM skill_vectors sv "
                "WHERE sv.embedding MATCH ? AND k = ?",
                (blob, k * 3),
            ).fetchall()

            results: list[SkillWithScore] = []
            for row in rows:
                skill_id: str = row["skill_id"]
                vec_row = conn.execute(
                    "SELECT embedding FROM skill_vectors WHERE skill_id = ?",
                    (skill_id,),
                ).fetchone()
                if vec_row is None:
                    continue
                stored_vec = _blob_to_vec(bytes(vec_row["embedding"]))
                score = _cosine_similarity(query_vec, stored_vec)
                if score < min_score:
                    continue
                skill_row = conn.execute(
                    "SELECT * FROM skills WHERE id = ?", (skill_id,)
                ).fetchone()
                if skill_row is None:
                    continue
                results.append(SkillWithScore(skill=_row_to_skill(skill_row), score=score))

            results.sort(key=lambda x: x.score, reverse=True)
            return results[:k]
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
    ) -> list[SkillWithScore]:
        """Return top-k skills by FTS5 BM25 score."""
        return await asyncio.to_thread(self._sync_fts_search, query_text, k)

    def _sync_fts_search(self, query_text: str, k: int) -> list[SkillWithScore]:
        conn, should_close = self._open_conn()
        try:
            fts_query = _build_fts_prefix_query(query_text)
            if not fts_query:
                return []
            # Join FTS5 rowid to skills.fts_rowid (UNIQUE indexed, O(log N)).
            rows = conn.execute(
                "SELECT s.*, -bm25(skills_fts) as score "
                "FROM skills_fts "
                "JOIN skills s ON s.fts_rowid = skills_fts.rowid "
                "WHERE skills_fts MATCH ? "
                "ORDER BY bm25(skills_fts) "
                "LIMIT ?",
                (fts_query, k),
            ).fetchall()

            results: list[SkillWithScore] = [
                SkillWithScore(skill=_row_to_skill(row), score=float(row["score"]))
                for row in rows
            ]
            results.sort(key=lambda x: x.score, reverse=True)
            return results
        except sqlite3.OperationalError as exc:
            logger.warning("procedural.fts_search error: %s", exc)
            return []
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # record_use
    # ------------------------------------------------------------------

    async def record_use(self, skill_id: str, success: bool) -> None:
        """Increment success_count or failure_count and update last_used_at."""
        await asyncio.to_thread(self._sync_record_use, skill_id, success)

    def _sync_record_use(self, skill_id: str, success: bool) -> None:
        conn, should_close = self._open_conn()
        try:
            now = _now_iso()
            with conn:
                if success:
                    conn.execute(
                        "UPDATE skills SET success_count = success_count + 1,"
                        " last_used_at = ? WHERE id = ?",
                        (now, skill_id),
                    )
                else:
                    conn.execute(
                        "UPDATE skills SET failure_count = failure_count + 1,"
                        " last_used_at = ? WHERE id = ?",
                        (now, skill_id),
                    )
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # by_id / list_all
    # ------------------------------------------------------------------

    async def by_id(self, skill_id: str) -> Skill | None:
        """Return a skill by id, or None if not found."""
        return await asyncio.to_thread(self._sync_by_id, skill_id)

    def _sync_by_id(self, skill_id: str) -> Skill | None:
        conn, should_close = self._open_conn()
        try:
            row = conn.execute(
                "SELECT * FROM skills WHERE id = ?", (skill_id,)
            ).fetchone()
            return _row_to_skill(row) if row else None
        finally:
            if should_close:
                conn.close()

    async def list_all(self) -> list[Skill]:
        """Return all skills."""
        return await asyncio.to_thread(self._sync_list_all)

    def _sync_list_all(self) -> list[Skill]:
        conn, should_close = self._open_conn()
        try:
            rows = conn.execute("SELECT * FROM skills ORDER BY created_at").fetchall()
            return [_row_to_skill(r) for r in rows]
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # reconcile_with_filesystem
    # ------------------------------------------------------------------

    async def reconcile_with_filesystem(
        self,
        skills_dir: str | Path,
        embedder: Any | None = None,
    ) -> None:
        """Reconcile the DB with the skills directory on disk.

        Three-phase async-safe design (no run_until_complete inside to_thread):
          (a) Collect manifests synchronously in a thread.
          (b) Embed new skills asynchronously.
          (c) Apply DB writes synchronously in a thread.

        Args:
            skills_dir: Path to ``workdir/skills/``.
            embedder:   Optional ``TitanEmbedder`` instance for new embeddings.
                        If None, skills are inserted with a zero vector (vector
                        search won't work for them until they are re-embedded).
        """
        skills_path = Path(skills_dir)
        if not skills_path.exists():
            return

        # Phase (a): collect manifests synchronously
        manifests, orphan_paths = await asyncio.to_thread(
            self._sync_collect_manifests, skills_path
        )

        # Phase (b): embed new skills asynchronously.
        for entry in manifests:
            if entry["needs_embed"] and embedder is not None:
                try:
                    embed_input = _embed_input_for_skill(
                        entry["description"], entry["keywords"]
                    )
                    entry["embed_vec"] = await embedder.embed(embed_input, kind="skill")
                except Exception as exc:  # non-fatal; insert with zero vector
                    logger.warning(
                        "procedural.reconcile: embed failed for %s: %s",
                        entry["name"], exc,
                    )

        # Phase (c): apply DB writes synchronously
        await asyncio.to_thread(self._sync_apply_reconcile, manifests, orphan_paths)

    def _sync_collect_manifests(
        self, skills_dir: Path
    ) -> tuple[list[dict[str, Any]], list[tuple[str, str]]]:
        """Walk the skills directory and return manifest data + orphan list.

        Returns:
            manifests:    list of manifest dicts for new skills to ingest.
                          Each dict has keys: name, description, keywords,
                          artifact_path, artifact_type, needs_embed, embed_vec.
            orphan_paths: list of (artifact_path, skill_id) pairs no longer on disk.
        """
        conn, should_close = self._open_conn()
        try:
            existing_rows = conn.execute(
                "SELECT id, artifact_path FROM skills"
            ).fetchall()
            existing_by_path: dict[str, str] = {
                row["artifact_path"]: row["id"] for row in existing_rows
            }
            on_disk_paths: set[str] = set()
            manifests: list[dict[str, Any]] = []

            for skill_dir in skills_dir.iterdir():
                if not skill_dir.is_dir():
                    continue
                manifest_path = skill_dir / "manifest.json"
                if not manifest_path.exists():
                    continue

                try:
                    manifest_data: dict[str, Any] = json.loads(
                        manifest_path.read_text()
                    )
                except (json.JSONDecodeError, OSError) as exc:
                    logger.warning(
                        "procedural.reconcile: bad manifest %s: %s", manifest_path, exc
                    )
                    continue

                artifact_path = str(manifest_path)
                on_disk_paths.add(artifact_path)

                if artifact_path not in existing_by_path:
                    name: str = manifest_data.get("name", skill_dir.name)
                    description: str = manifest_data.get("description", "")
                    keywords: list[str] = manifest_data.get("trigger_keywords", [])
                    artifact_type: str = manifest_data.get("artifact_type", "js")
                    manifests.append(
                        {
                            "name": name,
                            "description": description,
                            "keywords": keywords,
                            "artifact_path": artifact_path,
                            "artifact_type": artifact_type,
                            "needs_embed": True,
                            "embed_vec": [0.0] * _EMBED_DIM,  # zero placeholder; replaced in phase (b)
                        }
                    )

            orphan_paths: list[tuple[str, str]] = [
                (ap, sid)
                for ap, sid in existing_by_path.items()
                if ap not in on_disk_paths
            ]
            return manifests, orphan_paths
        finally:
            if should_close:
                conn.close()

    def _sync_apply_reconcile(
        self,
        manifests: list[dict[str, Any]],
        orphan_paths: list[tuple[str, str]],
    ) -> None:
        """Write new skills and remove orphans in the DB."""
        import hashlib  # noqa: PLC0415

        conn, should_close = self._open_conn()
        try:
            for entry in manifests:
                skill_id = str(uuid.uuid4())
                now = _now_iso()
                embed_vec: list[float] = entry["embed_vec"]
                blob = _vec_to_blob(embed_vec)
                kw_json = json.dumps(entry["keywords"])
                rowid = (
                    int(hashlib.md5(skill_id.encode()).hexdigest(), 16) & 0x7FFFFFFF
                )

                with conn:
                    conn.execute(
                        "INSERT OR IGNORE INTO skills "
                        "(id, name, description, trigger_keywords, artifact_path, "
                        " artifact_type, success_count, failure_count, created_at, "
                        " last_used_at, embedding_model_id, fts_rowid) "
                        "VALUES (?, ?, ?, ?, ?, ?, 0, 0, ?, NULL, ?, ?)",
                        (
                            skill_id,
                            entry["name"],
                            entry["description"],
                            kw_json,
                            entry["artifact_path"],
                            entry["artifact_type"],
                            now,
                            self._model_id,
                            rowid,
                        ),
                    )
                    conn.execute(
                        "INSERT OR REPLACE INTO skill_vectors (skill_id, embedding) "
                        "VALUES (?, ?)",
                        (skill_id, blob),
                    )
                    conn.execute(
                        "INSERT OR REPLACE INTO skills_fts (rowid, description) "
                        "VALUES (?, ?)",
                        (rowid, entry["description"]),
                    )
                logger.info("procedural.reconcile: ingested skill %r", entry["name"])

            for artifact_path, skill_id in orphan_paths:
                with conn:
                    conn.execute("DELETE FROM skills WHERE id = ?", (skill_id,))
                    conn.execute(
                        "DELETE FROM skill_vectors WHERE skill_id = ?", (skill_id,)
                    )
                logger.info(
                    "procedural.reconcile: removed orphan skill id=%s path=%s",
                    skill_id,
                    artifact_path,
                )
        finally:
            if should_close:
                conn.close()
