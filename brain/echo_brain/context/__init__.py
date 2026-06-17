"""echo_brain.context - hybrid memory and retrieval subsystem.

Submodules:
- engine.py - main orchestrator
- episodic.py - conversation transcripts in SQLite
- semantic.py - facts/preferences in SQLite + sqlite-vec
- procedural.py - learned skills/macros
- retrieval.py - hybrid BM25 + vector search
- summarizer.py - rolling summarization with Claude Haiku
"""
from __future__ import annotations


class RetrievalError(Exception):
    """Raised when a retrieval operation fails."""
