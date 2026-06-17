"""Heartbeat tick handler.

HeartbeatManager: holds the live HeartbeatDocument and provides tick dispatch.
Uses a reload-on-each-tick strategy: re-reads heartbeat.md on every tick so
edits take effect immediately without a separate reload_heartbeat RPC.

on_tick: entry point from run_heartbeat_tick RPC.
  1. Re-parse heartbeat.md (fresh read on each tick).
  2. Check enabled; return immediately if disabled.
  3. Determine matched tasks via TickPredicate.matches + section filter.
  4. Flatten to (task, bullet, index) ordered list.
  5. Pre-flight: if zero tasks, return early.
  6. Call run_tick (sequential, blocking).
  7. Dispatch notifications via rpc_client.
  8. Return TickResult-based summary dict.
"""
from __future__ import annotations

import logging
import pathlib
from datetime import datetime, timezone
from typing import Any

from echo_brain.heartbeat.executor import (
    HeartbeatTask,
    TickResult,
    DEFAULT_TICK_SPEND_CAP_TOKENS,
    run_tick,
)
from echo_brain.heartbeat.parser import (
    HeartbeatDocument,
    HeartbeatParseError,
    applicable_tasks,
    append_log_notice,
    ensure_default_heartbeat,
    parse_heartbeat,
)

logger = logging.getLogger(__name__)


class HeartbeatManager:
    """Holds the live HeartbeatDocument and provides tick dispatch.

    Reload strategy: reload-on-each-tick. The file is re-read on every tick
    call so edits made between ticks take effect immediately. The file is small
    (~1KB) and ticks fire at most every 5 minutes, so the I/O cost is
    negligible compared to a Bedrock call.

    On parse failure: keep last-known-good in memory.
    Surface a ui.show_in_chat system line (if notify is available).
    On startup with no valid file and no prior good copy: use disabled fallback.

    Spend-cap integration:
    The heartbeat is the first feature disabled at 110% of the monthly spend cap.
    User turns continue until they trigger the cap themselves, but the heartbeat
    goes dormant at 110%. At 110%+ the scheduler skips the tick, writes a gap
    notice to heartbeat-log.md, and emits a one-time ui.notification. The
    one-time flag resets each session.
    """

    def __init__(
        self,
        workdir: pathlib.Path,
        disabled_sections: set[str] | None = None,
        tick_spend_cap_tokens: int = DEFAULT_TICK_SPEND_CAP_TOKENS,
        notification_budget: int = 1,
        notification_urgency_threshold: str = "high",
        spend_tracker: Any | None = None,
    ) -> None:
        self._workdir = workdir
        self._heartbeat_path = workdir / "heartbeat.md"
        self._log_path = workdir / "notes" / "heartbeat-log.md"
        self._disabled_sections: set[str] = disabled_sections or set()
        self._tick_spend_cap_tokens = tick_spend_cap_tokens
        self._notification_budget = notification_budget
        self._notification_urgency_threshold = notification_urgency_threshold
        # Optional SpendTracker for hard-stop at 110% of monthly cap.
        self._spend_tracker: Any | None = spend_tracker

        # Last-known-good document (initially None - loaded lazily)
        self._doc: HeartbeatDocument | None = None
        # Time of last successful tick (for gap detection)
        self._last_tick_time: datetime | None = None
        # Last parse error message; set on failure so async callers can surface
        # it via ui.show_in_chat.
        self._last_parse_error: str | None = None
        # One-time cap-exceeded notification flag (reset per session).
        self._cap_exceeded_notified: bool = False

    # ------------------------------------------------------------------
    # Public reload (called by reload_heartbeat RPC)
    # ------------------------------------------------------------------

    def reload(self, notify_fn: Any | None = None) -> dict[str, Any]:
        """Force a reload of heartbeat.md and return the effective config.

        Returns {enabled, interval_minutes, ok}.
        ok=False means parse failed; last-known-good was kept.
        """
        doc = self._load_document(notify_fn=notify_fn)
        if doc is None:
            # Surface parse-error chat line via best-effort ensure_future
            # (reload() is sync; notify_fn is async; schedule on running loop).
            if self._last_parse_error is not None and notify_fn is not None:
                import asyncio  # noqa: PLC0415
                try:
                    coro = notify_fn(
                        "ui.show_in_chat",
                        {
                            "role": "system",
                            "content": (
                                "Your heartbeat.md has a parse error and the heartbeat "
                                f"is paused: {self._last_parse_error}. "
                                "Please fix heartbeat.md to resume."
                            ),
                            "metadata": {"kind": "heartbeat_parse_error"},
                        },
                    )
                    try:
                        loop = asyncio.get_event_loop()
                        if loop.is_running():
                            asyncio.ensure_future(coro)
                        else:
                            loop.run_until_complete(coro)
                    except RuntimeError:
                        pass  # no loop available; skip non-fatal
                except Exception as notify_exc:  # non-fatal
                    logger.debug("heartbeat.parse_error_notify_failed: %s", notify_exc)
            doc = self._doc
        if doc is None:
            return {"enabled": False, "interval_minutes": 15, "ok": False}
        return {
            "enabled": doc.frontmatter.enabled,
            "interval_minutes": doc.frontmatter.interval_minutes,
            "ok": True,
        }

    # ------------------------------------------------------------------
    # Document loading (internal)
    # ------------------------------------------------------------------

    def _load_document(self, notify_fn: Any | None = None) -> HeartbeatDocument | None:
        """Re-parse heartbeat.md from disk.

        On success: updates self._doc and returns the new document.
        On failure: keeps self._doc unchanged, stores the error, and returns None.
        Surfaces a system chat line via notify_fn (if provided).
        """
        heartbeat_path = ensure_default_heartbeat(self._workdir)

        try:
            text = heartbeat_path.read_text(encoding="utf-8")
        except OSError as exc:
            logger.error("heartbeat.load_failed path=%s: %s", heartbeat_path, exc)
            append_log_notice(self._log_path, f"[parse-error] Cannot read heartbeat.md: {exc}")
            return None

        try:
            doc = parse_heartbeat(text, log_path=self._log_path)
            self._doc = doc
            self._last_parse_error = None  # clear any prior error
            logger.info(
                "heartbeat.loaded: enabled=%s interval=%d tasks=%d",
                doc.frontmatter.enabled,
                doc.frontmatter.interval_minutes,
                len(doc.tasks),
            )
            return doc
        except HeartbeatParseError as exc:
            logger.error("heartbeat.parse_failed: %s; keeping last-known-good", exc)
            append_log_notice(self._log_path, f"[parse-error] {exc}")
            # Store the parse error message so the async on_tick can surface it
            # via ui.show_in_chat. _load_document is sync, so we cannot await
            # here. The reload() path (non-async) uses ensure_future when a loop
            # is running.
            self._last_parse_error: str | None = str(exc)
            return None

    # ------------------------------------------------------------------
    # Main tick entry point
    # ------------------------------------------------------------------

    async def on_tick(
        self,
        timestamp: str,
        bedrock: Any,
        rpc_client: Any | None = None,
        context_engine: Any | None = None,
        soul_manager: Any | None = None,
        notify_fn: Any | None = None,
        interrupt_event: Any | None = None,
    ) -> dict[str, Any]:
        """Run a heartbeat tick: parse → match → sequential task execution.

        Blocking: returns only after all tasks complete.
        Swift sets its RPC timeout to tickWallClockCeiling + 30s.

        Args:
            timestamp:    ISO-8601 tick timestamp from Swift.
            bedrock:      BedrockClient.
            rpc_client:   RPCClient for Swift tool calls.
            context_engine: ContextEngine for retrieval.
            soul_manager: SoulManager (read-only).
            notify_fn:    NotifyFn for notifications + ui.show_in_chat.
            interrupt_event: asyncio.Event for interrupts.

        Returns:
            dict with tasks_run, notifications (list), would_have_count.
        """
        # Hard-stop heartbeat at 110% of monthly spend cap. The heartbeat is
        # the first feature disabled at this threshold. User turns continue until
        # they themselves trigger the cap (enforced in handle_user_message).
        # At 110%+: skip the tick, write a gap notice, emit a one-time notification.
        if self._spend_tracker is not None:
            try:
                _mtd = await self._spend_tracker.get_current_total()
                if self._spend_tracker.should_hard_stop(_mtd):
                    _gap_msg = (
                        f"tick skipped: monthly spend cap exceeded "
                        f"(${_mtd:.4f} >= 110% of ${self._spend_tracker.cap_usd:.2f})"
                    )
                    append_log_notice(self._log_path, f"[cap-exceeded] {_gap_msg}")
                    logger.warning(
                        "heartbeat.cap_hard_stop timestamp=%s mtd_usd=%.4f cap_usd=%.2f",
                        timestamp,
                        _mtd,
                        self._spend_tracker.cap_usd,
                    )
                    # One-time high-urgency notification so the user is informed once
                    if not self._cap_exceeded_notified and notify_fn is not None:
                        self._cap_exceeded_notified = True
                        try:
                            await notify_fn(
                                "ui.notification",
                                {
                                    "title": "Echo heartbeat paused",
                                    "body": (
                                        f"Your monthly Bedrock spend cap "
                                        f"(${self._spend_tracker.cap_usd:.2f}) "
                                        "has been exceeded. The heartbeat is paused "
                                        "until the cap is reset or a new billing month begins."
                                    ),
                                    "urgency": "high",
                                },
                            )
                        except Exception as notif_exc:  # non-fatal: best-effort
                            logger.debug(
                                "heartbeat.cap_notification_failed: %s", notif_exc
                            )
                    return {"tasks_run": 0, "notifications": [], "would_have_count": 0}
            except Exception as cap_exc:  # non-fatal: tracker failure must not kill tick
                logger.warning(
                    "heartbeat.cap_check_failed (non-fatal): %s", cap_exc
                )

        # Parse tick timestamp
        try:
            tick_ts = _parse_timestamp(timestamp)
        except ValueError as exc:
            logger.error("heartbeat.invalid_timestamp %r: %s", timestamp, exc)
            return {"tasks_run": 0, "notifications": [], "would_have_count": 0}

        # Reload-on-tick: always re-read heartbeat.md.
        doc = self._load_document(notify_fn=notify_fn)
        if doc is None:
            # _load_document stored the parse error on failure.
            # Await the parse-error chat line here (we are in async context).
            if self._last_parse_error is not None and notify_fn is not None:
                try:
                    await notify_fn(
                        "ui.show_in_chat",
                        {
                            "role": "system",
                            "content": (
                                "Your heartbeat.md has a parse error and the heartbeat "
                                f"is paused: {self._last_parse_error}. "
                                "Please fix heartbeat.md to resume."
                            ),
                            "metadata": {"kind": "heartbeat_parse_error"},
                        },
                    )
                except Exception as notify_exc:  # non-fatal: best-effort
                    logger.debug("heartbeat.parse_error_notify_failed: %s", notify_exc)
            # Parse failed; fall back to last-known-good.
            doc = self._doc
        if doc is None:
            # Startup with no valid file: disabled fallback.
            logger.info("heartbeat.no_valid_doc: returning empty tick")
            return {"tasks_run": 0, "notifications": [], "would_have_count": 0}

        # Defense-in-depth: check enabled flag
        if not doc.is_enabled:
            logger.debug("heartbeat.disabled: skipping tick %s", timestamp)
            return {"tasks_run": 0, "notifications": [], "would_have_count": 0}

        # Determine matched task sections
        matched = applicable_tasks(
            doc,
            timestamp=tick_ts,
            disabled_sections=self._disabled_sections,
        )

        if not matched:
            logger.debug("heartbeat.no_matched_tasks tick=%s", timestamp)
            return {"tasks_run": 0, "notifications": [], "would_have_count": 0}

        # Flatten matched tasks to (task, bullet, index) tuples
        bullets_flat: list[tuple[HeartbeatTask, str, int]] = []
        task_index = 0
        for task in matched:
            for bullet in task.bullets:
                bullets_flat.append((task, bullet, task_index))
                task_index += 1

        if not bullets_flat:
            logger.debug("heartbeat.no_bullets tick=%s", timestamp)
            return {"tasks_run": 0, "notifications": [], "would_have_count": 0}

        # Compact tick_id for turn_id construction.
        tick_id = _compact_tick_id(tick_ts)

        # Run tick (sequential, blocking).
        result: TickResult = await run_tick(
            tick_id=tick_id,
            timestamp=timestamp,
            matched_tasks=matched,
            bullets_flat=bullets_flat,
            bedrock=bedrock,
            rpc_client=rpc_client,
            context_engine=context_engine,
            soul_manager=soul_manager,
            interrupt_event=interrupt_event,
            notify=notify_fn,
            log_path=self._log_path,
            tick_spend_cap_tokens=self._tick_spend_cap_tokens,
            notification_budget=self._notification_budget,
            notification_urgency_threshold=self._notification_urgency_threshold,
            last_tick_time=self._last_tick_time,
            interval_minutes=doc.frontmatter.interval_minutes,
            spend_tracker=self._spend_tracker,
        )

        # Fire notifications via rpc_client (non-blocking, best-effort).
        posted_notifications: list[dict[str, Any]] = []
        for notif in result.notifications:
            posted = await _try_notify(
                rpc_client=rpc_client,
                title=notif["title"],
                body=notif["body"],
                urgency=notif.get("urgency", "normal"),
                log_path=self._log_path,
            )
            posted_notifications.append({**notif, "posted": posted})

        # Update last tick time
        self._last_tick_time = tick_ts

        return {
            "tasks_run": len(result.task_results),
            "notifications": posted_notifications,
            "would_have_count": result.would_have_count,
        }


# ---------------------------------------------------------------------------
# External reload helper (for reload_heartbeat RPC)
# ---------------------------------------------------------------------------


def reload_heartbeat_doc(
    manager: HeartbeatManager,
    notify_fn: Any | None = None,
) -> dict[str, Any]:
    """Force a reload of heartbeat.md and return the effective config.

    Used by the reload_heartbeat RPC handler (Swift FSEvents or Settings change).
    Returns {enabled, interval_minutes, ok}.
    """
    return manager.reload(notify_fn=notify_fn)


# ---------------------------------------------------------------------------
# Utilities
# ---------------------------------------------------------------------------


def _parse_timestamp(ts: str) -> datetime:
    """Parse ISO-8601 timestamp string to tz-aware datetime.

    Handles both UTC ('Z') and offset-aware formats.
    Raises ValueError on parse failure.
    """
    # Replace trailing Z with +00:00 for fromisoformat.
    normalized = ts.replace("Z", "+00:00")
    try:
        dt = datetime.fromisoformat(normalized)
    except ValueError:
        # Try without offset as a last resort; treat as UTC.
        try:
            dt = datetime.fromisoformat(ts).replace(tzinfo=timezone.utc)
        except ValueError as exc:
            raise ValueError(f"Cannot parse timestamp: {ts!r}") from exc
    # Ensure tz-aware
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt


def _compact_tick_id(ts: datetime) -> str:
    """Build compact tick_id from timestamp.

    Format: YYYYMMDDTHHMMSSZ (e.g. 20260523T091500Z).
    """
    utc = ts.astimezone(timezone.utc)
    return utc.strftime("%Y%m%dT%H%M%SZ")


async def _try_notify(
    *,
    rpc_client: Any | None,
    title: str,
    body: str,
    urgency: str,
    log_path: pathlib.Path | None,
) -> bool:
    """Attempt to post a ui.notification via rpc_client.

    If rpc_client is None (tests) or the call fails, logs but doesn't raise.
    Returns True if posted, False otherwise.

    ui.notification result has {posted: bool, suppressed_reason?: str}.
    If posted=False and suppressed_reason="focus", writes [would-notify] to log.
    """
    if rpc_client is None:
        return False

    import asyncio  # noqa: PLC0415
    try:
        result = await asyncio.wait_for(
            rpc_client.call("ui.notification", {
                "title": title,
                "body": body,
                "urgency": urgency,
            }),
            timeout=10.0,
        )
        if isinstance(result, dict):
            posted = result.get("posted", True)  # default True for backward compat
            suppressed = result.get("suppressed_reason", "")
            if not posted and suppressed == "focus" and log_path is not None:
                from echo_brain.heartbeat.executor import append_log_line  # noqa: PLC0415
                append_log_line(
                    log_path,
                    f'[would-notify] (Focus active) "{title}" - surfaced to log instead.',
                )
            return bool(posted)
        return True
    except Exception as exc:
        logger.warning("heartbeat.notify_failed: %s", exc)
        return False
