"""Tests for echo_brain.context.episodic.

Coverage:
- Schema creation is idempotent (call initialise() twice, no error).
- ensure_open_conversation() creates on first call, returns same id on second.
- append_turn() writes a row; last_n_turns() returns it in correct (oldest-first) order.
- 2-hour idle gap is logged but does NOT auto-split.
- force_new_conversation() flips the active conversation id.
- Foreign-key constraint: turn insertion rejected if conversation_id doesn't exist.
- last_n_turns() returns at most n rows, oldest-first.
- role="tool" turns round-trip with metadata intact.
- token_count=None stored as 0.
Conversation persistence additions:
- list_conversations orders by last_active_at DESC.
- list_conversations derives title from summary.
- list_conversations derives title from first user-message.
- list_conversations falls back to "New conversation".
- load_conversation returns turns in ascending ts order.
- load_conversation caps at 500 most-recent turns.
- load_conversation raises EpisodicError for unknown conversation_id.
- set_active_conversation switches active and validates existence.
"""
from __future__ import annotations

import asyncio
import logging
import sqlite3
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest

import time

from echo_brain.context.episodic import EpisodicStore, EpisodicError, Turn


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _store(tmp_path: Path) -> EpisodicStore:
    return EpisodicStore(path=tmp_path / "episodic.db")


# ---------------------------------------------------------------------------
# Schema creation idempotency
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_initialise_idempotent(tmp_path: Path) -> None:
    store = _store(tmp_path)
    await store.initialise()
    await store.initialise()  # second call must not raise


@pytest.mark.asyncio
async def test_schema_version_written(tmp_path: Path) -> None:
    store = _store(tmp_path)
    await store.initialise()

    import sqlite3 as _sqlite3
    conn = _sqlite3.connect(str(tmp_path / "episodic.db"))
    row = conn.execute("SELECT version FROM schema_version").fetchone()
    conn.close()
    assert row is not None
    assert row[0] == 1


# ---------------------------------------------------------------------------
# ensure_open_conversation
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_ensure_open_conversation_creates_on_first_call(tmp_path: Path) -> None:
    store = _store(tmp_path)
    conv_id = await store.ensure_open_conversation()
    assert isinstance(conv_id, str)
    assert len(conv_id) == 36  # UUID format


@pytest.mark.asyncio
async def test_ensure_open_conversation_same_id_on_second_call(tmp_path: Path) -> None:
    store = _store(tmp_path)
    id1 = await store.ensure_open_conversation()
    id2 = await store.ensure_open_conversation()
    assert id1 == id2


@pytest.mark.asyncio
async def test_ensure_open_conversation_persists_across_instances(
    tmp_path: Path,
) -> None:
    """A fresh EpisodicStore instance pointing at the same DB returns the same conv id."""
    store1 = _store(tmp_path)
    id1 = await store1.ensure_open_conversation()

    store2 = _store(tmp_path)
    id2 = await store2.ensure_open_conversation()

    assert id1 == id2


# ---------------------------------------------------------------------------
# append_turn + last_n_turns
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_append_turn_and_last_n_turns_basic(tmp_path: Path) -> None:
    store = _store(tmp_path)
    await store.ensure_open_conversation()

    t1 = await store.append_turn("user", "hello", {}, 10)
    t2 = await store.append_turn("assistant", "world", {}, 20)

    turns = await store.last_n_turns(5)
    assert len(turns) == 2
    assert turns[0].id == t1
    assert turns[1].id == t2
    assert turns[0].role == "user"
    assert turns[1].role == "assistant"


@pytest.mark.asyncio
async def test_last_n_turns_oldest_first(tmp_path: Path) -> None:
    """Turns must be returned oldest-first (LLM context order)."""
    store = _store(tmp_path)
    ids: list[str] = []
    for i in range(5):
        tid = await store.append_turn("user", f"msg {i}", {}, None)
        ids.append(tid)

    turns = await store.last_n_turns(5)
    assert [t.id for t in turns] == ids


@pytest.mark.asyncio
async def test_last_n_turns_limits_result(tmp_path: Path) -> None:
    store = _store(tmp_path)
    for i in range(10):
        await store.append_turn("user", f"msg {i}", {}, None)

    turns = await store.last_n_turns(3)
    assert len(turns) == 3
    # Must be the 3 most-recent, oldest-first
    assert turns[0].content == "msg 7"
    assert turns[2].content == "msg 9"


@pytest.mark.asyncio
async def test_append_turn_returns_uuid(tmp_path: Path) -> None:
    store = _store(tmp_path)
    tid = await store.append_turn("user", "hi", {})
    assert len(tid) == 36


@pytest.mark.asyncio
async def test_token_count_none_stored_as_zero(tmp_path: Path) -> None:
    store = _store(tmp_path)
    await store.append_turn("user", "hi", {}, token_count=None)
    turns = await store.last_n_turns(1)
    assert turns[0].token_count == 0


@pytest.mark.asyncio
async def test_tool_turn_metadata_round_trip(tmp_path: Path) -> None:
    meta = {"tool": "screen.capture", "args": {"display_id": 1}, "result": "ok"}
    store = _store(tmp_path)
    await store.append_turn("tool", "<result>", meta, 5)
    turns = await store.last_n_turns(1)
    assert turns[0].role == "tool"
    assert turns[0].metadata == meta


# ---------------------------------------------------------------------------
# 2-hour idle gap: logged but no auto-split
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_idle_gap_logged_but_no_auto_split(
    tmp_path: Path, caplog: pytest.LogCaptureFixture
) -> None:
    """An idle gap >2h must emit a WARNING but not start a new conversation."""
    store = _store(tmp_path)
    conv_id = await store.ensure_open_conversation()

    # Backdating last_active_at to 3h ago simulates a long idle.
    import sqlite3 as _sqlite3

    three_hours_ago = (
        datetime.now(tz=timezone.utc) - timedelta(hours=3)
    ).isoformat()
    conn = _sqlite3.connect(str(tmp_path / "episodic.db"))
    conn.execute(
        "UPDATE conversations SET last_active_at = ?",
        (three_hours_ago,),
    )
    conn.commit()
    conn.close()

    # Create a fresh store (no in-memory cache) so it re-reads from DB.
    store2 = _store(tmp_path)
    with caplog.at_level(logging.WARNING, logger="echo_brain.context.episodic"):
        returned_id = await store2.ensure_open_conversation()

    # Same conversation; no split.
    assert returned_id == conv_id
    assert any("Idle gap" in r.message for r in caplog.records)


# ---------------------------------------------------------------------------
# force_new_conversation
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_force_new_conversation_flips_active_id(tmp_path: Path) -> None:
    store = _store(tmp_path)
    id1 = await store.ensure_open_conversation()
    id2 = await store.force_new_conversation()
    assert id2 != id1

    # Subsequent calls return the new id.
    id3 = await store.ensure_open_conversation()
    assert id3 == id2


@pytest.mark.asyncio
async def test_force_new_conversation_old_turns_not_visible(tmp_path: Path) -> None:
    store = _store(tmp_path)
    await store.append_turn("user", "old message", {})
    await store.force_new_conversation()

    turns = await store.last_n_turns(10)
    assert turns == []


# ---------------------------------------------------------------------------
# Foreign-key constraint
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_foreign_key_constraint_rejects_bad_conversation_id(
    tmp_path: Path,
) -> None:
    """Inserting a turn with a non-existent conversation_id must fail."""
    store = _store(tmp_path)
    await store.initialise()

    import sqlite3 as _sqlite3

    db_path = str(tmp_path / "episodic.db")
    conn = _sqlite3.connect(db_path)
    conn.execute("PRAGMA foreign_keys=ON")

    with pytest.raises(_sqlite3.IntegrityError):
        conn.execute(
            "INSERT INTO turns "
            "(id, conversation_id, role, content, metadata, ts, token_count) "
            "VALUES (?, ?, ?, ?, ?, ?, ?)",
            (
                "bad-turn-id",
                "nonexistent-conv-id",
                "user",
                "hello",
                "{}",
                datetime.now(tz=timezone.utc).isoformat(),
                0,
            ),
        )
        conn.commit()

    conn.close()


# ---------------------------------------------------------------------------
# list_conversations
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_list_conversations_orders_by_last_active_desc(tmp_path: Path) -> None:
    """list_conversations returns rows newest-first by last_active_at."""
    store = _store(tmp_path)
    # Create two conversations; the second will have a newer last_active_at
    id1 = await store.force_new_conversation()
    await store.append_turn("user", "first conv msg", {})
    # Small sleep to ensure distinct timestamps
    await asyncio.sleep(0.01)
    id2 = await store.force_new_conversation()
    await store.append_turn("user", "second conv msg", {})

    rows = await store.list_conversations(limit=10, offset=0)
    assert len(rows) == 2
    # Most recently active first
    assert rows[0]["id"] == id2
    assert rows[1]["id"] == id1


@pytest.mark.asyncio
async def test_list_conversations_derived_title_from_summary(tmp_path: Path) -> None:
    """When summary is set, title = first 60 chars of summary."""
    store = _store(tmp_path)
    conv_id = await store.ensure_open_conversation()
    summary_text = "A" * 80  # longer than 60
    await store.set_summary(conv_id, summary_text)

    rows = await store.list_conversations()
    assert len(rows) == 1
    assert rows[0]["title"] == "A" * 60 + "..."


@pytest.mark.asyncio
async def test_list_conversations_derived_title_from_summary_short(tmp_path: Path) -> None:
    """When summary is <= 60 chars, title = summary with no ellipsis."""
    store = _store(tmp_path)
    conv_id = await store.ensure_open_conversation()
    short_summary = "Short summary"
    await store.set_summary(conv_id, short_summary)

    rows = await store.list_conversations()
    assert rows[0]["title"] == short_summary


@pytest.mark.asyncio
async def test_list_conversations_derived_title_from_first_user_message(
    tmp_path: Path,
) -> None:
    """When no summary, title = first user-message truncated to 60 chars."""
    store = _store(tmp_path)
    await store.ensure_open_conversation()
    long_msg = "B" * 80
    await store.append_turn("user", long_msg, {})

    rows = await store.list_conversations()
    assert rows[0]["title"] == "B" * 60 + "..."


@pytest.mark.asyncio
async def test_list_conversations_derived_title_from_first_user_message_short(
    tmp_path: Path,
) -> None:
    """Short first user-message is used as title without ellipsis."""
    store = _store(tmp_path)
    await store.ensure_open_conversation()
    short_msg = "Hello there"
    await store.append_turn("user", short_msg, {})

    rows = await store.list_conversations()
    assert rows[0]["title"] == short_msg


@pytest.mark.asyncio
async def test_list_conversations_derived_title_new_conversation_fallback(
    tmp_path: Path,
) -> None:
    """When no summary and no turns, title = 'New conversation'."""
    store = _store(tmp_path)
    await store.ensure_open_conversation()  # no turns added

    rows = await store.list_conversations()
    assert len(rows) == 1
    assert rows[0]["title"] == "New conversation"


@pytest.mark.asyncio
async def test_list_conversations_pagination(tmp_path: Path) -> None:
    """offset and limit work correctly."""
    store = _store(tmp_path)
    for _ in range(5):
        await store.force_new_conversation()
        await asyncio.sleep(0.005)

    page1 = await store.list_conversations(limit=3, offset=0)
    page2 = await store.list_conversations(limit=3, offset=3)
    assert len(page1) == 3
    assert len(page2) == 2
    # No overlap
    ids_p1 = {r["id"] for r in page1}
    ids_p2 = {r["id"] for r in page2}
    assert ids_p1.isdisjoint(ids_p2)


# ---------------------------------------------------------------------------
# load_conversation
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_load_conversation_returns_turns_in_order(tmp_path: Path) -> None:
    """load_conversation returns turns ordered by ts ASC."""
    store = _store(tmp_path)
    conv_id = await store.ensure_open_conversation()
    ids = []
    for i in range(5):
        tid = await store.append_turn("user", f"msg {i}", {})
        ids.append(tid)

    turns = await store.load_conversation(conv_id)
    assert [t["id"] for t in turns] == ids
    assert [t["content"] for t in turns] == [f"msg {i}" for i in range(5)]


@pytest.mark.asyncio
async def test_load_conversation_sets_active(tmp_path: Path) -> None:
    """load_conversation sets the active conversation as a side effect."""
    store = _store(tmp_path)
    id1 = await store.ensure_open_conversation()
    await store.append_turn("user", "first", {})
    id2 = await store.force_new_conversation()
    await store.append_turn("user", "second", {})

    # Switch back to id1
    await store.load_conversation(id1)
    assert store._active_conversation_id == id1

    # New turns go into id1
    await store.append_turn("user", "back to first", {})
    active = await store.ensure_open_conversation()
    assert active == id1


@pytest.mark.asyncio
async def test_load_conversation_cap_at_500(tmp_path: Path) -> None:
    """load_conversation returns at most 500 turns."""
    store = _store(tmp_path)
    conv_id = await store.ensure_open_conversation()

    # Insert 502 turns directly via SQL to avoid slow per-call overhead
    import sqlite3 as _sqlite3
    import uuid as _uuid

    db_path = str(tmp_path / "episodic.db")
    conn = _sqlite3.connect(db_path)
    now_base = datetime.now(tz=timezone.utc)
    rows_to_insert = [
        (
            str(_uuid.uuid4()),
            conv_id,
            "user",
            f"msg {i}",
            "{}",
            (now_base + timedelta(seconds=i)).isoformat(),
            0,
        )
        for i in range(502)
    ]
    conn.executemany(
        "INSERT INTO turns (id, conversation_id, role, content, metadata, ts, token_count) "
        "VALUES (?, ?, ?, ?, ?, ?, ?)",
        rows_to_insert,
    )
    conn.commit()
    conn.close()

    turns = await store.load_conversation(conv_id)
    assert len(turns) == 500
    # The 500 returned should be the most-recent ones
    assert turns[0]["content"] == "msg 2"
    assert turns[-1]["content"] == "msg 501"


@pytest.mark.asyncio
async def test_load_conversation_unknown_id_raises(tmp_path: Path) -> None:
    """load_conversation raises EpisodicError for non-existent conversation_id."""
    store = _store(tmp_path)
    await store.initialise()

    with pytest.raises(EpisodicError, match="conversation not found"):
        await store.load_conversation("no-such-id")


# ---------------------------------------------------------------------------
# set_active_conversation
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_set_active_conversation_persists(tmp_path: Path) -> None:
    """set_active_conversation switches active and subsequent appends go there."""
    store = _store(tmp_path)
    id1 = await store.ensure_open_conversation()
    id2 = await store.force_new_conversation()

    await store.set_active_conversation(id1)
    assert store._active_conversation_id == id1

    # Subsequent append goes to id1
    await store.append_turn("user", "check", {})
    turns_1 = await store.last_n_turns(10)
    assert any(t.content == "check" for t in turns_1)


@pytest.mark.asyncio
async def test_set_active_conversation_unknown_raises(tmp_path: Path) -> None:
    """set_active_conversation raises EpisodicError for non-existent id."""
    store = _store(tmp_path)
    await store.initialise()

    with pytest.raises(EpisodicError, match="conversation not found"):
        await store.set_active_conversation("does-not-exist")
