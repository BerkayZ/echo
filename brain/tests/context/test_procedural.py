"""Tests for context/procedural.py.

Coverage:
- create_skill inserts row + vector + FTS.
- vector_search returns skills above min_score.
- vector_search filters out skills below min_score.
- record_use increments counters.
- by_id and list_all work.
- FTS search returns matching skills.
- embedding_model_id column stored.
"""
from __future__ import annotations

import math
from pathlib import Path

import pytest

from echo_brain.context.procedural import ProceduralStore


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

_DIM = 1536


def _vec(seed: float = 0.5) -> list[float]:
    raw = [seed] * _DIM
    norm = math.sqrt(sum(x * x for x in raw))
    return [x / norm for x in raw]


def _similar_vec(base: list[float], noise: float = 0.0001) -> list[float]:
    import math

    noisy = [x + noise * (i % 3 - 1) for i, x in enumerate(base)]
    norm = math.sqrt(sum(x * x for x in noisy))
    return [x / norm for x in noisy]


def _orthogonal_vec() -> list[float]:
    raw = [0.0] * _DIM
    raw[0] = 1.0
    raw[1] = -1.0
    norm = math.sqrt(2)
    return [x / norm for x in raw]


async def _make_store() -> ProceduralStore:
    store = ProceduralStore(path=":memory:")
    await store.initialise()
    return store


# ---------------------------------------------------------------------------
# create_skill
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_create_skill_returns_id() -> None:
    store = await _make_store()
    skill_id = await store.create_skill(
        name="list-prs",
        description="List open PRs in the current GitHub repo via gh CLI.",
        trigger_keywords=["pr", "pull request", "github"],
        artifact_path="workdir/skills/list-prs/manifest.json",
        artifact_type="shell",
        embedding=_vec(0.5),
    )
    assert isinstance(skill_id, str)
    assert len(skill_id) == 36  # UUID


@pytest.mark.asyncio
async def test_create_skill_retrievable_by_id() -> None:
    store = await _make_store()
    skill_id = await store.create_skill(
        name="my-skill",
        description="Does something useful",
        trigger_keywords=["do thing"],
        artifact_path="path/to/skill",
        artifact_type="js",
        embedding=_vec(0.6),
    )
    skill = await store.by_id(skill_id)
    assert skill is not None
    assert skill.name == "my-skill"
    assert skill.trigger_keywords == ["do thing"]


@pytest.mark.asyncio
async def test_create_skill_embedding_model_id_stored() -> None:
    store = ProceduralStore(path=":memory:", model_id="custom-model")
    await store.initialise()
    skill_id = await store.create_skill(
        name="s",
        description="desc",
        trigger_keywords=[],
        artifact_path="p",
        artifact_type="js",
        embedding=_vec(0.5),
    )
    skill = await store.by_id(skill_id)
    assert skill is not None
    assert skill.embedding_model_id == "custom-model"


# ---------------------------------------------------------------------------
# vector_search
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_vector_search_returns_above_min_score() -> None:
    store = await _make_store()
    base_vec = _vec(0.5)

    skill_id = await store.create_skill(
        name="similar-skill",
        description="Relevant skill",
        trigger_keywords=["relevant"],
        artifact_path="p1",
        artifact_type="js",
        embedding=base_vec,
    )

    query = _similar_vec(base_vec)
    results = await store.vector_search(query, k=3, min_score=0.7)
    assert len(results) >= 1
    assert any(r.skill.id == skill_id for r in results)
    for r in results:
        assert r.score >= 0.7


@pytest.mark.asyncio
async def test_vector_search_filters_below_min_score() -> None:
    store = await _make_store()

    # Insert a skill with an orthogonal (unrelated) vector
    await store.create_skill(
        name="unrelated-skill",
        description="Completely different topic",
        trigger_keywords=[],
        artifact_path="p1",
        artifact_type="js",
        embedding=_orthogonal_vec(),
    )

    query = _vec(0.5)  # very different from orthogonal_vec
    results = await store.vector_search(query, k=3, min_score=0.75)
    # Cosine similarity between these should be low - result should be empty
    assert all(r.score >= 0.75 for r in results)


@pytest.mark.asyncio
async def test_vector_search_result_ordered_by_score() -> None:
    store = await _make_store()
    base = _vec(0.5)
    very_close = _similar_vec(base, noise=0.00001)
    less_close = _similar_vec(base, noise=0.01)

    id1 = await store.create_skill(
        name="very-close", description="d1", trigger_keywords=[],
        artifact_path="p1", artifact_type="js", embedding=very_close,
    )
    id2 = await store.create_skill(
        name="less-close", description="d2", trigger_keywords=[],
        artifact_path="p2", artifact_type="js", embedding=less_close,
    )

    results = await store.vector_search(base, k=3, min_score=0.0)
    assert len(results) >= 2
    # First result should have higher score
    scores = [r.score for r in results]
    assert scores == sorted(scores, reverse=True)


# ---------------------------------------------------------------------------
# record_use
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_record_use_success_increments_success_count() -> None:
    store = await _make_store()
    skill_id = await store.create_skill(
        name="s", description="d", trigger_keywords=[],
        artifact_path="p", artifact_type="js", embedding=_vec(),
    )
    await store.record_use(skill_id, success=True)
    await store.record_use(skill_id, success=True)

    skill = await store.by_id(skill_id)
    assert skill is not None
    assert skill.success_count == 2
    assert skill.failure_count == 0


@pytest.mark.asyncio
async def test_record_use_failure_increments_failure_count() -> None:
    store = await _make_store()
    skill_id = await store.create_skill(
        name="s", description="d", trigger_keywords=[],
        artifact_path="p", artifact_type="js", embedding=_vec(),
    )
    await store.record_use(skill_id, success=False)

    skill = await store.by_id(skill_id)
    assert skill is not None
    assert skill.failure_count == 1
    assert skill.success_count == 0


# ---------------------------------------------------------------------------
# list_all
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_list_all_returns_all_skills() -> None:
    store = await _make_store()
    for i in range(3):
        await store.create_skill(
            name=f"skill-{i}", description=f"desc {i}", trigger_keywords=[],
            artifact_path=f"p{i}", artifact_type="js", embedding=_vec(0.1 * (i + 1)),
        )

    all_skills = await store.list_all()
    assert len(all_skills) == 3


# ---------------------------------------------------------------------------
# FTS search
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_fts_search_returns_matching_skills() -> None:
    store = await _make_store()

    skill_id = await store.create_skill(
        name="github-prs",
        description="List open pull requests in a GitHub repository",
        trigger_keywords=["pr", "pull request", "github"],
        artifact_path="p1",
        artifact_type="shell",
        embedding=_vec(0.5),
    )
    await store.create_skill(
        name="calc",
        description="Open the calculator app",
        trigger_keywords=["calculate", "math"],
        artifact_path="p2",
        artifact_type="macro",
        embedding=_vec(0.6),
    )

    results = await store.fts_search("pull request github", k=10)
    assert any(r.skill.id == skill_id for r in results)


# ---------------------------------------------------------------------------
# Regression: reconcile_with_filesystem uses async embed (no run_until_complete)
# ---------------------------------------------------------------------------


# ---------------------------------------------------------------------------
# Migration pattern tests
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_schema_version_is_current_after_fresh_open() -> None:
    """Fresh open must produce schema_version == _SCHEMA_VERSION (currently 2)."""
    from echo_brain.context.procedural import _SCHEMA_VERSION

    store = await _make_store()
    conn = store._memory_conn
    assert conn is not None
    row = conn.execute("SELECT version FROM schema_version").fetchone()
    assert row is not None
    assert int(row["version"]) == _SCHEMA_VERSION


@pytest.mark.asyncio
async def test_schema_version_idempotent_on_reopen() -> None:
    """Re-initialising must keep version == _SCHEMA_VERSION without error."""
    from echo_brain.context.procedural import _SCHEMA_VERSION

    store = await _make_store()
    await store.initialise()
    conn = store._memory_conn
    assert conn is not None
    row = conn.execute("SELECT version FROM schema_version").fetchone()
    assert row is not None
    assert int(row["version"]) == _SCHEMA_VERSION


@pytest.mark.asyncio
async def test_simulated_v3_migration_runs_once_and_bumps_version() -> None:
    """Monkeypatching _MIGRATIONS with a no-op v3 must apply it exactly once."""
    import echo_brain.context.procedural as proc_mod

    original = dict(proc_mod._MIGRATIONS)
    v3_run_count = 0

    def _post_v3(conn: object) -> None:
        nonlocal v3_run_count
        v3_run_count += 1

    try:
        proc_mod._MIGRATIONS[3] = ("-- no-op v3\n", _post_v3)
        proc_mod._SCHEMA_VERSION = 3

        store = ProceduralStore(path=":memory:")
        await store.initialise()

        conn = store._memory_conn
        assert conn is not None
        row = conn.execute("SELECT version FROM schema_version").fetchone()
        assert row is not None
        assert int(row["version"]) == 3
        assert v3_run_count == 1

        await store.initialise()
        assert v3_run_count == 1, "v3 must not re-run on second open"

    finally:
        proc_mod._MIGRATIONS.clear()
        proc_mod._MIGRATIONS.update(original)
        proc_mod._SCHEMA_VERSION = max(original)


# ---------------------------------------------------------------------------
# FTS5 rowid indexed lookup tests
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_fts_rowid_stored_on_skills_row() -> None:
    """fts_rowid column in skills row must be non-NULL after create_skill."""
    store = await _make_store()
    skill_id = await store.create_skill(
        name="test-skill",
        description="A test skill for the rowid column check",
        trigger_keywords=["test"],
        artifact_path="p",
        artifact_type="js",
        embedding=_vec(0.5),
    )

    conn = store._memory_conn
    assert conn is not None
    row = conn.execute(
        "SELECT fts_rowid FROM skills WHERE id = ?", (skill_id,)
    ).fetchone()
    assert row is not None
    assert row["fts_rowid"] is not None


@pytest.mark.asyncio
async def test_fts_search_indexed_lookup_no_full_scan() -> None:
    """EXPLAIN QUERY PLAN must use idx_skills_fts_rowid (not a raw table scan of skills).

    ``SCAN SKILLS_FTS VIRTUAL TABLE`` is the expected FTS5 scan; the critical
    check is that the join onto ``skills`` uses the UNIQUE index.
    """
    store = await _make_store()
    await store.create_skill(
        name="github-prs",
        description="List open pull requests in a GitHub repository",
        trigger_keywords=["pr", "github"],
        artifact_path="p1",
        artifact_type="shell",
        embedding=_vec(0.5),
    )

    conn = store._memory_conn
    assert conn is not None

    plan_rows = conn.execute(
        "EXPLAIN QUERY PLAN "
        "SELECT s.* "
        "FROM skills_fts "
        "JOIN skills s ON s.fts_rowid = skills_fts.rowid "
        "WHERE skills_fts MATCH 'pull*'"
    ).fetchall()

    plan_text = " ".join(str(r[3]) for r in plan_rows).upper()
    assert "IDX_SKILLS_FTS_ROWID" in plan_text, (
        f"Expected index idx_skills_fts_rowid in query plan, got: {plan_text!r}"
    )


@pytest.mark.asyncio
async def test_fts_search_returns_correct_ids_with_1000_rows() -> None:
    """Perf-smoke: FTS search over 1000 skills must return the target skill."""
    store = await _make_store()

    for i in range(999):
        v = _similar_vec(_vec(0.5), noise=float(i + 1) * 0.0001)
        await store.create_skill(
            name=f"skill-{i}",
            description=f"Generic skill number {i} about topic {i % 50}",
            trigger_keywords=[f"keyword{i}"],
            artifact_path=f"p{i}",
            artifact_type="js",
            embedding=v,
        )

    target_id = await store.create_skill(
        name="ultramarathon-tracker",
        description="Track ultramarathon race registrations and results",
        trigger_keywords=["ultramarathon", "race", "running"],
        artifact_path="p_target",
        artifact_type="shell",
        embedding=_vec(0.9),
    )

    results = await store.fts_search("ultramarathon race", k=5)
    found_ids = {r.skill.id for r in results}
    assert target_id in found_ids, (
        f"Target skill not found in FTS results over 1000 rows: {found_ids}"
    )


# ---------------------------------------------------------------------------
# FTS rowid collision handling
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_fts_rowid_collision_handling() -> None:
    """Hash collision on fts_rowid must not corrupt the DB; first skill wins."""
    import hashlib

    store = ProceduralStore(path=":memory:")
    await store.initialise()

    conn = store._memory_conn
    assert conn is not None

    id1 = "bbbbcccc-0000-0000-0000-000000000001"
    rowid1 = int(hashlib.md5(id1.encode()).hexdigest(), 16) & 0x7FFFFFFF

    from datetime import datetime, timezone
    now = datetime.now(tz=timezone.utc).isoformat()

    with conn:
        conn.execute(
            "INSERT INTO skills "
            "(id, name, description, trigger_keywords, artifact_path, "
            " artifact_type, success_count, failure_count, created_at, "
            " last_used_at, embedding_model_id, fts_rowid) "
            "VALUES (?, ?, ?, ?, ?, ?, 0, 0, ?, NULL, NULL, ?)",
            (id1, "skill-one", "First skill about robots", "[]", "p1", "js", now, rowid1),
        )
        conn.execute(
            "INSERT OR REPLACE INTO skills_fts (rowid, description) VALUES (?, ?)",
            (rowid1, "First skill about robots"),
        )

    id2 = "bbbbcccc-0000-0000-0000-000000000002"
    try:
        with conn:
            conn.execute(
                "INSERT INTO skills "
                "(id, name, description, trigger_keywords, artifact_path, "
                " artifact_type, success_count, failure_count, created_at, "
                " last_used_at, embedding_model_id, fts_rowid) "
                "VALUES (?, ?, ?, ?, ?, ?, 0, 0, ?, NULL, NULL, ?)",
                (id2, "skill-two", "Second skill about robots", "[]", "p2", "js", now, rowid1),
            )
    except Exception:
        pass

    results = await store.fts_search("robots", k=5)
    found_ids = {r.skill.id for r in results}
    assert id1 in found_ids, "First skill must be findable via FTS after collision attempt"


# ---------------------------------------------------------------------------
# reconcile_with_filesystem
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_reconcile_with_filesystem_awaits_embedder(tmp_path: "Path") -> None:
    """Embedder.embed must be awaited (not run_until_complete) during reconcile.

    Verifies:
    - embedder.embed call count > 0 for a new skill manifest.
    - The stored skill vector is non-zero (i.e. the embed result was used).
    """
    from unittest.mock import AsyncMock

    store = await _make_store()

    # Build a minimal skills directory with one manifest
    skill_dir = tmp_path / "my-skill"
    skill_dir.mkdir()
    manifest = {
        "name": "my-skill",
        "description": "A test skill for reconcile",
        "trigger_keywords": ["test", "skill"],
        "artifact_type": "js",
    }
    (skill_dir / "manifest.json").write_text(__import__("json").dumps(manifest))

    # Fake embedder: returns a known non-zero vector and counts calls
    known_vec = _vec(0.42)
    embed_call_count = 0

    async def _fake_embed(text: str, kind: str = "skill") -> list[float]:
        nonlocal embed_call_count
        embed_call_count += 1
        return known_vec

    fake_embedder = AsyncMock()
    fake_embedder.embed = _fake_embed

    await store.reconcile_with_filesystem(tmp_path, embedder=fake_embedder)

    # embedder.embed must have been awaited at least once
    assert embed_call_count >= 1, (
        "embedder.embed was not called - reconcile failed to embed the new skill"
    )

    # The stored vector must be non-zero (not all 0.0)
    skills = await store.list_all()
    assert len(skills) == 1
    skill_id = skills[0].id

    # Retrieve via vector search with the known_vec - should find the skill
    results = await store.vector_search(known_vec, k=5)
    found_ids = {r.skill.id for r in results}
    assert skill_id in found_ids, (
        "Skill was stored with a zero vector - embed result was not applied"
    )
