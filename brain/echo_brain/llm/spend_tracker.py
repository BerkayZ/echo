"""Monthly Bedrock spend tracker.

SpendTracker
------------
Tracks month-to-date Bedrock cost in a small SQLite DB at
``~/Library/Application Support/Echo/memory/spend.db``.

Schema (migration-disciplined):
    monthly_spend(month_yyyymm TEXT PK, total_usd REAL, request_count INT,
                  last_updated TIMESTAMP)

Each new calendar month gets a fresh row (old rows are kept for audit).
Reset semantics: ``reset_month()`` deletes the current month row only.

Thread-safety: asyncio.Lock serialises all mutations.

Cap wiring:
- ``should_hard_stop()``    True if MTD >= 110% of cap.
- ``should_prompt_user()``  (True, reason) if estimated cost would push MTD
                             over 100% of cap.
- ``pre_flight_estimate()`` conservative USD estimate for a Bedrock turn.

Pricing constants (verify at deploy - public US-East-1 Bedrock on-demand
rates as of 2026-05-24, from https://aws.amazon.com/bedrock/pricing/):
    Claude Sonnet 4.x   input $3.00 / 1M tokens, output $15.00 / 1M tokens
    Claude Haiku 4.x    input $0.80 / 1M tokens, output $4.00 / 1M tokens
    Titan Embed v2      $0.02 / 1M tokens (input only; no output charge)

All amounts are in USD.
"""
from __future__ import annotations

import asyncio
import logging
import pathlib
import sqlite3
from datetime import datetime, timezone
from typing import Any

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Pricing constants: verify at deploy.
# Public Bedrock on-demand rates (USD) as of 2026-05-24.
# Source: https://aws.amazon.com/bedrock/pricing/
# ---------------------------------------------------------------------------

# Claude Sonnet 4.x (cross-region inference profile)
_SONNET_INPUT_PER_TOKEN = 3.00 / 1_000_000   # $3.00 per 1M input tokens
_SONNET_OUTPUT_PER_TOKEN = 15.00 / 1_000_000  # $15.00 per 1M output tokens

# Claude Haiku 4.x
_HAIKU_INPUT_PER_TOKEN = 0.80 / 1_000_000    # $0.80 per 1M input tokens
_HAIKU_OUTPUT_PER_TOKEN = 4.00 / 1_000_000   # $4.00 per 1M output tokens

# Titan Embeddings v2 (input-only billing)
_TITAN_EMBED_PER_TOKEN = 0.02 / 1_000_000    # $0.02 per 1M tokens

# Assumed output for pre-flight estimation when actual output is unknown
_DEFAULT_ASSUMED_OUTPUT_TOKENS = 500

# Hard-stop threshold: 110% of cap
_HARD_STOP_MULTIPLIER = 1.10

# Default DB path (may be overridden in tests)
_DEFAULT_SPEND_DB = (
    pathlib.Path.home()
    / "Library"
    / "Application Support"
    / "Echo"
    / "memory"
    / "spend.db"
)

# Schema version for migration discipline
_SCHEMA_VERSION = 1


class SpendTrackerError(Exception):
    """Raised when the spend tracker cannot read/write the DB."""


# ---------------------------------------------------------------------------
# Per-model pricing lookup
# ---------------------------------------------------------------------------


def _pricing_for_model(model_id: str) -> tuple[float, float]:
    """Return (input_per_token, output_per_token) for *model_id*.

    Falls back to Sonnet rates for unknown models (conservative).
    """
    lower = model_id.lower()
    if "haiku" in lower:
        return _HAIKU_INPUT_PER_TOKEN, _HAIKU_OUTPUT_PER_TOKEN
    # Sonnet / default
    return _SONNET_INPUT_PER_TOKEN, _SONNET_OUTPUT_PER_TOKEN


def _embed_cost_usd(input_tokens: int) -> float:
    """Compute USD cost for a Titan Embed call."""
    return input_tokens * _TITAN_EMBED_PER_TOKEN


def compute_converse_cost(
    model_id: str,
    input_tokens: int,
    output_tokens: int,
) -> float:
    """Compute USD cost for a Converse / Converse-stream call.

    Args:
        model_id:      Bedrock model ID used for the call.
        input_tokens:  Reported input tokens from Bedrock usage metadata.
        output_tokens: Reported output tokens from Bedrock usage metadata.

    Returns:
        Estimated USD cost (float).
    """
    in_rate, out_rate = _pricing_for_model(model_id)
    return input_tokens * in_rate + output_tokens * out_rate


# ---------------------------------------------------------------------------
# SpendTracker singleton
# ---------------------------------------------------------------------------


class SpendTracker:
    """Tracks monthly Bedrock spend and enforces the monthly cap.

    Thread-safe: all mutations serialised via asyncio.Lock.
    The SQLite database is opened per-call (connection-per-operation pattern);
    WAL mode is enabled for concurrent reads.

    Usage::

        tracker = SpendTracker(cap_usd=50.0)
        await tracker.initialize()
        await tracker.record_cost(model_id="...", input_tokens=..., output_tokens=...)
        if tracker.should_hard_stop():
            ...
    """

    def __init__(
        self,
        cap_usd: float = 50.0,
        db_path: pathlib.Path | None = None,
    ) -> None:
        self._cap_usd = cap_usd
        self._db_path: pathlib.Path = db_path or _DEFAULT_SPEND_DB
        self._lock = asyncio.Lock()

    # ------------------------------------------------------------------
    # Cap management
    # ------------------------------------------------------------------

    def set_cap(self, cap_usd: float) -> None:
        """Update the monthly spend cap (called from set_spend_cap RPC)."""
        self._cap_usd = cap_usd
        logger.info("spend_tracker.cap_updated cap_usd=%.2f", cap_usd)

    @property
    def cap_usd(self) -> float:
        return self._cap_usd

    # ------------------------------------------------------------------
    # Initialization
    # ------------------------------------------------------------------

    async def initialize(self) -> None:
        """Create the DB and run migrations.  Safe to call multiple times."""
        async with self._lock:
            await asyncio.to_thread(self._init_db)

    def _init_db(self) -> None:
        """Synchronous DB initialization (runs in thread)."""
        self._db_path.parent.mkdir(parents=True, exist_ok=True)
        conn = sqlite3.connect(str(self._db_path))
        try:
            conn.execute("PRAGMA journal_mode=WAL")
            conn.execute("PRAGMA foreign_keys=ON")
            # Schema version table for future migrations.
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS schema_meta (
                    key   TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                )
                """
            )
            # Monthly spend table
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS monthly_spend (
                    month_yyyymm   TEXT PRIMARY KEY,
                    total_usd      REAL    NOT NULL DEFAULT 0.0,
                    request_count  INTEGER NOT NULL DEFAULT 0,
                    last_updated   TEXT    NOT NULL
                )
                """
            )
            # Store current schema version.
            conn.execute(
                "INSERT OR IGNORE INTO schema_meta (key, value) VALUES (?, ?)",
                ("schema_version", str(_SCHEMA_VERSION)),
            )
            conn.commit()
            logger.info("spend_tracker.db_initialized path=%s", self._db_path)
        finally:
            conn.close()

    # ------------------------------------------------------------------
    # Month key
    # ------------------------------------------------------------------

    @staticmethod
    def _current_month() -> str:
        """Return current month key in YYYYMM format (UTC)."""
        now = datetime.now(timezone.utc)
        return now.strftime("%Y%m")

    # ------------------------------------------------------------------
    # Cost recording
    # ------------------------------------------------------------------

    async def record_converse_cost(
        self,
        model_id: str,
        input_tokens: int,
        output_tokens: int,
    ) -> float:
        """Record the cost of a Converse/ConverseStream call.

        Returns the cost recorded in USD.
        """
        cost = compute_converse_cost(model_id, input_tokens, output_tokens)
        await self._add_cost(cost)
        return cost

    async def record_embed_cost(self, input_tokens: int) -> float:
        """Record the cost of a Titan Embed call.

        Returns the cost recorded in USD.
        """
        cost = _embed_cost_usd(input_tokens)
        await self._add_cost(cost)
        return cost

    async def _add_cost(self, cost_usd: float) -> None:
        """Add *cost_usd* to this month's total (thread-safe)."""
        async with self._lock:
            await asyncio.to_thread(self._sync_add_cost, cost_usd)

    def _sync_add_cost(self, cost_usd: float) -> None:
        """Synchronous body of _add_cost.  Runs in a thread."""
        month = self._current_month()
        now_str = datetime.now(timezone.utc).isoformat()
        conn = sqlite3.connect(str(self._db_path))
        try:
            conn.execute("PRAGMA journal_mode=WAL")
            conn.execute(
                """
                INSERT INTO monthly_spend (month_yyyymm, total_usd, request_count, last_updated)
                VALUES (?, ?, 1, ?)
                ON CONFLICT(month_yyyymm) DO UPDATE SET
                    total_usd     = total_usd + excluded.total_usd,
                    request_count = request_count + 1,
                    last_updated  = excluded.last_updated
                """,
                (month, cost_usd, now_str),
            )
            conn.commit()
        finally:
            conn.close()

    # ------------------------------------------------------------------
    # Status queries
    # ------------------------------------------------------------------

    async def get_month_status(self) -> dict[str, Any]:
        """Return the current month's spend status.

        Returns dict with keys: month_yyyymm, total_usd, cap_usd,
        percent_used, request_count.
        """
        async with self._lock:
            return await asyncio.to_thread(self._sync_get_status)

    def _sync_get_status(self) -> dict[str, Any]:
        """Synchronous body of get_month_status."""
        month = self._current_month()
        conn = sqlite3.connect(str(self._db_path))
        try:
            conn.execute("PRAGMA journal_mode=WAL")
            row = conn.execute(
                "SELECT total_usd, request_count FROM monthly_spend WHERE month_yyyymm = ?",
                (month,),
            ).fetchone()
        finally:
            conn.close()

        total = float(row[0]) if row else 0.0
        count = int(row[1]) if row else 0
        percent = (total / self._cap_usd * 100.0) if self._cap_usd > 0 else 0.0
        return {
            "month_yyyymm": month,
            "total_usd": total,
            "cap_usd": self._cap_usd,
            "percent_used": round(percent, 2),
            "request_count": count,
        }

    # ------------------------------------------------------------------
    # Cap enforcement
    # ------------------------------------------------------------------

    async def get_current_total(self) -> float:
        """Return the current month-to-date spend in USD."""
        status = await self.get_month_status()
        return float(status["total_usd"])

    def should_hard_stop(self, current_total_usd: float) -> bool:
        """Return True if current MTD >= 110% of cap.

        The heartbeat is the first feature disabled at this threshold.
        User turns are also blocked.

        Args:
            current_total_usd: Current month-to-date spend (from get_current_total).
        """
        if self._cap_usd <= 0:
            return False
        return current_total_usd >= self._cap_usd * _HARD_STOP_MULTIPLIER

    def should_prompt_user(
        self,
        estimated_cost: float,
        current_total_usd: float,
    ) -> tuple[bool, str]:
        """Return (True, reason) if estimated turn would push MTD over the cap.

        Used for the pre-flight user prompt before starting a Bedrock turn.

        Args:
            estimated_cost:    Pre-flight USD estimate for the upcoming turn.
            current_total_usd: Current month-to-date spend.

        Returns:
            (True, reason_string) if user confirmation is needed;
            (False, "") if the turn is within budget.
        """
        if self._cap_usd <= 0:
            return False, ""
        projected = current_total_usd + estimated_cost
        if projected >= self._cap_usd:
            pct = current_total_usd / self._cap_usd * 100
            reason = (
                f"This turn may push your monthly Bedrock spend over the "
                f"${self._cap_usd:.2f} cap "
                f"(current: ${current_total_usd:.4f}, "
                f"{pct:.1f}% used; "
                f"estimated turn cost: ${estimated_cost:.4f})."
            )
            return True, reason
        return False, ""

    # ------------------------------------------------------------------
    # Pre-flight estimate
    # ------------------------------------------------------------------

    def pre_flight_estimate(
        self,
        messages: list[dict[str, Any]],
        model_id: str,
        assumed_output_tokens: int = _DEFAULT_ASSUMED_OUTPUT_TOKENS,
    ) -> float:
        """Estimate the USD cost of a turn before invoking Bedrock.

        Uses the local token counter (4 chars per token heuristic) for input
        length, plus a conservative assumed output token count.

        Args:
            messages:              Converse-format message list.
            model_id:              Bedrock model ID for pricing lookup.
            assumed_output_tokens: Conservative output assumption (default 500).

        Returns:
            Estimated USD cost (float).
        """
        # Local token estimate using the same heuristic as BedrockClient.count_tokens.
        total_chars = 0
        for msg in messages:
            content = msg.get("content", "")
            if isinstance(content, str):
                total_chars += len(content)
            elif isinstance(content, list):
                for block in content:
                    if isinstance(block, dict):
                        total_chars += len(str(block.get("text", "")))
                        total_chars += len(str(block.get("toolResult", "")))
                        total_chars += len(str(block.get("toolUse", "")))
        input_tokens = total_chars // 4 + 1  # +1 to avoid zero estimate
        in_rate, out_rate = _pricing_for_model(model_id)
        return input_tokens * in_rate + assumed_output_tokens * out_rate

    # ------------------------------------------------------------------
    # Admin: reset current month
    # ------------------------------------------------------------------

    async def reset_month(self) -> None:
        """Delete the current month's row (admin/test reset).

        Historical rows are preserved.
        """
        async with self._lock:
            await asyncio.to_thread(self._sync_reset_month)

    def _sync_reset_month(self) -> None:
        month = self._current_month()
        conn = sqlite3.connect(str(self._db_path))
        try:
            conn.execute("PRAGMA journal_mode=WAL")
            conn.execute(
                "DELETE FROM monthly_spend WHERE month_yyyymm = ?", (month,)
            )
            conn.commit()
            logger.info("spend_tracker.month_reset month=%s", month)
        finally:
            conn.close()


# ---------------------------------------------------------------------------
# Module-level singleton (one per process)
# ---------------------------------------------------------------------------

_tracker: SpendTracker | None = None
_tracker_lock: asyncio.Lock | None = None


def _get_tracker_lock() -> asyncio.Lock:
    global _tracker_lock
    if _tracker_lock is None:
        _tracker_lock = asyncio.Lock()
    return _tracker_lock


async def get_spend_tracker(
    cap_usd: float = 50.0,
    db_path: pathlib.Path | None = None,
) -> SpendTracker:
    """Return the module-level SpendTracker singleton, initializing it on first call.

    Thread-safe: protected by asyncio.Lock.
    """
    global _tracker
    async with _get_tracker_lock():
        if _tracker is None:
            _tracker = SpendTracker(cap_usd=cap_usd, db_path=db_path)
            await _tracker.initialize()
    return _tracker
