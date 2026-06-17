"""Pytest parametrized harness for the eval suite.

Each YAML file under brain/evals/cases/ becomes one pytest test case.
These tests run as part of the normal `python -m pytest -q` invocation
and are picked up by CI automatically.

Design decisions:
- Pure in-process mocks: no real Bedrock, no real Swift tools.
- Each test is fully isolated (fresh EpisodicStore per case).
- run_case() is async; pytest-asyncio drives it.
- Results are collected into a session-scoped list; a summary is printed
  after all eval cases finish (visible with pytest -s or -v).

Run just evals:
    python -m pytest brain/tests/evals/ -v -s

Run all tests (CI):
    python -m pytest -q
"""
from __future__ import annotations

from pathlib import Path
from typing import Any

import pytest

# ---------------------------------------------------------------------------
# Locate cases
# ---------------------------------------------------------------------------

_CASES_DIR = Path(__file__).parent.parent.parent / "evals" / "cases"


def _discover_case_paths() -> list[Path]:
    return sorted(_CASES_DIR.glob("*.yaml"))


# ---------------------------------------------------------------------------
# Session-scoped results accumulator
# ---------------------------------------------------------------------------


@pytest.fixture(scope="session")
def eval_results_store() -> list[Any]:
    """Shared list that collects EvalResult objects across all eval tests."""
    return []


# ---------------------------------------------------------------------------
# Per-case parametrized test
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "case_path",
    _discover_case_paths(),
    ids=[p.stem for p in _discover_case_paths()],
)
@pytest.mark.asyncio
async def test_eval_case(case_path: Path, eval_results_store: list[Any]) -> None:
    """Run one eval case and assert it passes.

    Failure messages are descriptive enough for CI: they include the
    exact expectation that failed and the actual final_text.
    """
    from evals.runner import load_case, run_case, EvalResult

    case = load_case(case_path)
    result: EvalResult = await run_case(case)

    # Store for tabular summary
    eval_results_store.append(result)

    # Cases marked PENDING haven't had their implementation land yet.
    # Treat PENDING as a skip rather than a failure so CI stays green during
    # the parallel implementation window.
    if result.pending:
        pytest.skip(
            f"Eval case '{case.id}' is PENDING: not yet implemented"
        )

    assert result.passed, (
        f"\n\nEval case '{case.id}' FAILED\n"
        f"Description: {case.description.strip()}\n"
        f"Failure: {result.failure_reason}\n"
        f"final_text: {result.final_text!r}\n"
        f"tool_call_count: {result.tool_call_count}\n"
    )


# ---------------------------------------------------------------------------
# Session-end summary
# ---------------------------------------------------------------------------


@pytest.fixture(autouse=True, scope="session")
def _print_eval_summary(eval_results_store: list[Any]) -> Any:
    """After all eval tests complete, print a tabular summary."""
    yield
    if eval_results_store:
        from evals.runner import print_summary
        print_summary(eval_results_store)
