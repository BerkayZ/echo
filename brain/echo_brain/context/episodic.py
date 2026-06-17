"""Episodic memory: conversation transcripts in SQLite.

Overview
--------
- Schema: conversations + turns tables.
- Continuous single conversation stream (no auto-split on idle gaps).
- 2-hour idle-gap detection: logged only.
- ``force_new_conversation()`` for explicit /new resets.
- Token-count: caller-supplied; pass None to store as 0.
- Summarization, sqlite-vec, and semantic/procedural stores are separate.

Async pattern
-------------
All sqlite3 calls are blocking. They are wrapped with ``asyncio.to_thread``
so the event loop is never blocked. A connection is opened per-task and
closed after the operation. See ``db.py`` for rationale.

DB path
-------
``~/Library/Application Support/Echo/memory/episodic.db``.
The path is configurable via the constructor to allow test isolation.

Schema versioning
-----------------
A ``schema_version`` table is maintained. The ``_migrate`` helper is
idempotent: safe to call on every open.
"""
from __future__ import annotations

import asyncio
import json
import logging
import sqlite3
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Literal

from pydantic import BaseModel

from echo_brain.context.db import open_db

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Domain error
# ---------------------------------------------------------------------------


class EpisodicError(Exception):
    """Raised when an episodic-memory operation fails."""


# ---------------------------------------------------------------------------
# Default DB path
# ---------------------------------------------------------------------------

_DEFAULT_DB_PATH = (
    Path.home()
    / "Library"
    / "Application Support"
    / "Echo"
    / "memory"
    / "episodic.db"
)

# How many hours of idle before we log a gap warning.
_IDLE_GAP_HOURS = 2

Role = Literal["user", "assistant", "tool"]

# ---------------------------------------------------------------------------
# Pydantic models
# ---------------------------------------------------------------------------


class Conversation(BaseModel):
    """A conversation record from the conversations table."""

    id: str
    started_at: datetime
    last_active_at: datetime
    summary: str | None = None
    summary_updated_at: datetime | None = None


class Turn(BaseModel):
    """A single turn record from the turns table."""

    id: str
    conversation_id: str
    role: Role
    content: str
    metadata: dict[str, Any]
    ts: datetime
    token_count: int


# ---------------------------------------------------------------------------
# Schema migration helpers (run inside to_thread)
# ---------------------------------------------------------------------------

_SCHEMA_VERSION = 1

_DDL = """\
CREATE TABLE IF NOT EXISTS schema_version (
    version INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS conversations (
    id              TEXT PRIMARY KEY,
    started_at      TIMESTAMP NOT NULL,
    last_active_at  TIMESTAMP NOT NULL,
    summary         TEXT,
    summary_updated_at TIMESTAMP
);

CREATE TABLE IF NOT EXISTS turns (
    id              TEXT PRIMARY KEY,
    conversation_id TEXT REFERENCES conversations(id),
    role            TEXT NOT NULL,
    content         TEXT NOT NULL,
    metadata        JSON NOT NULL DEFAULT '{}',
    ts              TIMESTAMP NOT NULL,
    token_count     INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS idx_turns_conversation_ts
    ON turns (conversation_id, ts);
"""


def _migrate(conn: sqlite3.Connection) -> None:
    """Apply schema v1. Idempotent: safe to call on every open."""
    with conn:
        conn.executescript(_DDL)

        row = conn.execute("SELECT version FROM schema_version").fetchone()
        if row is None:
            conn.execute(
                "INSERT INTO schema_version (version) VALUES (?)", (_SCHEMA_VERSION,)
            )
        # Future migrations: elif row["version"] < 2: ...


# ---------------------------------------------------------------------------
# Synchronous DB helpers (called inside asyncio.to_thread)
# ---------------------------------------------------------------------------

def _now_iso() -> str:
    return datetime.now(tz=timezone.utc).isoformat()


def _parse_dt(value: str) -> datetime:
    # SQLite stores ISO-8601; we always write UTC strings.
    dt = datetime.fromisoformat(value)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt


def _row_to_turn(row: sqlite3.Row) -> Turn:
    raw_meta = row["metadata"]
    meta: dict[str, Any] = json.loads(raw_meta) if raw_meta else {}
    return Turn(
        id=row["id"],
        conversation_id=row["conversation_id"],
        role=row["role"],
        content=row["content"],
        metadata=meta,
        ts=_parse_dt(row["ts"]),
        token_count=row["token_count"],
    )


# ---------------------------------------------------------------------------
# EpisodicStore
# ---------------------------------------------------------------------------


class EpisodicStore:
    """Manages episodic (conversation) memory in SQLite.

    Usage::

        store = EpisodicStore()           # default path
        store = EpisodicStore(path=...)   # test override

        conv_id = await store.ensure_open_conversation()
        turn_id = await store.append_turn(
            role="user",
            content="hello",
            metadata={},
            token_count=None,   # None stores as 0
        )
        turns = await store.last_n_turns(n=5)   # oldest-first

        # Hard reset (e.g. /new command)
        new_conv_id = await store.force_new_conversation()
    """

    def __init__(self, path: str | Path | None = None) -> None:
        raw = path if path is not None else _DEFAULT_DB_PATH
        self._path: Path = Path(str(raw))
        self._active_conversation_id: str | None = None
        # For :memory: databases, keep a single shared connection to ensure
        # all operations see the same database (each new connection() to ":memory:"
        # creates a fresh empty database).
        self._memory_conn: sqlite3.Connection | None = None

    @property
    def db_path(self) -> Path:
        """Expose the database path (used by tests and monitoring)."""
        return self._path

    def _is_memory(self) -> bool:
        return str(self.db_path) == ":memory:"

    # ------------------------------------------------------------------
    # Initialisation (idempotent)
    # ------------------------------------------------------------------

    async def initialise(self) -> None:
        """Create the DB directory + apply schema migrations.

        Safe to call multiple times.  Called automatically by
        ``ensure_open_conversation`` if not called explicitly.
        """
        await asyncio.to_thread(self._sync_initialise)

    def _open_conn(self) -> tuple[sqlite3.Connection, bool]:
        """Return (connection, should_close).

        For :memory: databases the shared connection is returned and must NOT
        be closed by the caller (it lives for the lifetime of the store).
        For file-based databases a new connection is opened each time and the
        caller is responsible for closing it.
        """
        if self._is_memory():
            if self._memory_conn is None:
                self._memory_conn = open_db(":memory:")
            return self._memory_conn, False
        return open_db(self.db_path), True

    def _sync_initialise(self) -> None:
        if not self._is_memory():
            self._path.parent.mkdir(parents=True, exist_ok=True)
        conn, should_close = self._open_conn()
        try:
            _migrate(conn)
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # ensure_open_conversation
    # ------------------------------------------------------------------

    async def ensure_open_conversation(self) -> str:
        """Return the active conversation id, creating one if needed.

        A new conversation is created only when none exists (first run) or
        after an explicit ``force_new_conversation()`` call.

        If the last turn's ``ts`` is more than 2 hours ago, a WARNING is
        logged but the conversation is NOT split.
        """
        if self._active_conversation_id is not None:
            return self._active_conversation_id

        # No in-memory state - query DB to find the most recently active conv.
        await self.initialise()
        result: str | None = await asyncio.to_thread(
            self._sync_find_or_create_conversation
        )
        # _sync_find_or_create_conversation always returns a str
        assert result is not None
        self._active_conversation_id = result
        return result

    def _sync_find_or_create_conversation(self) -> str:
        import uuid as _uuid

        conn, should_close = self._open_conn()
        try:
            # Find the most recently active conversation.
            row = conn.execute(
                "SELECT id, last_active_at FROM conversations "
                "ORDER BY last_active_at DESC LIMIT 1"
            ).fetchone()

            if row is not None:
                conv_id: str = row["id"]
                last_active_str: str = row["last_active_at"]
                last_active = _parse_dt(last_active_str)
                now = datetime.now(tz=timezone.utc)
                gap_hours = (now - last_active).total_seconds() / 3600
                if gap_hours > _IDLE_GAP_HOURS:
                    logger.warning(
                        "Idle gap of %.1f hours detected in conversation %s "
                        "(no auto-split; use force_new_conversation() for /new).",
                        gap_hours,
                        conv_id,
                    )
                return conv_id

            # First run - create the initial conversation.
            conv_id = str(_uuid.uuid4())
            now_iso = _now_iso()
            with conn:
                conn.execute(
                    "INSERT INTO conversations (id, started_at, last_active_at) "
                    "VALUES (?, ?, ?)",
                    (conv_id, now_iso, now_iso),
                )
            logger.info("Created initial conversation %s.", conv_id)
            return conv_id
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # force_new_conversation
    # ------------------------------------------------------------------

    async def force_new_conversation(self) -> str:
        """Close the current conversation and start a fresh one.

        Corresponds to the user's /new command.

        Returns:
            The id of the newly created conversation.
        """
        await self.initialise()
        new_id: str = await asyncio.to_thread(self._sync_create_conversation)
        self._active_conversation_id = new_id
        logger.info("force_new_conversation: new conversation %s.", new_id)
        return new_id

    def _sync_create_conversation(self) -> str:
        import uuid as _uuid

        conn, should_close = self._open_conn()
        try:
            conv_id = str(_uuid.uuid4())
            now_iso = _now_iso()
            with conn:
                conn.execute(
                    "INSERT INTO conversations (id, started_at, last_active_at) "
                    "VALUES (?, ?, ?)",
                    (conv_id, now_iso, now_iso),
                )
            return conv_id
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # append_turn
    # ------------------------------------------------------------------

    async def append_turn(
        self,
        role: Role,
        content: str,
        metadata: dict[str, Any] | None = None,
        token_count: int | None = None,
    ) -> str:
        """Append a turn to the active conversation.

        Args:
            role: ``"user"``, ``"assistant"``, or ``"tool"``.
                  Tool turns should carry tool name + args summary +
                  result summary in *metadata*.
            content: Full text content of the turn.
            metadata: Arbitrary JSON-serialisable dict. Defaults to ``{}``.
            token_count: Bedrock-reported token count. Pass ``None`` when
                         not yet available (stored as 0).

        Returns:
            The UUID of the newly inserted turn.
        """
        conv_id = await self.ensure_open_conversation()
        meta = metadata or {}
        tokens = token_count if token_count is not None else 0

        turn_id: str = await asyncio.to_thread(
            self._sync_append_turn, conv_id, role, content, meta, tokens
        )
        return turn_id

    def _sync_append_turn(
        self,
        conv_id: str,
        role: str,
        content: str,
        metadata: dict[str, Any],
        token_count: int,
    ) -> str:
        import uuid as _uuid

        conn, should_close = self._open_conn()
        try:
            turn_id = str(_uuid.uuid4())
            now_iso = _now_iso()
            with conn:
                conn.execute(
                    "INSERT INTO turns "
                    "(id, conversation_id, role, content, metadata, ts, token_count) "
                    "VALUES (?, ?, ?, ?, ?, ?, ?)",
                    (
                        turn_id,
                        conv_id,
                        role,
                        content,
                        json.dumps(metadata),
                        now_iso,
                        token_count,
                    ),
                )
                conn.execute(
                    "UPDATE conversations SET last_active_at = ? WHERE id = ?",
                    (now_iso, conv_id),
                )
            return turn_id
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # last_n_turns
    # ------------------------------------------------------------------

    async def last_n_turns(self, n: int = 5) -> list[Turn]:
        """Return the most-recent *n* turns from the active conversation.

        Returns:
            A list of :class:`Turn` objects ordered **oldest-first** (the
            order the LLM context expects).  Returns fewer than *n* rows
            if the conversation has fewer turns.
        """
        conv_id = await self.ensure_open_conversation()
        turns: list[Turn] = await asyncio.to_thread(
            self._sync_last_n_turns, conv_id, n
        )
        return turns

    def _sync_last_n_turns(self, conv_id: str, n: int) -> list[Turn]:
        conn, should_close = self._open_conn()
        try:
            # Fetch the N most-recent rows (DESC), then reverse to oldest-first.
            rows = conn.execute(
                "SELECT * FROM turns "
                "WHERE conversation_id = ? "
                "ORDER BY ts DESC LIMIT ?",
                (conv_id, n),
            ).fetchall()
            return [_row_to_turn(r) for r in reversed(rows)]
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # Summarizer helpers
    # ------------------------------------------------------------------

    async def unsummarized_token_count(self, conversation_id: str) -> int:
        """Return the total token_count of turns since the last summary.

        If ``summary_updated_at`` is NULL (never summarized), returns the
        sum over all turns. Treats token_count=0 as unknown.
        """
        return await asyncio.to_thread(
            self._sync_unsummarized_token_count, conversation_id
        )

    def _sync_unsummarized_token_count(self, conv_id: str) -> int:
        conn, should_close = self._open_conn()
        try:
            # Get summary_updated_at for this conversation
            conv_row = conn.execute(
                "SELECT summary_updated_at FROM conversations WHERE id = ?",
                (conv_id,),
            ).fetchone()
            if conv_row is None:
                return 0

            summary_updated_at: str | None = conv_row["summary_updated_at"]

            if summary_updated_at is None:
                # Never summarized - count all turns
                row = conn.execute(
                    "SELECT COALESCE(SUM(token_count), 0) as total FROM turns "
                    "WHERE conversation_id = ?",
                    (conv_id,),
                ).fetchone()
            else:
                row = conn.execute(
                    "SELECT COALESCE(SUM(token_count), 0) as total FROM turns "
                    "WHERE conversation_id = ? AND ts > ?",
                    (conv_id, summary_updated_at),
                ).fetchone()

            return int(row["total"]) if row else 0
        finally:
            if should_close:
                conn.close()

    async def turns_since_summary(self, conversation_id: str) -> int:
        """Return the number of turns since the last summary.

        If never summarized, returns the total turn count for the conversation.
        """
        return await asyncio.to_thread(
            self._sync_turns_since_summary, conversation_id
        )

    def _sync_turns_since_summary(self, conv_id: str) -> int:
        conn, should_close = self._open_conn()
        try:
            conv_row = conn.execute(
                "SELECT summary_updated_at FROM conversations WHERE id = ?",
                (conv_id,),
            ).fetchone()
            if conv_row is None:
                return 0

            summary_updated_at: str | None = conv_row["summary_updated_at"]

            if summary_updated_at is None:
                row = conn.execute(
                    "SELECT COUNT(*) as n FROM turns WHERE conversation_id = ?",
                    (conv_id,),
                ).fetchone()
            else:
                row = conn.execute(
                    "SELECT COUNT(*) as n FROM turns "
                    "WHERE conversation_id = ? AND ts > ?",
                    (conv_id, summary_updated_at),
                ).fetchone()

            return int(row["n"]) if row else 0
        finally:
            if should_close:
                conn.close()

    async def last_active_at(self, conversation_id: str) -> datetime | None:
        """Return the last_active_at timestamp for *conversation_id*, or None."""
        return await asyncio.to_thread(
            self._sync_last_active_at, conversation_id
        )

    def _sync_last_active_at(self, conv_id: str) -> datetime | None:
        conn, should_close = self._open_conn()
        try:
            row = conn.execute(
                "SELECT last_active_at FROM conversations WHERE id = ?",
                (conv_id,),
            ).fetchone()
            if row is None or row["last_active_at"] is None:
                return None
            return _parse_dt(row["last_active_at"])
        finally:
            if should_close:
                conn.close()

    async def set_summary(
        self,
        conversation_id: str,
        summary: str,
        now: datetime | None = None,
    ) -> None:
        """Write a rolling summary for *conversation_id*.

        Updates ``conversations.summary`` and ``summary_updated_at``.
        """
        ts = now or datetime.now(tz=timezone.utc)
        await asyncio.to_thread(self._sync_set_summary, conversation_id, summary, ts)

    def _sync_set_summary(
        self,
        conv_id: str,
        summary: str,
        ts: datetime,
    ) -> None:
        conn, should_close = self._open_conn()
        try:
            with conn:
                conn.execute(
                    "UPDATE conversations SET summary = ?, summary_updated_at = ? "
                    "WHERE id = ?",
                    (summary, ts.isoformat(), conv_id),
                )
        finally:
            if should_close:
                conn.close()

    async def get_summary(self, conversation_id: str) -> str | None:
        """Return the current summary for *conversation_id*, or None."""
        return await asyncio.to_thread(self._sync_get_summary, conversation_id)

    def _sync_get_summary(self, conv_id: str) -> str | None:
        conn, should_close = self._open_conn()
        try:
            row = conn.execute(
                "SELECT summary FROM conversations WHERE id = ?",
                (conv_id,),
            ).fetchone()
            return row["summary"] if row else None
        finally:
            if should_close:
                conn.close()

    # ------------------------------------------------------------------
    # Conversation browsing RPCs
    # ------------------------------------------------------------------

    async def list_conversations(
        self, limit: int = 20, offset: int = 0
    ) -> list[dict[str, Any]]:
        """Return a paginated list of conversations ordered by last_active_at DESC.

        Each item in the returned list is a dict with keys:
            id, started_at, last_active_at, title

        The ``title`` field is derived as follows:
        1. If ``summary`` is non-null and non-empty: first 60 chars of summary.
        2. Otherwise: first user-message text truncated to 60 chars (ellipsis appended).
        3. Otherwise: "New conversation".

        Uses two queries per row (summary fallback); acceptable at small page sizes.
        """
        return await asyncio.to_thread(self._sync_list_conversations, limit, offset)

    def _sync_list_conversations(
        self, limit: int, offset: int
    ) -> list[dict[str, Any]]:
        conn, should_close = self._open_conn()
        try:
            rows = conn.execute(
                "SELECT id, started_at, last_active_at, summary "
                "FROM conversations "
                "ORDER BY last_active_at DESC "
                "LIMIT ? OFFSET ?",
                (limit, offset),
            ).fetchall()

            result: list[dict[str, Any]] = []
            for row in rows:
                conv_id: str = row["id"]
                summary_raw: str | None = row["summary"]

                title: str
                if summary_raw and summary_raw.strip():
                    raw = summary_raw.strip()
                    title = raw[:60] + ("..." if len(raw) > 60 else "")
                else:
                    # Fetch first user-message
                    msg_row = conn.execute(
                        "SELECT content FROM turns "
                        "WHERE conversation_id = ? AND role = 'user' "
                        "ORDER BY ts ASC LIMIT 1",
                        (conv_id,),
                    ).fetchone()
                    if msg_row is not None:
                        content: str = msg_row["content"]
                        title = content[:60] + ("..." if len(content) > 60 else "")
                    else:
                        title = "New conversation"

                result.append({
                    "id": conv_id,
                    "started_at": row["started_at"],
                    "last_active_at": row["last_active_at"],
                    "title": title,
                })
            return result
        finally:
            if should_close:
                conn.close()

    async def load_conversation(self, conversation_id: str) -> list[dict[str, Any]]:
        """Return all turns for *conversation_id* ordered by ts ASC.

        Caps at 500 most-recent turns. Sets the active conversation to
        *conversation_id* as a side effect.

        Raises:
            EpisodicError: if *conversation_id* does not exist in the DB.

        Returns:
            A list of dicts with keys: id, role, content, ts, metadata.
        """
        exists, turns = await asyncio.to_thread(
            self._sync_load_conversation, conversation_id
        )
        if not exists:
            raise EpisodicError(f"conversation not found: {conversation_id}")
        self._active_conversation_id = conversation_id
        return turns

    _LOAD_TURN_CAP = 500

    def _sync_load_conversation(
        self, conversation_id: str
    ) -> tuple[bool, list[dict[str, Any]]]:
        conn, should_close = self._open_conn()
        try:
            # Validate existence
            exists_row = conn.execute(
                "SELECT 1 FROM conversations WHERE id = ?", (conversation_id,)
            ).fetchone()
            if exists_row is None:
                return False, []

            # Count total turns to detect truncation
            count_row = conn.execute(
                "SELECT COUNT(*) AS n FROM turns WHERE conversation_id = ?",
                (conversation_id,),
            ).fetchone()
            total: int = int(count_row["n"]) if count_row else 0
            truncated = total > self._LOAD_TURN_CAP

            # Fetch most-recent cap turns (DESC), then reverse for ASC order
            rows = conn.execute(
                "SELECT id, role, content, ts, metadata "
                "FROM turns "
                "WHERE conversation_id = ? "
                "ORDER BY ts DESC LIMIT ?",
                (conversation_id, self._LOAD_TURN_CAP),
            ).fetchall()

            turns: list[dict[str, Any]] = []
            for r in reversed(rows):
                raw_meta = r["metadata"]
                meta: dict[str, Any] = json.loads(raw_meta) if raw_meta else {}
                turns.append({
                    "id": r["id"],
                    "role": r["role"],
                    "content": r["content"],
                    "ts": r["ts"],
                    "metadata": meta,
                })

            return True, turns
        finally:
            if should_close:
                conn.close()

    async def set_active_conversation(self, conversation_id: str) -> None:
        """Switch the active conversation to *conversation_id*.

        Validates that the conversation exists.

        Raises:
            EpisodicError: if *conversation_id* does not exist.
        """
        exists = await asyncio.to_thread(
            self._sync_conversation_exists, conversation_id
        )
        if not exists:
            raise EpisodicError(f"conversation not found: {conversation_id}")
        self._active_conversation_id = conversation_id
        logger.info("set_active_conversation: switched to %s", conversation_id)

    def _sync_conversation_exists(self, conversation_id: str) -> bool:
        conn, should_close = self._open_conn()
        try:
            row = conn.execute(
                "SELECT 1 FROM conversations WHERE id = ?", (conversation_id,)
            ).fetchone()
            return row is not None
        finally:
            if should_close:
                conn.close()

    async def turns_since_summary_list(
        self, conversation_id: str, max_turns: int = 200
    ) -> list[Turn]:
        """Return all unsummarized turns (for summarizer prompt assembly)."""
        return await asyncio.to_thread(
            self._sync_turns_since_summary_list, conversation_id, max_turns
        )

    def _sync_turns_since_summary_list(
        self, conv_id: str, max_turns: int
    ) -> list[Turn]:
        conn, should_close = self._open_conn()
        try:
            conv_row = conn.execute(
                "SELECT summary_updated_at FROM conversations WHERE id = ?",
                (conv_id,),
            ).fetchone()
            if conv_row is None:
                return []

            summary_updated_at: str | None = conv_row["summary_updated_at"]

            if summary_updated_at is None:
                rows = conn.execute(
                    "SELECT * FROM turns WHERE conversation_id = ? "
                    "ORDER BY ts ASC LIMIT ?",
                    (conv_id, max_turns),
                ).fetchall()
            else:
                rows = conn.execute(
                    "SELECT * FROM turns WHERE conversation_id = ? AND ts > ? "
                    "ORDER BY ts ASC LIMIT ?",
                    (conv_id, summary_updated_at, max_turns),
                ).fetchall()

            return [_row_to_turn(r) for r in rows]
        finally:
            if should_close:
                conn.close()
