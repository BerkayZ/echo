"""WorkdirIndex - semantic index for the user's working directory.

L0/L1/L2 hierarchical context layer for retrieval.

Exported symbols:
  WorkdirStore      - SQLite persistence (store.py)
  SummaryGenerator  - namespace alias for L0/L1 generator functions (layers.py)
  IgnoreMatcher     - layered .gitignore/.echoignore matcher (ignore.py)
  CostEstimator     - pre-flight USD batch estimator (cost_estimator.py)
"""
from __future__ import annotations

from echo_brain.workdir.store import WorkdirStore, get_workdir_store
from echo_brain.workdir.layers import generate_l0_abstract, generate_l1_overview
from echo_brain.workdir.ignore import IgnoreMatcher
from echo_brain.workdir.cost_estimator import WorkdirBatchEstimate, estimate_batch, check_against_cap
from echo_brain.workdir.indexer import WorkdirIndexer, WorkdirOverCapError, WorkdirOutOfScopeError, SyncBatchResult, WorkdirRetrievalHit
from echo_brain.workdir.walker import WorkdirFileInfo, detect_file_type, looks_secret_bearing, scan_workdir
from echo_brain.workdir.chunker import Chunk, chunk_file

# SummaryGenerator is a namespace alias - callers use:
#   from echo_brain.workdir import SummaryGenerator
#   SummaryGenerator.generate_l0_abstract(...)
# or import the functions directly.


class SummaryGenerator:
    """Namespace grouping L0 and L1 generation functions.

    Not meant to be instantiated. Import the callables directly for
    normal use; this class exists so callers can write
    ``from echo_brain.workdir import SummaryGenerator`` and access
    ``SummaryGenerator.generate_l0_abstract`` via attribute lookup.
    """

    generate_l0_abstract = staticmethod(generate_l0_abstract)
    generate_l1_overview = staticmethod(generate_l1_overview)


# CostEstimator namespace alias (same pattern)
class CostEstimator:
    """Namespace grouping cost-estimation functions."""

    estimate_batch = staticmethod(estimate_batch)
    check_against_cap = staticmethod(check_against_cap)
    WorkdirBatchEstimate = WorkdirBatchEstimate


__all__ = [
    "WorkdirStore",
    "get_workdir_store",
    "SummaryGenerator",
    "IgnoreMatcher",
    "CostEstimator",
    "WorkdirBatchEstimate",
    "estimate_batch",
    "check_against_cap",
    "generate_l0_abstract",
    "generate_l1_overview",
    "WorkdirIndexer",
    "WorkdirOverCapError",
    "WorkdirOutOfScopeError",
    "SyncBatchResult",
    "WorkdirRetrievalHit",
    "WorkdirFileInfo",
    "detect_file_type",
    "looks_secret_bearing",
    "scan_workdir",
    "Chunk",
    "chunk_file",
]
