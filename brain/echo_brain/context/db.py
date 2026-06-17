"""SQLite connection helper for echo_brain.context.

Each async task opens its own connection via ``open_db(path)`` and closes it
when done. This is connection-per-task, which is safe with WAL mode because
WAL supports concurrent readers + one writer without blocking.

Blocking sqlite3 I/O is run through ``asyncio.to_thread`` at the call sites in
episodic.py - this module stays synchronous so the thread-executor boundary is
explicit and auditable.

Helpers:
- ``enable_vec0(conn)``              - load the sqlite-vec extension (call once per
                                       connection before creating vec0 tables).
- ``create_fts5_table(conn, ...)``   - create a contentless FTS5 virtual table.
- ``verify_extensions(conn)``        - assert both extensions are available; raises
                                       ``ExtensionUnavailableError`` if not.

Example::

    import asyncio
    from echo_brain.context.db import open_db, enable_vec0, verify_extensions

    async def main() -> None:
        conn = await asyncio.to_thread(open_db, "/path/to/semantic.db")
        enable_vec0(conn)
        verify_extensions(conn)
        # ... use conn ...
        await asyncio.to_thread(conn.close)
"""
from __future__ import annotations

import logging
import sqlite3
from pathlib import Path

logger = logging.getLogger(__name__)


# ---------------------------------------------------------------------------
# Domain error
# ---------------------------------------------------------------------------


class ExtensionUnavailableError(Exception):
    """Raised when a required SQLite extension is not available.

    The message is a human-readable summary suitable for display in
    ``ui.show_in_chat``.
    """


# ---------------------------------------------------------------------------
# Core connection opener
# ---------------------------------------------------------------------------


def open_db(path: str | Path) -> sqlite3.Connection:
    """Open (or create) a SQLite database at *path* with recommended PRAGMAs.

    PRAGMAs applied:
    - ``journal_mode=WAL``:   concurrent readers, no shared-cache needed.
    - ``foreign_keys=ON``:    enforce FK constraints at the DB level.
    - ``synchronous=NORMAL``: safe on crash, faster than FULL.

    Special case: if *path* is ``":memory:"``, ``check_same_thread=False`` is
    set so a single shared connection can be safely reused across threads in
    test mode.  WAL is silently skipped for in-memory databases (not applicable).

    Args:
        path: Filesystem path to the SQLite file, or ``":memory:"`` for an
              in-memory database.  The parent directory must already exist for
              file-based databases (callers are responsible for ``mkdir``).

    Returns:
        An open :class:`sqlite3.Connection` with ``Row`` factory set so rows
        can be accessed by column name.
    """
    is_memory = str(path) == ":memory:"
    conn = sqlite3.connect(
        str(path),
        check_same_thread=False if is_memory else True,
    )
    conn.row_factory = sqlite3.Row

    if not is_memory:
        conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA foreign_keys=ON")
    conn.execute("PRAGMA synchronous=NORMAL")

    return conn


# ---------------------------------------------------------------------------
# sqlite-vec extension loader
# ---------------------------------------------------------------------------


def enable_vec0(conn: sqlite3.Connection) -> None:
    """Load the sqlite-vec extension into *conn*, enabling vec0 virtual tables.

    Must be called once per connection before creating or querying vec0 tables.
    Uses the ``sqlite_vec`` Python package to locate and load the shared library.

    Raises:
        ExtensionUnavailableError: if the extension cannot be loaded.
    """
    try:
        import sqlite_vec  # type: ignore[import-untyped]

        conn.enable_load_extension(True)
        sqlite_vec.load(conn)
        conn.enable_load_extension(False)
        logger.debug("sqlite-vec extension loaded (version=%s)", sqlite_vec.__version__)
    except ImportError as exc:
        raise ExtensionUnavailableError(
            "sqlite-vec Python package not installed. "
            "Install with: pip install sqlite-vec>=0.1.6"
        ) from exc
    except Exception as exc:  # broad: sqlite3 can raise various errors on extension load failure
        raise ExtensionUnavailableError(
            f"Failed to load sqlite-vec extension: {exc}. "
            "Ensure the bundled sqlite-vec library is present and compatible."
        ) from exc


# ---------------------------------------------------------------------------
# FTS5 table creator
# ---------------------------------------------------------------------------


def create_fts5_table(
    conn: sqlite3.Connection,
    name: str,
    columns: list[str],
) -> None:
    """Create a contentless FTS5 virtual table if it does not already exist.

    Uses the tokenizer ``unicode61 remove_diacritics 2``.
    Contentless (``content=''``) to avoid duplicating the row-store blobs;
    callers are responsible for manually maintaining the index.

    Args:
        conn:    An open SQLite connection.
        name:    The FTS5 table name (e.g. ``"facts_fts"``).
        columns: Column names to index (e.g. ``["content"]``).

    ``CREATE VIRTUAL TABLE IF NOT EXISTS`` is used so this is idempotent.
    """
    cols_sql = ", ".join(columns)
    ddl = (
        f"CREATE VIRTUAL TABLE IF NOT EXISTS {name} "
        f"USING fts5({cols_sql}, content='', "
        f"tokenize='unicode61 remove_diacritics 2')"
    )
    conn.execute(ddl)
    logger.debug("FTS5 table %r ensured (columns=%r)", name, columns)


# ---------------------------------------------------------------------------
# Extension verifier
# ---------------------------------------------------------------------------


def verify_extensions(conn: sqlite3.Connection) -> None:
    """Assert that both sqlite-vec and FTS5 are available in *conn*.

    Called once at brain startup. Raises ``ExtensionUnavailableError`` if
    either is missing, surfacing a clear error message.

    sqlite-vec is verified by calling ``vec_version()``.
    FTS5 is verified by checking ``PRAGMA compile_options``.
    """
    # Verify sqlite-vec
    try:
        row = conn.execute("SELECT vec_version()").fetchone()
        if row is None:
            raise ExtensionUnavailableError(
                "sqlite-vec vec_version() returned no result."
            )
        logger.info("sqlite-vec available: version=%s", row[0])
    except sqlite3.OperationalError as exc:
        raise ExtensionUnavailableError(
            f"sqlite-vec not loaded in this connection: {exc}. "
            "Call enable_vec0(conn) before verify_extensions()."
        ) from exc

    # Verify FTS5 is compiled into SQLite
    options = {
        row[0]
        for row in conn.execute("PRAGMA compile_options").fetchall()
    }
    if "ENABLE_FTS5" not in options:
        raise ExtensionUnavailableError(
            "FTS5 is not compiled into this SQLite build. "
            "The bundled python-build-standalone SQLite must include ENABLE_FTS5. "
            "Verify CI build with: PRAGMA compile_options;"
        )
    logger.info("FTS5 available (ENABLE_FTS5 in compile options)")
