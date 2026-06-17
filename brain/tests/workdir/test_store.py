"""Tests for WorkdirStore - schema migration, CRUD, vector_search.

Uses tmp_path for DB isolation.  All tests use in-process WorkdirStore
instances so no singletons are shared between tests.
"""
from __future__ import annotations

import math
import pathlib
import struct

import pytest

from echo_brain.workdir.store import WorkdirStore, _CURRENT_SCHEMA_VERSION, _SCHEMA_VERSION_KEY
from echo_brain.workdir.hasher import vec_to_blob, blob_to_vec


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _unit_vec(dim: int = 1536, seed_index: int = 0) -> list[float]:
    """Return a simple unit vector for testing.  seed_index shifts which component is 1."""
    v = [0.0] * dim
    v[seed_index % dim] = 1.0
    return v


def _make_store(tmp_path: pathlib.Path) -> WorkdirStore:
    db = tmp_path / "workdir_test.db"
    return WorkdirStore(db_path=db)


# ---------------------------------------------------------------------------
# Schema / migration tests
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_initialize_creates_tables(tmp_path: pathlib.Path) -> None:
    """initialize() creates all three required tables."""
    store = _make_store(tmp_path)
    await store.initialize()

    import sqlite3

    conn = sqlite3.connect(str(tmp_path / "workdir_test.db"))
    conn.row_factory = sqlite3.Row
    tables = {
        row["name"]
        for row in conn.execute(
            "SELECT name FROM sqlite_master WHERE type='table'"
        ).fetchall()
    }
    conn.close()

    assert "workdir_files" in tables
    assert "workdir_chunks" in tables
    assert "workdir_meta" in tables


@pytest.mark.asyncio
async def test_initialize_records_schema_version(tmp_path: pathlib.Path) -> None:
    """initialize() writes schema_version into workdir_meta."""
    store = _make_store(tmp_path)
    await store.initialize()

    version = await store.get_meta(_SCHEMA_VERSION_KEY)
    assert version == str(_CURRENT_SCHEMA_VERSION)


@pytest.mark.asyncio
async def test_initialize_idempotent(tmp_path: pathlib.Path) -> None:
    """Calling initialize() twice does not raise and leaves DB intact."""
    store = _make_store(tmp_path)
    await store.initialize()
    await store.initialize()  # must not raise

    count = await store.count_files()
    assert count == 0


# ---------------------------------------------------------------------------
# workdir_files CRUD
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_upsert_and_get_file(tmp_path: pathlib.Path) -> None:
    """upsert_file + get_file round-trip preserves all fields."""
    store = _make_store(tmp_path)
    await store.initialize()

    await store.upsert_file(
        path="/home/user/project/main.py",
        content_sha256="abc123",
        size_bytes=1024,
        mtime=1_700_000_000.0,
        file_type="code",
        sync_status="indexed",
        l0_abstract="Entrypoint for the CLI.",
        l1_overview="## Purpose\nThe main module.",
    )

    row = await store.get_file("/home/user/project/main.py")
    assert row is not None
    assert row["path"] == "/home/user/project/main.py"
    assert row["content_sha256"] == "abc123"
    assert row["size_bytes"] == 1024
    assert row["mtime"] == pytest.approx(1_700_000_000.0)
    assert row["file_type"] == "code"
    assert row["sync_status"] == "indexed"
    assert row["l0_abstract"] == "Entrypoint for the CLI."
    assert row["l1_overview"] == "## Purpose\nThe main module."


@pytest.mark.asyncio
async def test_upsert_file_overwrites_existing(tmp_path: pathlib.Path) -> None:
    """upsert_file with the same path updates existing record."""
    store = _make_store(tmp_path)
    await store.initialize()

    await store.upsert_file(
        path="/p/file.md",
        content_sha256="hash1",
        size_bytes=100,
        mtime=1.0,
        file_type="markdown",
        sync_status="pending",
    )
    await store.upsert_file(
        path="/p/file.md",
        content_sha256="hash2",
        size_bytes=200,
        mtime=2.0,
        file_type="markdown",
        sync_status="indexed",
        l0_abstract="updated abstract",
    )

    row = await store.get_file("/p/file.md")
    assert row is not None
    assert row["content_sha256"] == "hash2"
    assert row["size_bytes"] == 200
    assert row["sync_status"] == "indexed"
    assert row["l0_abstract"] == "updated abstract"


@pytest.mark.asyncio
async def test_get_file_returns_none_for_missing(tmp_path: pathlib.Path) -> None:
    """get_file returns None for a path not in the DB."""
    store = _make_store(tmp_path)
    await store.initialize()

    result = await store.get_file("/nonexistent/path.py")
    assert result is None


@pytest.mark.asyncio
async def test_delete_file(tmp_path: pathlib.Path) -> None:
    """delete_file removes the row; subsequent get_file returns None."""
    store = _make_store(tmp_path)
    await store.initialize()

    await store.upsert_file(
        path="/del/me.txt",
        content_sha256="x",
        size_bytes=10,
        mtime=0.0,
        file_type="text",
        sync_status="indexed",
    )
    await store.delete_file("/del/me.txt")

    assert await store.get_file("/del/me.txt") is None
    assert await store.count_files() == 0


@pytest.mark.asyncio
async def test_list_files(tmp_path: pathlib.Path) -> None:
    """list_files returns all inserted rows."""
    store = _make_store(tmp_path)
    await store.initialize()

    paths = ["/a/one.md", "/a/two.py", "/a/three.ts"]
    for p in paths:
        await store.upsert_file(
            path=p, content_sha256="h", size_bytes=1,
            mtime=0.0, file_type="text", sync_status="indexed",
        )

    rows = await store.list_files()
    assert len(rows) == 3
    listed_paths = {r["path"] for r in rows}
    assert listed_paths == set(paths)


@pytest.mark.asyncio
async def test_count_files(tmp_path: pathlib.Path) -> None:
    """count_files returns accurate count."""
    store = _make_store(tmp_path)
    await store.initialize()

    assert await store.count_files() == 0
    for i in range(5):
        await store.upsert_file(
            path=f"/f/{i}.py", content_sha256="h", size_bytes=1,
            mtime=0.0, file_type="code", sync_status="indexed",
        )
    assert await store.count_files() == 5


@pytest.mark.asyncio
async def test_total_size_bytes(tmp_path: pathlib.Path) -> None:
    """total_size_bytes sums all file size_bytes."""
    store = _make_store(tmp_path)
    await store.initialize()

    assert await store.total_size_bytes() == 0

    sizes = [100, 200, 300]
    for i, s in enumerate(sizes):
        await store.upsert_file(
            path=f"/f/{i}.txt", content_sha256="h", size_bytes=s,
            mtime=0.0, file_type="text", sync_status="indexed",
        )
    assert await store.total_size_bytes() == sum(sizes)


# ---------------------------------------------------------------------------
# workdir_chunks CRUD
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_upsert_and_search_chunks(tmp_path: pathlib.Path) -> None:
    """upsert_chunk stores chunks; delete_chunks_for_file removes them."""
    store = _make_store(tmp_path)
    await store.initialize()

    await store.upsert_file(
        path="/proj/notes.md", content_sha256="h", size_bytes=500,
        mtime=0.0, file_type="markdown", sync_status="indexed",
    )
    vec = _unit_vec(seed_index=0)
    await store.upsert_chunk(
        file_path="/proj/notes.md",
        chunk_index=0,
        text="chunk text here",
        embedding=vec,
        token_count=50,
    )

    results = await store.vector_search(query_embedding=vec, k=5)
    assert len(results) == 1
    assert results[0]["file_path"] == "/proj/notes.md"
    assert results[0]["chunk_index"] == 0
    assert results[0]["text"] == "chunk text here"
    assert results[0]["token_count"] == 50
    assert results[0]["similarity"] == pytest.approx(1.0, abs=1e-5)


@pytest.mark.asyncio
async def test_delete_chunks_for_file(tmp_path: pathlib.Path) -> None:
    """delete_chunks_for_file removes chunks without deleting the file record."""
    store = _make_store(tmp_path)
    await store.initialize()

    await store.upsert_file(
        path="/p/f.py", content_sha256="h", size_bytes=100,
        mtime=0.0, file_type="code", sync_status="indexed",
    )
    await store.upsert_chunk(
        file_path="/p/f.py", chunk_index=0,
        text="chunk", embedding=_unit_vec(), token_count=10,
    )

    await store.delete_chunks_for_file("/p/f.py")

    results = await store.vector_search(query_embedding=_unit_vec(), k=5)
    assert results == []

    # File record still present
    assert await store.get_file("/p/f.py") is not None


@pytest.mark.asyncio
async def test_cascade_delete_chunks_on_file_delete(tmp_path: pathlib.Path) -> None:
    """Deleting a file cascades to its chunks via FK ON DELETE CASCADE."""
    store = _make_store(tmp_path)
    await store.initialize()

    await store.upsert_file(
        path="/p/cascade.md", content_sha256="h", size_bytes=100,
        mtime=0.0, file_type="markdown", sync_status="indexed",
    )
    await store.upsert_chunk(
        file_path="/p/cascade.md", chunk_index=0,
        text="will be deleted", embedding=_unit_vec(), token_count=10,
    )

    await store.delete_file("/p/cascade.md")

    # After file deletion, vector_search returns nothing (chunks deleted by cascade)
    results = await store.vector_search(query_embedding=_unit_vec(), k=5)
    assert results == []


# ---------------------------------------------------------------------------
# vector_search ranking
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_vector_search_returns_top_k(tmp_path: pathlib.Path) -> None:
    """vector_search returns at most k results, sorted by descending similarity."""
    store = _make_store(tmp_path)
    await store.initialize()

    # Create 10 files, each with one chunk at a different unit vector
    for i in range(10):
        path = f"/proj/file{i}.md"
        await store.upsert_file(
            path=path, content_sha256=f"h{i}", size_bytes=100,
            mtime=0.0, file_type="markdown", sync_status="indexed",
        )
        await store.upsert_chunk(
            file_path=path, chunk_index=0,
            text=f"chunk {i}", embedding=_unit_vec(seed_index=i), token_count=10,
        )

    # Query with unit vector at index 3 - file3 should be #1
    query = _unit_vec(seed_index=3)
    results = await store.vector_search(query_embedding=query, k=3)

    assert len(results) == 3
    assert results[0]["file_path"] == "/proj/file3.md"
    assert results[0]["similarity"] == pytest.approx(1.0, abs=1e-5)

    # All results must have descending similarity
    sims = [r["similarity"] for r in results]
    assert sims == sorted(sims, reverse=True)


@pytest.mark.asyncio
async def test_vector_search_empty_db(tmp_path: pathlib.Path) -> None:
    """vector_search on an empty DB returns an empty list."""
    store = _make_store(tmp_path)
    await store.initialize()

    results = await store.vector_search(query_embedding=_unit_vec(), k=5)
    assert results == []


@pytest.mark.asyncio
async def test_vector_search_excludes_non_indexed(tmp_path: pathlib.Path) -> None:
    """vector_search only returns chunks whose file has sync_status='indexed'."""
    store = _make_store(tmp_path)
    await store.initialize()

    for status in ("pending", "failed", "skipped", "unindexed"):
        path = f"/proj/{status}.md"
        await store.upsert_file(
            path=path, content_sha256="h", size_bytes=1,
            mtime=0.0, file_type="markdown", sync_status=status,
        )
        await store.upsert_chunk(
            file_path=path, chunk_index=0,
            text="text", embedding=_unit_vec(), token_count=5,
        )

    results = await store.vector_search(query_embedding=_unit_vec(), k=10)
    assert results == [], f"Expected no results for non-indexed files, got {results}"


# ---------------------------------------------------------------------------
# workdir_meta key/value
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_set_and_get_meta(tmp_path: pathlib.Path) -> None:
    """set_meta / get_meta round-trips arbitrary key/value pairs."""
    store = _make_store(tmp_path)
    await store.initialize()

    await store.set_meta("last_fsevent_id", "0xDEADBEEF")
    value = await store.get_meta("last_fsevent_id")
    assert value == "0xDEADBEEF"


@pytest.mark.asyncio
async def test_get_meta_returns_none_for_missing(tmp_path: pathlib.Path) -> None:
    """get_meta returns None for a key that has not been set."""
    store = _make_store(tmp_path)
    await store.initialize()

    assert await store.get_meta("nonexistent_key") is None


@pytest.mark.asyncio
async def test_set_meta_upserts(tmp_path: pathlib.Path) -> None:
    """set_meta with the same key updates the value (upsert)."""
    store = _make_store(tmp_path)
    await store.initialize()

    await store.set_meta("key", "v1")
    await store.set_meta("key", "v2")
    assert await store.get_meta("key") == "v2"


# ---------------------------------------------------------------------------
# hasher helpers
# ---------------------------------------------------------------------------


def test_vec_to_blob_roundtrip() -> None:
    """vec_to_blob / blob_to_vec round-trip preserves float32 precision."""
    vec = [0.1, 0.2, 0.3, -1.0, 0.0]
    blob = vec_to_blob(vec)
    recovered = blob_to_vec(blob)

    assert len(recovered) == len(vec)
    for a, b in zip(vec, recovered):
        assert a == pytest.approx(b, abs=1e-6)
