"""Rolling episodic summarization with Claude Haiku.

EpisodicSummarizer
------------------
Triggers when:
  - unsummarized turn count > 30, OR
  - unsummarized token count > 50 000, OR
  - idle gap > 2 h since last_active_at.

Calls ``BedrockClient.invoke_haiku(...)`` (non-streaming, max_tokens=1500).
Writes the result to ``conversations.summary`` + ``summary_updated_at``.
Failure is non-fatal: logs a warning and returns False.

The summary prompt produces structured Markdown with sections:
  # Topics
  # Decisions made
  # Action items
  # Open questions
"""
from __future__ import annotations

import logging
import re
from datetime import datetime, timezone
from typing import Any, TYPE_CHECKING

if TYPE_CHECKING:
    from echo_brain.context.episodic import EpisodicStore
    from echo_brain.llm.bedrock import BedrockClient

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Trigger thresholds
# ---------------------------------------------------------------------------

_TURNS_THRESHOLD = 30
_TOKEN_THRESHOLD = 50_000
_IDLE_HOURS_THRESHOLD = 2.0

# Max output tokens for the summarizer call
_MAX_SUMMARY_TOKENS = 1500

# Max summary length stored in DB (characters)
_MAX_SUMMARY_CHARS = 4_000

# Input token budget for the summarizer (leave room for Haiku output)
_INPUT_BUDGET_CHARS = 48_000 * 4  # ~48 k tokens * 4 chars/token

# ---------------------------------------------------------------------------
# Required section headers (validated in output)
# ---------------------------------------------------------------------------

_REQUIRED_SECTIONS = frozenset(
    {"# Topics", "# Decisions made", "# Action items", "# Open questions"}
)

_SECTION_RE = re.compile(
    r"^#\s*(Topics|Decisions made|Action items|Open questions)\s*$",
    re.MULTILINE,
)

# ---------------------------------------------------------------------------
# Prompts
# ---------------------------------------------------------------------------

SESSION_SUMMARIZER_SYSTEM = (
    "Summarize the following conversation between a user and Echo "
    "(a macOS assistant) into structured Markdown with these sections: "
    "**# Topics**, **# Decisions made**, **# Action items** (with status), "
    "**# Open questions**. "
    "Be terse. Preserve specific names, paths, commands, decisions. "
    "Do not invent."
)


# ---------------------------------------------------------------------------
# Domain error
# ---------------------------------------------------------------------------


class SummarizerError(Exception):
    """Raised when summarization fails (logged, non-fatal for callers)."""


# ---------------------------------------------------------------------------
# EpisodicSummarizer
# ---------------------------------------------------------------------------


class EpisodicSummarizer:
    """Triggers and produces rolling episodic summaries.

    Usage::

        summarizer = EpisodicSummarizer()
        did_summarize = await summarizer.maybe_summarize(
            conversation_id, episodic, bedrock
        )
    """

    async def should_summarize(
        self,
        conversation_id: str,
        episodic: "EpisodicStore",
    ) -> bool:
        """Return True if a summarization should be triggered for *conversation_id*.

        Checks all three triggers (turn count, token count, idle gap).
        """
        try:
            turns_count = await episodic.turns_since_summary(conversation_id)
            if turns_count > _TURNS_THRESHOLD:
                logger.debug(
                    "summarizer.trigger turns=%d threshold=%d conv=%s",
                    turns_count, _TURNS_THRESHOLD, conversation_id,
                )
                return True

            token_count = await episodic.unsummarized_token_count(conversation_id)
            if token_count > _TOKEN_THRESHOLD:
                logger.debug(
                    "summarizer.trigger tokens=%d threshold=%d conv=%s",
                    token_count, _TOKEN_THRESHOLD, conversation_id,
                )
                return True

            last_active = await episodic.last_active_at(conversation_id)
            if last_active is not None:
                now = datetime.now(tz=timezone.utc)
                if last_active.tzinfo is None:
                    last_active = last_active.replace(tzinfo=timezone.utc)
                idle_hours = (now - last_active).total_seconds() / 3600
                if idle_hours >= _IDLE_HOURS_THRESHOLD:
                    logger.debug(
                        "summarizer.trigger idle_hours=%.1f threshold=%.1f conv=%s",
                        idle_hours, _IDLE_HOURS_THRESHOLD, conversation_id,
                    )
                    return True

        except Exception as exc:  # non-fatal threshold check
            logger.warning("summarizer.should_summarize error: %s", exc)

        return False

    async def maybe_summarize(
        self,
        conversation_id: str,
        episodic: "EpisodicStore",
        bedrock: "BedrockClient",
        spend_tracker: Any | None = None,
    ) -> bool:
        """Summarize if thresholds are met.

        Returns True if a summary was written, False otherwise.
        Failure is non-fatal - logs a warning and returns False.

        Args:
            conversation_id: Active conversation id.
            episodic:        EpisodicStore for turn retrieval and summary write.
            bedrock:         BedrockClient for Haiku calls.
            spend_tracker:   Optional SpendTracker for cost recording.
                             Each invoke_haiku call is recorded after it returns.
        """
        triggered = await self.should_summarize(conversation_id, episodic)
        if not triggered:
            return False

        try:
            summary = await self._summarize(
                conversation_id, episodic, bedrock, spend_tracker=spend_tracker
            )
            await episodic.set_summary(conversation_id, summary)
            logger.info(
                "summarizer.wrote conv=%s summary_length=%d",
                conversation_id, len(summary),
            )
            return True
        except Exception as exc:  # non-fatal: log and return False
            logger.warning(
                "summarizer.failed conv=%s error=%s: %s",
                conversation_id, type(exc).__name__, exc,
            )
            return False

    async def _summarize(
        self,
        conversation_id: str,
        episodic: "EpisodicStore",
        bedrock: "BedrockClient",
        spend_tracker: Any | None = None,
    ) -> str:
        """Build and send the Haiku summarization request."""
        # Get previous summary (if any) and unsummarized turns
        prior_summary = await episodic.get_summary(conversation_id)
        turns = await episodic.turns_since_summary_list(conversation_id, max_turns=200)

        # Build the user message
        parts: list[str] = []
        if prior_summary:
            parts.append(f"## Prior summary\n\n{prior_summary}\n\n---\n")

        parts.append("## Recent conversation\n")
        chars_used = sum(len(p) for p in parts)

        for turn in turns:
            role_label = {"user": "User", "assistant": "Echo", "tool": "Tool"}.get(
                turn.role, turn.role.title()
            )
            line = f"**{role_label}** (turn {turn.id[:8]}): {turn.content}\n"
            if chars_used + len(line) > _INPUT_BUDGET_CHARS:
                parts.append("\n[... earlier turns truncated for budget ...]\n")
                break
            parts.append(line)
            chars_used += len(line)

        user_text = "".join(parts)

        # Bedrock Converse requires content as a list of content blocks.
        messages: list[dict[str, Any]] = [
            {"role": "user", "content": [{"text": user_text}]}
        ]

        # First attempt
        raw = await bedrock.invoke_haiku(
            messages=messages,
            system=SESSION_SUMMARIZER_SYSTEM,
            max_tokens=_MAX_SUMMARY_TOKENS,
        )
        # Record cost of this Haiku call (exception-isolated).
        # Clear last_usage unconditionally so stale data never bleeds into the retry.
        _sum_usage: dict[str, Any] | None = getattr(bedrock, "last_usage", None)
        bedrock.last_usage = None  # always clear
        if spend_tracker is not None and _sum_usage is not None:
            try:
                from echo_brain.llm.bedrock import DEFAULT_REFLECTION_MODEL_ID as _HAIKU_ID  # noqa: PLC0415
                await spend_tracker.record_converse_cost(
                    model_id=_HAIKU_ID,
                    input_tokens=int(_sum_usage.get("inputTokens", 0)),
                    output_tokens=int(_sum_usage.get("outputTokens", 0)),
                )
            except Exception as _rec_exc:  # non-fatal: tracker failure must not break the summary
                logger.warning("summarizer.spend_record_failed (non-fatal): %s", _rec_exc)

        # Validate section headers
        found_sections = set(_SECTION_RE.findall(raw))
        if len(found_sections) < len(_REQUIRED_SECTIONS):
            logger.debug(
                "summarizer.missing_sections found=%r; retrying with stricter template",
                found_sections,
            )
            strict_system = (
                SESSION_SUMMARIZER_SYSTEM
                + "\n\nYou MUST include exactly these Markdown headers:\n"
                + "\n".join(f"# {s}" for s in sorted(_REQUIRED_SECTIONS))
                + "\n\nDo not deviate from this structure."
            )
            try:
                raw = await bedrock.invoke_haiku(
                    messages=messages,
                    system=strict_system,
                    max_tokens=_MAX_SUMMARY_TOKENS,
                )
                # Record cost of the retry Haiku call (exception-isolated).
                _sum_usage_retry: dict[str, Any] | None = getattr(bedrock, "last_usage", None)
                bedrock.last_usage = None  # always clear
                if spend_tracker is not None and _sum_usage_retry is not None:
                    try:
                        from echo_brain.llm.bedrock import DEFAULT_REFLECTION_MODEL_ID as _HAIKU_ID2  # noqa: PLC0415
                        await spend_tracker.record_converse_cost(
                            model_id=_HAIKU_ID2,
                            input_tokens=int(_sum_usage_retry.get("inputTokens", 0)),
                            output_tokens=int(_sum_usage_retry.get("outputTokens", 0)),
                        )
                    except Exception as _rec_exc2:  # non-fatal: tracker failure must not break the retry
                        logger.warning(
                            "summarizer.spend_record_retry_failed (non-fatal): %s", _rec_exc2
                        )
            except Exception as exc:  # retry failed; accept first result
                logger.debug("summarizer.retry_failed: %s; accepting first result", exc)

        # Trim to max chars
        if len(raw) > _MAX_SUMMARY_CHARS:
            raw = raw[:_MAX_SUMMARY_CHARS]

        return raw
