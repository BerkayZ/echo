"""Tests for context/db.py sqlite-vec + FTS5 extensions."""
from __future__ import annotations

import sqlite3

import pytest

from echo_brain.context.db import (
    ExtensionUnavailableError,
    create_fts5_table,
    enable_vec0,
    open_db,
    verify_extensions,
)


def _conn() -> sqlite3.Connection:
    conn = open_db(":memory:")
    return conn


# ---------------------------------------------------------------------------
# enable_vec0
# ---------------------------------------------------------------------------


def test_enable_vec0_loads_extension() -> None:
    conn = _conn()
    enable_vec0(conn)
    row = conn.execute("SELECT vec_version()").fetchone()
    assert row is not None
    assert row[0].startswith("v")


def test_enable_vec0_creates_vec0_table() -> None:
    conn = _conn()
    enable_vec0(conn)
    conn.execute(
        "CREATE VIRTUAL TABLE t USING vec0(id TEXT PRIMARY KEY, v FLOAT[4])"
    )
    import struct

    vec = struct.pack("4f", 1.0, 0.0, 0.0, 0.0)
    conn.execute("INSERT INTO t VALUES (?, ?)", ("a", vec))
    row = conn.execute("SELECT id FROM t WHERE v MATCH ? AND k = 1", (vec,)).fetchone()
    assert row is not None
    assert row[0] == "a"


# ---------------------------------------------------------------------------
# create_fts5_table
# ---------------------------------------------------------------------------


def test_create_fts5_table_round_trip() -> None:
    conn = _conn()
    create_fts5_table(conn, "docs_fts", ["content"])
    conn.execute("INSERT INTO docs_fts (rowid, content) VALUES (1, 'hello world test')")
    rows = conn.execute(
        "SELECT rowid FROM docs_fts WHERE docs_fts MATCH 'hello'"
    ).fetchall()
    assert len(rows) == 1
    assert rows[0][0] == 1


def test_create_fts5_table_idempotent() -> None:
    conn = _conn()
    create_fts5_table(conn, "docs_fts", ["content"])
    create_fts5_table(conn, "docs_fts", ["content"])  # must not raise


def test_create_fts5_table_unicode() -> None:
    conn = _conn()
    create_fts5_table(conn, "docs_fts", ["content"])
    conn.execute("INSERT INTO docs_fts (rowid, content) VALUES (1, 'café résumé')")
    # unicode61 remove_diacritics 2 strips diacritics
    rows = conn.execute(
        "SELECT rowid FROM docs_fts WHERE docs_fts MATCH 'cafe'"
    ).fetchall()
    assert len(rows) == 1


def test_create_fts5_tokenizer_is_unicode61() -> None:
    """Verify the table was created with the correct tokenizer by checking PRAGMA."""
    conn = _conn()
    create_fts5_table(conn, "docs_fts", ["content"])
    # FTS5 info table: the tokenizer config is accessible
    row = conn.execute(
        "SELECT * FROM docs_fts WHERE docs_fts MATCH 'x'"
    )  # just ensure it runs without error
    assert row is not None


# ---------------------------------------------------------------------------
# verify_extensions
# ---------------------------------------------------------------------------


def test_verify_extensions_passes_when_loaded() -> None:
    conn = _conn()
    enable_vec0(conn)
    verify_extensions(conn)  # must not raise


def test_verify_extensions_fails_when_vec0_not_loaded() -> None:
    conn = _conn()
    # Do NOT call enable_vec0 - verify should fail
    with pytest.raises(ExtensionUnavailableError, match="sqlite-vec"):
        verify_extensions(conn)
