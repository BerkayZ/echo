"""Tests for the "## Workdir context" section in prompt assembly.

Coverage:
  - test_assemble_injects_workdir_section_when_hits_present
  - test_assemble_omits_workdir_section_when_no_hits
  - test_assemble_trims_workdir_when_over_budget
  - test_assemble_lists_top5_paths_even_if_l1_trimmed
"""
from __future__ import annotations

from echo_brain.context.engine import AssembledContext
from echo_brain.llm.prompt_assembly import (
    _WORKDIR_SECTION_BUDGET_TOKENS,
    _render_workdir_block,
    assemble,
)
from echo_brain.workdir.indexer import WorkdirRetrievalHit


def _hit(
    path: str,
    *,
    l1: str = "L1 overview text.",
    l0: str = "L0 abstract text.",
    similarity: float = 0.8,
    chunk_index: int = 0,
) -> WorkdirRetrievalHit:
    return WorkdirRetrievalHit(
        file_path=path,
        rel_path=path.split("/")[-1],
        l0_abstract=l0,
        l1_overview=l1,
        chunk_text="chunk",
        similarity=similarity,
        chunk_index=chunk_index,
    )


def _ctx_with_workdir(hits: list[WorkdirRetrievalHit]) -> AssembledContext:
    return AssembledContext(
        conversation_id="conv-w",
        episodic_turns=[],
        conversation_summary=None,
        retrieved_items=[],
        skill_suggestions=[],
        soul_doc=None,
        screen_summary=None,
        workdir_hits=hits,
    )


# ---------------------------------------------------------------------------
# Test 5: section appears when hits are present, with top-3 L1s verbatim
# ---------------------------------------------------------------------------


def test_assemble_injects_workdir_section_when_hits_present() -> None:
    """phase=3 prompt must contain "## Workdir context" + top-3 L1 overviews verbatim."""
    overviews = [
        "# idea.md\n## Purpose\nA crisp idea about retrieval.",
        "# auth.py\n## Purpose\nHandles OAuth flow.",
        "# arch.md\n## Purpose\nSystem architecture overview.",
        "# README.md\n## Purpose\nProject readme.",
        "# settings.json\n## Purpose\nConfig file.",
    ]
    hits = [
        _hit("/wd/notes/idea.md", l1=overviews[0], similarity=0.95),
        _hit("/wd/src/auth.py", l1=overviews[1], similarity=0.90),
        _hit("/wd/docs/arch.md", l1=overviews[2], similarity=0.85),
        _hit("/wd/README.md", l1=overviews[3], similarity=0.80),
        _hit("/wd/config/settings.json", l1=overviews[4], similarity=0.70),
    ]

    out = assemble(
        user_message="explain the auth flow",
        last_n_turns=[],
        tools_phase=3,
        assembled_context=_ctx_with_workdir(hits),
    )
    system_text = out["system"][0]["text"]

    assert "## Workdir context" in system_text
    assert "### Top files" in system_text
    # Top-5 paths visible
    for p in (
        "/wd/notes/idea.md",
        "/wd/src/auth.py",
        "/wd/docs/arch.md",
        "/wd/README.md",
        "/wd/config/settings.json",
    ):
        assert p in system_text, f"missing path {p}"
    # Top-3 L1 overviews verbatim
    assert "### File overviews (top 3)" in system_text
    for ov in overviews[:3]:
        assert ov in system_text, f"missing verbatim L1: {ov!r}"
    # 4th and 5th L1s should NOT appear verbatim (only paths)
    assert overviews[3] not in system_text
    assert overviews[4] not in system_text


# ---------------------------------------------------------------------------
# Test 6: no hits → no section at all
# ---------------------------------------------------------------------------


def test_assemble_omits_workdir_section_when_no_hits() -> None:
    """When workdir_hits is empty, the prompt must NOT contain "## Workdir context"."""
    out = assemble(
        user_message="any",
        last_n_turns=[],
        tools_phase=3,
        assembled_context=_ctx_with_workdir([]),
    )
    system_text = out["system"][0]["text"]

    assert "## Workdir context" not in system_text


# ---------------------------------------------------------------------------
# Test 7: huge L1s get trimmed down the fallback ladder
# ---------------------------------------------------------------------------


def test_assemble_trims_workdir_when_over_budget() -> None:
    """If L1 overviews would blow the section budget, fall back to top-2 → top-1.

    Strategy: each L1 is sized so that 3 fit > budget but 1 or 2 fit ≤ budget.
    With _WORKDIR_SECTION_BUDGET_TOKENS = 4000 and ~ 4 chars/token, 16000 chars
    is the section ceiling. Make each L1 ~7000 chars (~1750 tokens):
      - top-3 → 3 * 1750 = 5250 tokens (over budget)
      - top-2 → 3500 tokens + header (under budget)
    """
    big_chunk = "Lorem ipsum dolor sit amet. " * 250  # ~7000 chars / ~1750 tokens
    hits = [
        _hit(f"/wd/big{i}.md", l1=big_chunk + f"\nMARKER{i}", similarity=1.0 - 0.01 * i)
        for i in range(5)
    ]

    out = assemble(
        user_message="x",
        last_n_turns=[],
        tools_phase=3,
        assembled_context=_ctx_with_workdir(hits),
    )
    system_text = out["system"][0]["text"]

    # Section still present
    assert "## Workdir context" in system_text
    # All 5 paths still in the Top-files list
    for i in range(5):
        assert f"/wd/big{i}.md" in system_text

    # Fewer than 3 L1 overviews made it (trimmed).  Marker count is a clean proxy.
    marker_count = sum(1 for i in range(5) if f"MARKER{i}" in system_text)
    assert marker_count < 3, (
        f"expected trim from top-3 down; got {marker_count} L1 overviews in prompt"
    )
    # And the header reflects what was kept
    assert ("### File overviews (top 2)" in system_text
            or "### File overviews (top 1)" in system_text
            or "### File overviews (top 3)" not in system_text)


# ---------------------------------------------------------------------------
# Test 8: top-5 path list remains even when L1 budget collapses to top-1
# ---------------------------------------------------------------------------


def test_assemble_lists_top5_paths_even_if_l1_trimmed() -> None:
    """When L1 budget squeezes to top-1, the Top files list must still show 5 paths."""
    # Each L1 ~ 12000 chars (~3000 tokens) - two together blow the 4000 budget.
    huge = "ZZZ " * 3000  # ~12000 chars / ~3000 tokens
    hits = [
        _hit(f"/wd/huge{i}.md", l1=huge + f"\nMARK{i}", similarity=1.0 - 0.01 * i)
        for i in range(5)
    ]

    out = assemble(
        user_message="x",
        last_n_turns=[],
        tools_phase=3,
        assembled_context=_ctx_with_workdir(hits),
    )
    system_text = out["system"][0]["text"]

    # All 5 paths present
    for i in range(5):
        assert f"/wd/huge{i}.md" in system_text, f"missing path /wd/huge{i}.md"

    # At most ONE L1 overview verbatim (fallback ladder bottomed out).
    mark_count = sum(1 for i in range(5) if f"MARK{i}" in system_text)
    assert mark_count <= 1, (
        f"expected ≤ 1 L1 overview after deep trim; got {mark_count}"
    )


# ---------------------------------------------------------------------------
# Smoke: the direct renderer respects budget
# ---------------------------------------------------------------------------


def test_render_workdir_block_under_budget_for_top3_small() -> None:
    """Sanity: small L1s keep all top-3 overviews in the block."""
    hits = [
        _hit(f"/wd/f{i}.md", l1=f"Small overview {i}.")
        for i in range(5)
    ]
    block = _render_workdir_block(hits)
    assert "## Workdir context" in block
    assert "### File overviews (top 3)" in block
    # Estimate is under the budget
    assert len(block) // 4 <= _WORKDIR_SECTION_BUDGET_TOKENS
