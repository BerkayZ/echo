"""Top-level workdir indexer orchestrating filesystem scan, chunking, L0/L1 generation, and storage.

WorkdirIndexer ties together:
  - walker.py        - filesystem scan + file-type detection
  - chunker.py       - type-aware text splitting
  - layers.py        - L0 abstract + L1 overview generation (Haiku)
  - store.py         - SQLite persistence (workdir_files + workdir_chunks)
  - ignore.py        - IgnoreMatcher layered ignore rules
  - cost_estimator.py - pre-flight USD estimate + cap check

RPC entry points (called from rpc/server.py):
  - sync_batch        - main indexing pipeline
  - retrieve          - vector search across L0 embeddings
  - pending_changes   - filter raw Swift FSEvent paths
  - estimate_sync_cost - pure cost estimate
  - reload_ignore     - recompile IgnoreMatcher + purge newly-ignored files

Exception isolation: a single failing file does not abort the whole batch.
Pre-flight cap check: if would_exceed and not force, raises WorkdirOverCapError
BEFORE any Bedrock calls (no partial spend on rejection).

Security:
  - sync_batch validates all caller-provided paths against workdir root
    (WorkdirOutOfScopeError raised for any violation - fail-closed).
  - reload_ignore purges newly-ignored files from the DB.
  - initialize no longer writes .echoignore (Swift settings pane owns this).
"""
from __future__ import annotations

import asyncio
import logging
from collections.abc import Callable, Awaitable
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, TYPE_CHECKING

from echo_brain.workdir.ignore import IgnoreMatcher
from echo_brain.workdir.store import WorkdirStore
from echo_brain.workdir.walker import scan_workdir, WorkdirFileInfo
from echo_brain.workdir.chunker import chunk_file
from echo_brain.workdir.hasher import sha256_normalized
from echo_brain.workdir.layers import generate_l0_abstract, generate_l1_overview
from echo_brain.workdir.cost_estimator import (
    estimate_batch,
    check_against_cap,
    WorkdirBatchEstimate,
)

if TYPE_CHECKING:
    from echo_brain.llm.bedrock import BedrockClient
    from echo_brain.context.embeddings import TitanEmbedder

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Domain errors
# ---------------------------------------------------------------------------


class WorkdirOverCapError(Exception):
    """Raised by sync_batch when the estimated cost would exceed the spend cap.

    Attributes:
        reason:   Human-readable explanation (from SpendTracker.should_prompt_user).
        estimate: The WorkdirBatchEstimate that triggered the check.
    """

    def __init__(self, reason: str, estimate: WorkdirBatchEstimate) -> None:
        super().__init__(reason)
        self.reason = reason
        self.estimate = estimate


class WorkdirOutOfScopeError(Exception):
    """Raised when a caller-provided path is outside the workdir root.

    sync_batch is fail-closed on path-escape attempts: the whole batch is
    refused rather than silently skipping the offending path, so the caller
    learns of the bug/attack rather than getting partial results.

    Attributes:
        bad_path: The violating path (string).
        workdir:  The workdir root (string).
    """

    def __init__(self, bad_path: str, workdir: str) -> None:
        super().__init__(
            f"Path {bad_path!r} is outside workdir {workdir!r}; "
            "refusing to index (defense in depth)."
        )
        self.bad_path = bad_path
        self.workdir = workdir


# ---------------------------------------------------------------------------
# Result dataclasses
# ---------------------------------------------------------------------------


@dataclass(slots=True)
class SyncBatchResult:
    """Result of a sync_batch call.

    Attributes:
        indexed:         Number of files successfully indexed.
        skipped:         Number of files skipped (sha256 unchanged).
        failed:          List of file paths that failed (logged individually).
        embed_calls_used: Number of Titan embed calls made in this batch.
    """

    indexed: int
    skipped: int
    failed: list[str] = field(default_factory=list)
    embed_calls_used: int = 0


@dataclass(slots=True)
class WorkdirRetrievalHit:
    """One result from retrieve().

    Attributes:
        file_path:   Absolute path to the source file.
        rel_path:    Relative path within the workdir (for display).
        l0_abstract: Short ~100-token abstract of the file.
        l1_overview: ~1500-token structured overview (purpose/sections/refs).
        chunk_text:  The specific chunk text that matched the query.
        similarity:  Cosine similarity score (0.0-1.0).
        chunk_index: Zero-based chunk index within the file.
    """

    file_path: str
    rel_path: str
    l0_abstract: str
    l1_overview: str
    chunk_text: str
    similarity: float
    chunk_index: int


# ---------------------------------------------------------------------------
# WorkdirIndexer
# ---------------------------------------------------------------------------


class WorkdirIndexer:
    """Top-level workdir indexing orchestrator.

    Owns no persistent state - delegates to WorkdirStore (SQLite),
    IgnoreMatcher, BedrockClient (Haiku calls), and TitanEmbedder.

    Usage::

        indexer = WorkdirIndexer(
            workdir=Path("/Users/alice/myproject"),
            store=await get_workdir_store(),
            ignore_matcher=IgnoreMatcher(workdir=...),
            bedrock=BedrockClient(),
            embedder=TitanEmbedder(),
        )
        await indexer.initialize()
        result = await indexer.sync_batch(None)   # full reindex
    """

    def __init__(
        self,
        workdir: Path,
        *,
        store: WorkdirStore,
        ignore_matcher: IgnoreMatcher,
        bedrock: "BedrockClient",
        embedder: "TitanEmbedder",
        spend_tracker: Any | None = None,
        max_file_size_bytes: int = 1_048_576,
    ) -> None:
        self._workdir = workdir.resolve()
        self._store = store
        self._ignore = ignore_matcher
        self._bedrock = bedrock
        self._embedder = embedder
        self._spend_tracker = spend_tracker
        self._max_file_size_bytes = max_file_size_bytes

    # ------------------------------------------------------------------
    # Lifecycle
    # ------------------------------------------------------------------

    async def initialize(self) -> None:
        """Ensure store is ready; recompile ignore matcher.

        The brain does not write .echoignore on initialize.
        File-system writes to the workdir are owned by the Swift settings pane
        (via the create_default_echoignore RPC handler).  The brain only reads
        from .gitignore and .echoignore.
        """
        await self._store.initialize()
        await asyncio.to_thread(self._ignore.reload)
        logger.info("indexer.initialize done workdir=%s", self._workdir)

    async def reload_ignore(self) -> list[str]:
        """Reload .gitignore + .echoignore; purge newly-ignored files from store.

        Actively deletes newly-ignored paths from the DB so that stale
        L0/L1 overviews (potentially containing secrets) do not persist.

        Embedding cache note: the TitanEmbedder cache is keyed by
        sha256(model_id + text), not by file path.  The cache contains only
        vectors, not the original text.  Purging it by file path is not
        possible and also unnecessary - the cache cannot be queried by content
        directly, only during embedding generation.  There is zero risk of
        secret leakback via the embedding cache, so it is intentionally not
        invalidated here.

        Returns:
            List of absolute file paths that were purged from the store.
        """
        await asyncio.to_thread(self._ignore.reload)

        all_files = await self._store.list_files()
        newly_ignored: list[str] = []

        for f in all_files:
            path_str: str = f["path"]
            abs_path = Path(path_str)
            if self._ignore.matches(abs_path):
                # Delete cascades to chunks via FK in the store
                await self._store.delete_file(path_str)
                newly_ignored.append(path_str)

        if newly_ignored:
            logger.info(
                "workdir.reload_ignore: purged %d newly-ignored files from store",
                len(newly_ignored),
            )

        return newly_ignored

    # ------------------------------------------------------------------
    # pending_changes
    # ------------------------------------------------------------------

    async def pending_changes(self, raw_paths: list[str]) -> list[Path]:
        """Filter Swift FSEvent paths through IgnoreMatcher + size cap.

        Args:
            raw_paths: Absolute path strings from the Swift watcher.

        Returns:
            Absolute Path objects still eligible for indexing (exist, not
            ignored, within size cap, not binary).
        """
        result: list[Path] = []
        for path_str in raw_paths:
            path = Path(path_str)

            # Must exist and be a file
            if not path.is_file():
                continue

            # Safety: must be within workdir
            if not self._ignore.is_within_workdir(path):
                logger.debug(
                    "indexer.pending_changes outside_workdir path=%s", path
                )
                continue

            # Skip ignored paths
            if self._ignore.matches(path):
                continue

            # Size cap
            try:
                size = path.stat().st_size
            except OSError as exc:
                logger.warning(
                    "indexer.pending_changes stat_failed path=%s error=%s", path, exc
                )
                continue

            if size > self._max_file_size_bytes:
                continue

            result.append(path.resolve())

        return result

    # ------------------------------------------------------------------
    # estimate_sync_cost
    # ------------------------------------------------------------------

    async def estimate_sync_cost(self, paths: list[Path]) -> WorkdirBatchEstimate:
        """Return a pure cost estimate for the given paths.

        Does not call check_against_cap - caller is responsible.

        Args:
            paths: Absolute paths to estimate for.

        Returns:
            WorkdirBatchEstimate with per-model token counts and USD total.
        """
        return await asyncio.to_thread(estimate_batch, paths)

    # ------------------------------------------------------------------
    # sync_batch - main entry point
    # ------------------------------------------------------------------

    async def sync_batch(
        self,
        paths: list[Path] | None,
        *,
        notify_fn: Callable[[str, dict[str, Any]], Awaitable[None]] | None = None,
        force: bool = False,
    ) -> SyncBatchResult:
        """Index a batch of files or perform a full reindex.

        Pre-flight cap check fires BEFORE any Bedrock/embed calls.
        If would_exceed and not force, raises WorkdirOverCapError immediately.

        Per-file exception isolation: a single failing file is appended to
        ``result.failed`` and the batch continues.

        Args:
            paths:     List of absolute paths to index, or None for a full
                       workdir scan (uses walker.scan_workdir).
            notify_fn: Optional coroutine to receive progress notifications.
                       Receives (method, params) pairs.
            force:     If True, bypass the cap check (caller has user confirmation).

        Returns:
            SyncBatchResult with indexed/skipped/failed counts.

        Raises:
            WorkdirOverCapError: if cap would be exceeded and force=False.
        """
        if paths is None:
            file_infos = await scan_workdir(
                self._workdir,
                self._ignore,
                max_file_size_bytes=self._max_file_size_bytes,
            )
            eligible_paths = [fi.abs_path for fi in file_infos]
        else:
            # Defense-in-depth: verify every caller-provided path is inside
            # the workdir AND not ignored.  Fail-closed: refuse the whole batch on
            # any violation so the caller learns of the bug instead of silently
            # skipping.  (A partial result could mask an attack or a Swift bug.)
            from echo_brain.workdir.walker import looks_secret_bearing  # noqa: PLC0415

            bad_paths: list[str] = []
            for p in paths:
                abs_p = p.resolve() if not p.is_absolute() else p
                if not self._ignore.is_within_workdir(abs_p):
                    bad_paths.append(str(abs_p))

            if bad_paths:
                logger.warning(
                    "indexer.sync_batch path_scope_violation: %d path(s) outside workdir "
                    "workdir=%s bad_paths=%s - refusing entire batch",
                    len(bad_paths), self._workdir, bad_paths,
                )
                raise WorkdirOutOfScopeError(
                    bad_path=bad_paths[0],  # report first violator
                    workdir=str(self._workdir),
                )

            # Also drop paths the ignore matcher excludes (so path-list branch
            # respects .gitignore/.echoignore the same as the walker branch).
            # Additionally apply content-side secret scan on path-list branch.
            eligible_paths_filtered: list[Path] = []
            for p in paths:
                abs_p = p.resolve() if not p.is_absolute() else p
                if self._ignore.matches(abs_p):
                    logger.debug(
                        "indexer.sync_batch ignore_skip path=%s (ignore matcher)", abs_p
                    )
                    continue
                # Content-side secret scan on path-list branch
                try:
                    raw_sample = abs_p.read_bytes()[:8192]
                    if looks_secret_bearing(raw_sample):
                        logger.info(
                            "indexer.sync_batch secret_skip path=%s "
                            "(content matched secret pattern)",
                            abs_p,
                        )
                        continue
                except OSError as exc:
                    logger.warning(
                        "indexer.sync_batch secret_scan_read_failed path=%s error=%s (keeping)",
                        abs_p, exc,
                    )
                eligible_paths_filtered.append(abs_p)
            eligible_paths = eligible_paths_filtered

        if not eligible_paths:
            logger.info("indexer.sync_batch no eligible paths, nothing to do")
            return SyncBatchResult(indexed=0, skipped=0, failed=[], embed_calls_used=0)

        # Pre-flight cap check (before any Bedrock spend)
        if self._spend_tracker is not None and not force:
            estimate = await asyncio.to_thread(estimate_batch, eligible_paths)
            would_exceed, reason = await check_against_cap(estimate, self._spend_tracker)
            if would_exceed:
                logger.info(
                    "indexer.sync_batch over_cap estimated_usd=%.6f reason=%s",
                    estimate.estimated_usd, reason,
                )
                raise WorkdirOverCapError(reason=reason, estimate=estimate)

        indexed = 0
        skipped = 0
        failed: list[str] = []
        embed_calls_used = 0
        total = len(eligible_paths)

        # Build a fast lookup: abs_path -> WorkdirFileInfo if we did a full scan
        # For path-list mode, we need per-path stat information
        path_info_map: dict[Path, WorkdirFileInfo] = {}
        if paths is None:
            for fi in file_infos:  # type: ignore[possibly-undefined]
                path_info_map[fi.abs_path] = fi
        else:
            # Stat each provided path
            for p in eligible_paths:
                try:
                    st = p.stat()
                    from echo_brain.workdir.walker import detect_file_type  # noqa: PLC0415
                    ft = detect_file_type(p)
                    path_info_map[p] = WorkdirFileInfo(
                        abs_path=p,
                        rel_path=str(p.relative_to(self._workdir))
                        if p.is_relative_to(self._workdir)
                        else str(p),
                        size_bytes=st.st_size,
                        mtime=st.st_mtime,
                        file_type=ft,
                    )
                except (OSError, ValueError) as exc:
                    logger.warning(
                        "indexer.sync_batch stat_failed path=%s error=%s", p, exc
                    )
                    failed.append(str(p))

        for i, abs_path in enumerate(eligible_paths):
            fi = path_info_map.get(abs_path)
            if fi is None:
                # Already put in failed list above
                continue

            path_str = str(abs_path)

            try:
                # Read content
                try:
                    content = abs_path.read_text(encoding="utf-8", errors="replace")
                except OSError as exc:
                    logger.warning(
                        "indexer.sync_batch read_failed path=%s error=%s", abs_path, exc
                    )
                    failed.append(path_str)
                    await _best_effort_notify(
                        notify_fn,
                        "workdir.sync_progress",
                        {"file": path_str, "completed": i + 1, "total": total},
                    )
                    continue

                # SHA-256 dedup check
                content_sha256 = sha256_normalized(content)
                existing = await self._store.get_file(path_str)
                if existing is not None and existing.get("content_sha256") == content_sha256:
                    logger.debug("indexer.sync_batch skip_unchanged path=%s", abs_path)
                    skipped += 1
                    await _best_effort_notify(
                        notify_fn,
                        "workdir.sync_progress",
                        {"file": path_str, "completed": i + 1, "total": total},
                    )
                    continue

                # Generate L0 + L1 (Haiku calls)
                l0 = await generate_l0_abstract(
                    bedrock=self._bedrock,
                    file_path=path_str,
                    file_content=content,
                    spend_tracker=self._spend_tracker,
                )
                l1 = await generate_l1_overview(
                    bedrock=self._bedrock,
                    file_path=path_str,
                    file_content=content,
                    spend_tracker=self._spend_tracker,
                )

                # Chunk the content
                chunks = chunk_file(content, fi.file_type)

                # Upsert file record
                await self._store.upsert_file(
                    path=path_str,
                    content_sha256=content_sha256,
                    size_bytes=fi.size_bytes,
                    mtime=fi.mtime,
                    file_type=fi.file_type,
                    sync_status="indexed",
                    l0_abstract=l0,
                    l1_overview=l1,
                )

                # Delete old chunks (re-embed with fresh content)
                await self._store.delete_chunks_for_file(path_str)

                # Embed each chunk and upsert
                for chunk in chunks:
                    try:
                        vec = await self._embedder.embed(chunk.text, kind="skill")
                        embed_calls_used += 1
                        await self._store.upsert_chunk(
                            file_path=path_str,
                            chunk_index=chunk.index,
                            text=chunk.text,
                            embedding=vec,
                            token_count=chunk.token_count,
                        )
                    except Exception as chunk_exc:  # non-fatal: individual chunk failure
                        logger.warning(
                            "indexer.sync_batch chunk_embed_failed path=%s chunk=%d error=%s",
                            abs_path, chunk.index, chunk_exc,
                        )

                indexed += 1
                logger.info("indexer.sync_batch indexed path=%s chunks=%d", abs_path, len(chunks))

            except Exception as exc:  # broad: isolate per-file failures from the batch
                # Non-fatal: log and continue - caller sees path in failed list.
                logger.warning(
                    "indexer.sync_batch file_failed path=%s error=%s: %s",
                    abs_path, type(exc).__name__, exc,
                )
                failed.append(path_str)
                # Mark as failed in the store if we have a record
                try:
                    await self._store.upsert_file(
                        path=path_str,
                        content_sha256="",
                        size_bytes=fi.size_bytes,
                        mtime=fi.mtime,
                        file_type=fi.file_type,
                        sync_status="failed",
                    )
                except Exception:  # non-fatal: store write failure on already-failed file
                    pass

            await _best_effort_notify(
                notify_fn,
                "workdir.sync_progress",
                {"file": path_str, "completed": i + 1, "total": total},
            )

        logger.info(
            "indexer.sync_batch done indexed=%d skipped=%d failed=%d embed_calls=%d",
            indexed, skipped, len(failed), embed_calls_used,
        )
        return SyncBatchResult(
            indexed=indexed,
            skipped=skipped,
            failed=failed,
            embed_calls_used=embed_calls_used,
        )

    # ------------------------------------------------------------------
    # retrieve
    # ------------------------------------------------------------------

    async def retrieve(
        self,
        query: str,
        query_embedding: list[float] | None = None,
        k: int = 8,
    ) -> list[WorkdirRetrievalHit]:
        """Vector search across chunk embeddings; return top-k hits.

        If *query_embedding* is supplied (e.g. reused from the agent turn),
        no extra embed call is made (zero cost).  Otherwise, embeds *query*
        via TitanEmbedder (counts against embed budget).

        Args:
            query:           Query text (used for embedding if not provided).
            query_embedding: Pre-computed 1536-dim query vector, or None.
            k:               Number of top results to return (default 8).

        Returns:
            List of WorkdirRetrievalHit sorted by descending similarity.
        """
        if query_embedding is None:
            query_embedding = await self._embedder.embed(query, kind="foreground")

        raw_hits = await self._store.vector_search(query_embedding, k=k)

        hits: list[WorkdirRetrievalHit] = []
        for raw in raw_hits:
            file_path = raw["file_path"]
            # Build rel_path from file_path and workdir
            try:
                rel_path = str(Path(file_path).relative_to(self._workdir))
            except ValueError:
                rel_path = file_path  # outside workdir - use absolute as fallback

            hits.append(
                WorkdirRetrievalHit(
                    file_path=file_path,
                    rel_path=rel_path,
                    l0_abstract=raw.get("l0_abstract", ""),
                    l1_overview=raw.get("l1_overview", ""),
                    chunk_text=raw.get("text", ""),
                    similarity=float(raw.get("similarity", 0.0)),
                    chunk_index=int(raw.get("chunk_index", 0)),
                )
            )

        logger.info("indexer.retrieve query=%r k=%d hits=%d", query[:40], k, len(hits))
        return hits


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


async def _best_effort_notify(
    notify_fn: Callable[[str, dict[str, Any]], Awaitable[None]] | None,
    method: str,
    params: dict[str, Any],
) -> None:
    """Fire a notification; swallow all errors (never break the indexer)."""
    if notify_fn is None:
        return
    try:
        await notify_fn(method, params)
    except Exception as exc:  # non-fatal: notification failure must not stop indexing
        logger.debug("indexer.notify_failed method=%s error=%s", method, exc)
