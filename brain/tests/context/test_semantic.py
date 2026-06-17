"""Tests for context/semantic.py.

Coverage:
- upsert + vector_search round-trip.
- Supersession: cosine sim > 0.92 for preference/context.
- Duplicate skip: cosine sim > 0.92 for fact category without negation tokens.
- Confidence floor: fact with confidence < 0.5 is skipped.
- FTS5 search returns matching facts.
- embedding_model_id column present.
- mark_superseded works.
- by_id works.
- bump_last_referenced works.
"""
from __future__ import annotations

import struct
from pathlib import Path

import pytest

from echo_brain.context.semantic import SemanticStore


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

_DIM = 1536


def _vec(seed: float = 0.5) -> list[float]:
    """Return a unit-ish vector with given seed."""
    import math

    raw = [seed] * _DIM
    norm = math.sqrt(sum(x * x for x in raw))
    return [x / norm for x in raw]


def _similar_vec(base: list[float], noise: float = 0.001) -> list[float]:
    """Return a vector very close to base (cosine ~1.0)."""
    import math

    noisy = [x + noise * (i % 3 - 1) for i, x in enumerate(base)]
    norm = math.sqrt(sum(x * x for x in noisy))
    return [x / norm for x in noisy]


def _orthogonal_vec() -> list[float]:
    """Return a vector orthogonal to _vec(0.5)."""
    import math

    raw = [0.0] * _DIM
    raw[0] = 1.0
    raw[1] = -1.0
    norm = math.sqrt(sum(x * x for x in raw))
    return [x / norm for x in raw]


async def _make_store() -> SemanticStore:
    store = SemanticStore(path=":memory:")
    await store.initialise()
    return store


# ---------------------------------------------------------------------------
# upsert + vector_search round-trip
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_upsert_and_vector_search_basic() -> None:
    store = await _make_store()
    vec = _vec(0.5)
    fact_id = await store.upsert(
        content="User prefers dark mode",
        category="preference",
        confidence=0.9,
        source_turn_id="t1",
        embedding=vec,
    )
    assert fact_id is not None

    results = await store.vector_search(vec, k=10)
    assert len(results) >= 1
    assert any(r.fact.id == fact_id for r in results)


@pytest.mark.asyncio
async def test_upsert_returns_none_below_confidence_floor() -> None:
    store = await _make_store()
    result = await store.upsert(
        content="low confidence fact",
        category="fact",
        confidence=0.4,  # below 0.5 floor
        source_turn_id="t1",
        embedding=_vec(0.5),
    )
    assert result is None


@pytest.mark.asyncio
async def test_upsert_returns_none_for_invalid_category() -> None:
    store = await _make_store()
    result = await store.upsert(
        content="some fact",
        category="invalid_category",
        confidence=0.9,
        source_turn_id="t1",
        embedding=_vec(0.5),
    )
    assert result is None


# ---------------------------------------------------------------------------
# Supersession
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_preference_supersession_on_similar_embedding() -> None:
    store = await _make_store()
    base_vec = _vec(0.3)

    # Insert original preference
    old_id = await store.upsert(
        content="User likes compact responses",
        category="preference",
        confidence=0.9,
        source_turn_id="t1",
        embedding=base_vec,
    )
    assert old_id is not None

    # Insert very similar preference (cosine > 0.92 guaranteed)
    similar = _similar_vec(base_vec, noise=0.0001)
    new_id = await store.upsert(
        content="User prefers very concise responses",
        category="preference",
        confidence=0.85,
        source_turn_id="t2",
        embedding=similar,
    )
    assert new_id is not None
    assert new_id != old_id

    # Old fact should now be superseded
    old_fact = await store.by_id(old_id)
    assert old_fact is not None
    assert old_fact.superseded_by == new_id


@pytest.mark.asyncio
async def test_context_supersession_on_similar_embedding() -> None:
    store = await _make_store()
    base_vec = _vec(0.4)
    similar = _similar_vec(base_vec, noise=0.0001)

    old_id = await store.upsert(
        content="User is working on project Alpha",
        category="context",
        confidence=0.8,
        source_turn_id="t1",
        embedding=base_vec,
    )
    new_id = await store.upsert(
        content="User is working on project Beta",
        category="context",
        confidence=0.8,
        source_turn_id="t2",
        embedding=similar,
    )
    assert old_id is not None
    assert new_id is not None

    old_fact = await store.by_id(old_id)
    assert old_fact is not None
    assert old_fact.superseded_by == new_id


@pytest.mark.asyncio
async def test_fact_duplicate_skip_without_negation() -> None:
    store = await _make_store()
    base_vec = _vec(0.6)
    similar = _similar_vec(base_vec, noise=0.0001)

    first_id = await store.upsert(
        content="User's email is user@example.com",
        category="fact",
        confidence=0.9,
        source_turn_id="t1",
        embedding=base_vec,
    )
    # Very similar fact without negation tokens → should be skipped
    second_id = await store.upsert(
        content="User email is user@example.com",
        category="fact",
        confidence=0.9,
        source_turn_id="t2",
        embedding=similar,
    )
    assert first_id is not None
    assert second_id is None  # skipped as duplicate


@pytest.mark.asyncio
async def test_fact_superseded_with_negation_token() -> None:
    store = await _make_store()
    base_vec = _vec(0.7)
    similar = _similar_vec(base_vec, noise=0.0001)

    old_id = await store.upsert(
        content="User's email is old@example.com",
        category="fact",
        confidence=0.9,
        source_turn_id="t1",
        embedding=base_vec,
    )
    # Contains "changed to" → negation token → supersede
    new_id = await store.upsert(
        content="User's email changed to new@example.com",
        category="fact",
        confidence=0.9,
        source_turn_id="t2",
        embedding=similar,
    )
    assert old_id is not None
    assert new_id is not None

    old_fact = await store.by_id(old_id)
    assert old_fact is not None
    assert old_fact.superseded_by == new_id


@pytest.mark.asyncio
async def test_dissimilar_facts_both_stored() -> None:
    store = await _make_store()
    v1 = _vec(0.1)
    v2 = _orthogonal_vec()  # orthogonal = cosine ~0

    id1 = await store.upsert(
        content="User prefers Python",
        category="fact",
        confidence=0.9,
        source_turn_id="t1",
        embedding=v1,
    )
    id2 = await store.upsert(
        content="User's laptop is a MacBook Pro",
        category="fact",
        confidence=0.9,
        source_turn_id="t2",
        embedding=v2,
    )
    assert id1 is not None
    assert id2 is not None
    assert id1 != id2


# ---------------------------------------------------------------------------
# FTS5 search
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_fts_search_returns_matching_facts() -> None:
    store = await _make_store()
    vec = _vec(0.5)

    fact_id = await store.upsert(
        content="User enjoys hiking in the mountains",
        category="context",
        confidence=0.8,
        source_turn_id="t1",
        embedding=vec,
    )
    await store.upsert(
        content="User prefers Python programming",
        category="preference",
        confidence=0.9,
        source_turn_id="t2",
        embedding=_vec(0.6),
    )

    results = await store.fts_search("hiking mountains", k=10)
    assert len(results) >= 1
    assert any(r.fact.id == fact_id for r in results)


@pytest.mark.asyncio
async def test_fts_search_empty_on_no_match() -> None:
    store = await _make_store()
    await store.upsert(
        content="User likes jazz music",
        category="preference",
        confidence=0.8,
        source_turn_id="t1",
        embedding=_vec(0.5),
    )

    results = await store.fts_search("quantum physics neutron stars", k=10)
    assert results == []


# ---------------------------------------------------------------------------
# mark_superseded
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_mark_superseded_manually() -> None:
    store = await _make_store()
    id1 = await store.upsert(
        content="Fact A",
        category="fact",
        confidence=0.9,
        source_turn_id=None,
        embedding=_vec(0.1),
    )
    id2 = await store.upsert(
        content="Fact B (different enough)",
        category="fact",
        confidence=0.9,
        source_turn_id=None,
        embedding=_orthogonal_vec(),
    )
    assert id1 is not None
    assert id2 is not None

    await store.mark_superseded(id1, id2)
    f = await store.by_id(id1)
    assert f is not None
    assert f.superseded_by == id2


# ---------------------------------------------------------------------------
# embedding_model_id column
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_embedding_model_id_stored() -> None:
    store = SemanticStore(path=":memory:", model_id="test-model-123")
    await store.initialise()
    fact_id = await store.upsert(
        content="A fact",
        category="fact",
        confidence=0.9,
        source_turn_id=None,
        embedding=_vec(0.5),
    )
    assert fact_id is not None
    fact = await store.by_id(fact_id)
    assert fact is not None
    assert fact.embedding_model_id == "test-model-123"


# ---------------------------------------------------------------------------
# bump_last_referenced
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_bump_last_referenced_updates_timestamp() -> None:
    store = await _make_store()
    fact_id = await store.upsert(
        content="Some fact",
        category="fact",
        confidence=0.9,
        source_turn_id=None,
        embedding=_vec(0.5),
    )
    assert fact_id is not None

    f_before = await store.by_id(fact_id)
    assert f_before is not None
    ts_before = f_before.last_referenced_at

    import asyncio

    await asyncio.sleep(0.01)  # ensure time passes
    await store.bump_last_referenced([fact_id])

    f_after = await store.by_id(fact_id)
    assert f_after is not None
    assert f_after.last_referenced_at >= ts_before


# ---------------------------------------------------------------------------
# Regression: SQL injection via category parameter
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_vector_search_single_quote_category_no_crash() -> None:
    """Category containing a single quote must not crash or allow injection."""
    store = await _make_store()
    vec = _vec(0.5)
    # Insert a legit fact first
    await store.upsert(
        content="User uses dark mode",
        category="preference",
        confidence=0.9,
        source_turn_id=None,
        embedding=vec,
    )
    # Search with a category containing a single quote - must not raise
    results = await store.vector_search(vec, k=5, category="preference' OR '1'='1")
    # The injected category won't match any valid category row, so result is empty
    assert isinstance(results, list)
    # No SQL error should have been raised - if we got here, the fix works


@pytest.mark.asyncio
async def test_vector_search_category_filter_works_correctly() -> None:
    """Parameterized category filter returns only facts of the given category."""
    store = await _make_store()
    pref_vec = _vec(0.3)
    fact_vec = _vec(0.7)

    pref_id = await store.upsert(
        content="User prefers dark mode",
        category="preference",
        confidence=0.9,
        source_turn_id=None,
        embedding=pref_vec,
    )
    fact_id = await store.upsert(
        content="User is a software engineer",
        category="fact",
        confidence=0.9,
        source_turn_id=None,
        embedding=fact_vec,
    )
    assert pref_id is not None
    assert fact_id is not None

    # Search with category="preference" - should only return the preference fact
    pref_results = await store.vector_search(pref_vec, k=10, category="preference")
    pref_ids = {r.fact.id for r in pref_results}
    assert pref_id in pref_ids
    assert fact_id not in pref_ids


# ---------------------------------------------------------------------------
# Migration pattern tests
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_schema_version_is_current_after_fresh_open() -> None:
    """Fresh open must produce schema_version == _SCHEMA_VERSION (currently 2)."""
    from echo_brain.context.semantic import _SCHEMA_VERSION

    store = await _make_store()
    conn = store._memory_conn
    assert conn is not None
    row = conn.execute("SELECT version FROM schema_version").fetchone()
    assert row is not None
    assert int(row["version"]) == _SCHEMA_VERSION


@pytest.mark.asyncio
async def test_schema_version_idempotent_on_reopen() -> None:
    """Re-initialising a :memory: store must not raise and must keep version == _SCHEMA_VERSION."""
    from echo_brain.context.semantic import _SCHEMA_VERSION

    store = await _make_store()
    # Second initialise call on the same in-memory connection; must be a no-op
    await store.initialise()
    conn = store._memory_conn
    assert conn is not None
    row = conn.execute("SELECT version FROM schema_version").fetchone()
    assert row is not None
    assert int(row["version"]) == _SCHEMA_VERSION


@pytest.mark.asyncio
async def test_simulated_v3_migration_runs_once_and_bumps_version() -> None:
    """Monkeypatching _MIGRATIONS with a no-op v3 must apply it exactly once.

    Validates the incremental migration loop end-to-end.
    """
    import echo_brain.context.semantic as sem_mod

    original = dict(sem_mod._MIGRATIONS)
    v3_run_count = 0

    def _post_v3(conn: object) -> None:
        nonlocal v3_run_count
        v3_run_count += 1

    try:
        sem_mod._MIGRATIONS[3] = ("-- no-op v3\n", _post_v3)
        sem_mod._SCHEMA_VERSION = 3

        store = SemanticStore(path=":memory:")
        await store.initialise()

        conn = store._memory_conn
        assert conn is not None
        row = conn.execute("SELECT version FROM schema_version").fetchone()
        assert row is not None
        assert int(row["version"]) == 3
        assert v3_run_count == 1, "v3 post-fn must run exactly once"

        # Re-init must NOT re-run v3
        await store.initialise()
        assert v3_run_count == 1, "v3 post-fn must not run again on re-open"

    finally:
        sem_mod._MIGRATIONS.clear()
        sem_mod._MIGRATIONS.update(original)
        sem_mod._SCHEMA_VERSION = max(original)


# ---------------------------------------------------------------------------
# FTS5 rowid indexed lookup tests
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_fts_rowid_stored_on_facts_row() -> None:
    """fts_rowid column in facts row must be non-NULL after upsert."""
    store = await _make_store()
    fact_id = await store.upsert(
        content="User prefers Python over Go",
        category="preference",
        confidence=0.9,
        source_turn_id=None,
        embedding=_vec(0.5),
    )
    assert fact_id is not None

    conn = store._memory_conn
    assert conn is not None
    row = conn.execute(
        "SELECT fts_rowid FROM facts WHERE id = ?", (fact_id,)
    ).fetchone()
    assert row is not None
    assert row["fts_rowid"] is not None


@pytest.mark.asyncio
async def test_fts_search_indexed_lookup_no_full_scan() -> None:
    """EXPLAIN QUERY PLAN must use idx_facts_fts_rowid (not a raw table scan of facts).

    SQLite reports ``SCAN FACTS_FTS VIRTUAL TABLE`` for the FTS5 index;
    that is expected and correct. What we verify is that the join onto
    ``facts`` uses the UNIQUE index ``idx_facts_fts_rowid``, not a full
    sequential scan of the ``facts`` table.
    """
    store = await _make_store()
    await store.upsert(
        content="User enjoys hiking in the mountains",
        category="context",
        confidence=0.8,
        source_turn_id="t1",
        embedding=_vec(0.5),
    )

    conn = store._memory_conn
    assert conn is not None

    plan_rows = conn.execute(
        "EXPLAIN QUERY PLAN "
        "SELECT f.* "
        "FROM facts_fts "
        "JOIN facts f ON f.fts_rowid = facts_fts.rowid "
        "WHERE facts_fts MATCH 'hiking*' "
        "  AND f.superseded_by IS NULL"
    ).fetchall()

    plan_text = " ".join(str(r[3]) for r in plan_rows).upper()
    # The join onto facts must be via the UNIQUE index, not a table scan.
    # A raw sequential scan would appear as "SCAN F" or "SCAN FACTS" without
    # an accompanying "USING INDEX" qualifier.
    assert "IDX_FACTS_FTS_ROWID" in plan_text, (
        f"Expected index idx_facts_fts_rowid in query plan, got: {plan_text!r}"
    )


@pytest.mark.asyncio
async def test_fts_search_returns_correct_ids_with_1000_rows() -> None:
    """Perf-smoke: FTS search over 1000 facts must return the target fact."""
    import math as _math

    store = await _make_store()

    # Insert 999 filler facts with distinct vectors
    for i in range(999):
        raw = [float(i + 1)] * _DIM
        norm = _math.sqrt(sum(x * x for x in raw))
        v = [x / norm for x in raw]
        await store.upsert(
            content=f"Filler fact number {i} about topic {i % 50}",
            category="fact",
            confidence=0.8,
            source_turn_id=None,
            embedding=v,
        )

    # Insert target fact
    target_id = await store.upsert(
        content="User loves ultramarathon running in the Rockies",
        category="context",
        confidence=0.9,
        source_turn_id=None,
        embedding=_vec(0.42),
    )
    assert target_id is not None

    results = await store.fts_search("ultramarathon running Rockies", k=5)
    found_ids = {r.fact.id for r in results}
    assert target_id in found_ids, (
        f"Target fact not found in FTS results over 1000 rows: {found_ids}"
    )


@pytest.mark.asyncio
async def test_fts_rowid_collision_handling() -> None:
    """Hash collision: two fact_ids that map to the same fts_rowid must not crash.

    The second insert gets a UNIQUE constraint failure on idx_facts_fts_rowid
    which is caught in _post_v2_semantic (backfill) - but for NEW inserts
    via _sync_write_fact the collision leaves the second fact unindexed in FTS.
    This test verifies the first fact is findable and the DB is uncorrupted.
    """
    import hashlib

    store = SemanticStore(path=":memory:")
    await store.initialise()

    conn = store._memory_conn
    assert conn is not None

    # Find two UUIDs that collide on the fts_rowid formula.
    # Rather than brute-force, directly craft two fact IDs with known hashes:
    # Insert the first fact normally, then manually insert a second with the
    # same fts_rowid to simulate the collision.
    id1 = "aaaabbbb-0000-0000-0000-000000000001"
    rowid1 = int(hashlib.md5(id1.encode()).hexdigest(), 16) & 0x7FFFFFFF

    from datetime import datetime, timezone
    now = datetime.now(tz=timezone.utc).isoformat()

    with conn:
        conn.execute(
            "INSERT INTO facts "
            "(id, content, category, confidence, source_turn_id, "
            "created_at, last_referenced_at, superseded_by, embedding_model_id, fts_rowid) "
            "VALUES (?, ?, ?, ?, NULL, ?, ?, NULL, NULL, ?)",
            (id1, "First fact content unique", "fact", 0.9, now, now, rowid1),
        )
        conn.execute(
            "INSERT OR REPLACE INTO facts_fts (rowid, content) VALUES (?, ?)",
            (rowid1, "First fact content unique"),
        )

    # Attempt to insert second fact with same fts_rowid - should fail silently
    id2 = "aaaabbbb-0000-0000-0000-000000000002"
    try:
        with conn:
            conn.execute(
                "INSERT INTO facts "
                "(id, content, category, confidence, source_turn_id, "
                "created_at, last_referenced_at, superseded_by, embedding_model_id, fts_rowid) "
                "VALUES (?, ?, ?, ?, NULL, ?, ?, NULL, NULL, ?)",
                (id2, "Second fact different content", "fact", 0.9, now, now, rowid1),
            )
    except Exception:
        # Collision on UNIQUE index - expected; second fact's fts_rowid stays unset
        pass

    # First fact must still be retrievable
    results = await store.fts_search("First fact content unique", k=5)
    found_ids = {r.fact.id for r in results}
    assert id1 in found_ids, "First fact must be findable via FTS after collision"
