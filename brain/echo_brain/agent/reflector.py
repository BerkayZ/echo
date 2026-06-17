"""Post-turn reflection pipeline.

reflect()
---------
Spawned as a background ``asyncio.create_task`` by ``agent/loop.py`` after
``stream.done`` fires. Fire-and-forget: never blocks the next user turn.

Budget: 3 s wall-clock + 1 Haiku call + 5 embedding calls.

Steps (each checks the interrupt_event between sub-steps; on interrupt, returns
early and discards any in-flight result):
  a. Skip if user message < 30 chars or matches pure greeting/farewell regex.
  b. Semantic extraction: Haiku call -> JSON array -> upsert facts.
  c. Summarization check: call maybe_summarize().

Per-conversation asyncio.Lock serializes concurrent reflections from rapid
user turns.

Procedural skill-save offer is handled in agent/loop.py (NOT here), because it
requires foreground ``ui.confirm`` interaction.
"""
from __future__ import annotations

import asyncio
import json
import logging
import re
import time
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from echo_brain.context.embeddings import TitanEmbedder
    from echo_brain.context.episodic import EpisodicStore
    from echo_brain.context.semantic import SemanticStore
    from echo_brain.context.summarizer import EpisodicSummarizer
    from echo_brain.llm.bedrock import BedrockClient

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Greeting / farewell skip patterns
# ---------------------------------------------------------------------------

_GREETING_RE = re.compile(
    r"^\s*(hi|hello|hey|thanks|thank you|ty|ok|okay|yes|no|sure|great|"
    r"bye|goodbye|see you|later|ttyl|np|no problem|cool|got it|yep|nope|"
    r"alright|sounds good)\W*$",
    re.IGNORECASE,
)

_MIN_CONTENT_LEN = 30

# ---------------------------------------------------------------------------
# Extraction prompt
# ---------------------------------------------------------------------------

MEMORY_EXTRACTION_SYSTEM = """\
You analyze a brief conversation tail between a user and Echo (a macOS assistant)
and extract durable facts the assistant should remember in future conversations.
Output STRICTLY a JSON array of objects with keys:
  content     (string, ≤ 200 chars, factual statement in third person)
  category    ("preference" | "fact" | "context")
  confidence  (float 0.0-1.0)

Categories:
  preference - how the user wants Echo to behave or respond
  fact - a stable property of the user or their environment
  context - a current situation that may change soon

Rules:
- Return [] if nothing durable is worth remembering.
- Do NOT extract anything that looks like a one-off command.
- Do NOT extract anything that contradicts something the user just said in jest.
- Do NOT extract passwords, tokens, or any string matching common secret formats.
- Confidence ≥ 0.8 only when stated explicitly. Inferences get ≤ 0.7.
"""

# ---------------------------------------------------------------------------
# Secret scanner - Python-side fact content filter
# ---------------------------------------------------------------------------

_SECRET_PATTERNS = [
    re.compile(r"\b(AKIA|ASIA)[A-Z0-9]{16}\b"),           # AWS access keys
    re.compile(r"\bghp_[A-Za-z0-9_]{36}\b"),               # GitHub personal tokens
    re.compile(r"\bgho_[A-Za-z0-9_]{36}\b"),               # GitHub OAuth tokens
    re.compile(r"\bghs_[A-Za-z0-9_]{36}\b"),               # GitHub server-to-server
    re.compile(r"\bghu_[A-Za-z0-9_]{36}\b"),               # GitHub user-to-server
    re.compile(r"\bxoxb-[0-9A-Za-z\-]{24,}\b"),           # Slack bot tokens
    re.compile(r"\bxoxp-[0-9A-Za-z\-]{24,}\b"),           # Slack user tokens
    re.compile(r"\bxoxa-[0-9A-Za-z\-]{24,}\b"),           # Slack app tokens
    re.compile(
        r"\beyJ[A-Za-z0-9\-_]{20,}\.[A-Za-z0-9\-_]{20,}\.[A-Za-z0-9\-_]{20,}"
    ),  # JWT-shape
]


def _contains_secret(text: str) -> bool:
    """Return True if text matches any known secret pattern."""
    return any(p.search(text) for p in _SECRET_PATTERNS)


# ---------------------------------------------------------------------------
# Per-conversation lock registry
# ---------------------------------------------------------------------------


class ConversationLocks:
    """Lazily-created per-conversation asyncio.Lock registry."""

    def __init__(self) -> None:
        self._locks: dict[str, asyncio.Lock] = {}

    def get(self, conv_id: str) -> asyncio.Lock:
        """Return the lock for *conv_id*, creating it if needed."""
        if conv_id not in self._locks:
            self._locks[conv_id] = asyncio.Lock()
        return self._locks[conv_id]


# Module-level singleton (shared across all reflect() calls in one process)
_conv_locks = ConversationLocks()

# ---------------------------------------------------------------------------
# ReflectionContext (passed in from agent/loop.py)
# ---------------------------------------------------------------------------


class ReflectionContext:
    """Snapshot of data needed by reflect().

    Attributes:
        turn_id:          ID of the just-completed turn.
        conversation_id:  Active conversation id.
        user_message:     The user's text for this turn.
        assistant_message: The model's final text.
        episodic:         EpisodicStore reference.
        semantic:         SemanticStore reference.
        summarizer:       EpisodicSummarizer reference.
        embedder:         TitanEmbedder reference.
        bedrock:          BedrockClient reference (for Haiku calls).
        interrupt_event:  asyncio.Event for interrupts.
        soul_manager:     SoulManager (optional). If provided, the reflector
                          may propose soul edits for stable explicit user
                          preferences.
        soul_edits_this_turn: Count of committed soul edits in this turn
                          (shared with loop; max 1 per turn).
        soul_edit_commit_cb: Callback invoked only on a committed edit.
        notify:           Real notify callable (method, params) -> None.
                          Wired from the production turn so that reflection-path
                          soul.audit / soul.changed events reach Swift.
                          Tests that do not need notifications may leave this as None.
        spend_tracker:    SpendTracker (optional). When provided, each Haiku call
                          during reflection is recorded via record_converse_cost.
                          None disables recording.
    """

    def __init__(
        self,
        turn_id: str,
        conversation_id: str,
        user_message: str,
        assistant_message: str,
        episodic: "EpisodicStore",
        semantic: "SemanticStore",
        summarizer: "EpisodicSummarizer",
        embedder: "TitanEmbedder",
        bedrock: "BedrockClient",
        interrupt_event: asyncio.Event,
        soul_manager: "Any | None" = None,
        soul_edits_this_turn: int = 0,
        soul_edit_commit_cb: "Any | None" = None,
        notify: "Any | None" = None,
        spend_tracker: "Any | None" = None,
    ) -> None:
        self.turn_id = turn_id
        self.conversation_id = conversation_id
        self.user_message = user_message
        self.assistant_message = assistant_message
        self.episodic = episodic
        self.semantic = semantic
        self.summarizer = summarizer
        self.embedder = embedder
        self.bedrock = bedrock
        self.interrupt_event = interrupt_event

        self.soul_manager = soul_manager
        self.soul_edits_this_turn = soul_edits_this_turn
        self.soul_edit_commit_cb = soul_edit_commit_cb

        # Real notify callable; None falls back to _noop inside _maybe_propose_soul_edit.
        self.notify = notify

        self.spend_tracker = spend_tracker

        # Budget counters (checked by sub-tasks)
        self.haiku_calls_used: int = 0
        self.embed_calls_used: int = 0

    @property
    def haiku_budget_remaining(self) -> bool:
        return self.haiku_calls_used < 1

    @property
    def embed_budget_remaining(self) -> bool:
        return self.embed_calls_used < 5


# ---------------------------------------------------------------------------
# Main entry point
# ---------------------------------------------------------------------------


async def reflect(ctx: ReflectionContext) -> None:
    """Run the post-turn reflection pipeline.

    Fire-and-forget - called via ``asyncio.create_task(reflect(ctx))``.
    Never raises (all errors logged, non-fatal).
    Budget: 3 s wall-clock.
    """
    deadline = time.monotonic() + 3.0

    lock = _conv_locks.get(ctx.conversation_id)
    try:
        async with lock:
            await _reflect_inner(ctx, deadline)
    except asyncio.TimeoutError:
        logger.warning(
            "reflector.timeout turn=%s: reflection budget exceeded", ctx.turn_id
        )
    except Exception as exc:  # broad: reflection is best-effort, must not crash the agent loop
        logger.exception(
            "reflector.error turn=%s (non-fatal): %s", ctx.turn_id, exc
        )


async def _reflect_inner(ctx: ReflectionContext, deadline: float) -> None:
    """Inner reflection logic.  Runs inside the per-conversation lock."""

    def _remaining() -> float:
        return max(0.0, deadline - time.monotonic())

    # --- Step a: skip short / greeting messages ---
    user_stripped = ctx.user_message.strip()
    if len(user_stripped) < _MIN_CONTENT_LEN:
        logger.debug(
            "reflector.skip turn=%s: message too short (%d chars)",
            ctx.turn_id, len(user_stripped),
        )
        return

    if _GREETING_RE.match(user_stripped):
        logger.debug(
            "reflector.skip turn=%s: greeting/farewell detected", ctx.turn_id
        )
        return

    # --- Interrupt check ---
    if ctx.interrupt_event.is_set():
        logger.debug("reflector.interrupt turn=%s: interrupt before extraction", ctx.turn_id)
        return

    # --- Step b: semantic fact extraction ---
    if ctx.haiku_budget_remaining:
        try:
            await asyncio.wait_for(
                _maybe_extract_facts(ctx),
                timeout=_remaining(),
            )
        except asyncio.TimeoutError:
            logger.debug("reflector.extraction_timeout turn=%s", ctx.turn_id)
        except Exception as exc:  # non-fatal
            logger.warning("reflector.extraction_error turn=%s: %s", ctx.turn_id, exc)

    # --- Interrupt check ---
    if ctx.interrupt_event.is_set():
        logger.debug("reflector.interrupt turn=%s: interrupt before summarization", ctx.turn_id)
        return

    # --- Interrupt check ---
    if ctx.interrupt_event.is_set():
        logger.debug("reflector.interrupt turn=%s: interrupt before soul-edit proposal", ctx.turn_id)
        return

    # --- Step b2: soul-edit proposal ---
    # Check if the turn contains a stable, explicit user preference that belongs
    # in soul.md Known Preferences (not semantic.db). Lightweight - no extra Haiku call.
    if ctx.soul_manager is not None and ctx.soul_edits_this_turn < 1:
        try:
            await asyncio.wait_for(
                _maybe_propose_soul_edit(ctx),
                timeout=_remaining(),
            )
        except asyncio.TimeoutError:
            logger.debug("reflector.soul_edit_timeout turn=%s", ctx.turn_id)
        except Exception as exc:  # non-fatal
            logger.warning("reflector.soul_edit_error turn=%s: %s", ctx.turn_id, exc)

    # --- Step c: summarization check (1 Haiku call total per reflection) ---
    if ctx.haiku_budget_remaining:
        try:
            await asyncio.wait_for(
                _maybe_summarize(ctx),
                timeout=_remaining(),
            )
        except asyncio.TimeoutError:
            logger.debug("reflector.summarization_timeout turn=%s", ctx.turn_id)
        except Exception as exc:  # non-fatal
            logger.warning("reflector.summarization_error turn=%s: %s", ctx.turn_id, exc)
    else:
        logger.debug(
            "reflector.summarization_skipped turn=%s: haiku budget already consumed",
            ctx.turn_id,
        )


async def _maybe_extract_facts(ctx: ReflectionContext) -> None:
    """Extract durable facts via Haiku and write to SemanticStore."""
    # Build context: the current turn pair + up to 3 prior turns
    recent_turns = await ctx.episodic.last_n_turns(n=4)
    # Format as a readable block
    lines: list[str] = []
    for t in recent_turns[-3:]:  # prior 3
        role_label = {"user": "User", "assistant": "Echo", "tool": "Tool"}.get(
            t.role, t.role.title()
        )
        lines.append(f"{role_label}: {t.content}")

    lines.append(f"\nUser: {ctx.user_message}")
    lines.append(f"Echo: {ctx.assistant_message}")
    conversation_tail = "\n".join(lines)

    # Bedrock Converse requires content as a list of content blocks.
    messages: list[dict[str, Any]] = [
        {"role": "user", "content": [{"text": conversation_tail}]}
    ]

    raw = await ctx.bedrock.invoke_haiku(
        messages=messages,
        system=MEMORY_EXTRACTION_SYSTEM,
        max_tokens=512,
    )
    ctx.haiku_calls_used += 1

    # Record cost of this Haiku extraction call (exception-isolated).
    # Clear last_usage unconditionally so stale data never bleeds into the next call.
    _extract_usage: dict[str, Any] | None = getattr(ctx.bedrock, "last_usage", None)
    ctx.bedrock.last_usage = None  # always clear
    if ctx.spend_tracker is not None and _extract_usage is not None:
        try:
            from echo_brain.llm.bedrock import DEFAULT_REFLECTION_MODEL_ID as _HAIKU_ID  # noqa: PLC0415
            await ctx.spend_tracker.record_converse_cost(
                model_id=_HAIKU_ID,
                input_tokens=int(_extract_usage.get("inputTokens", 0)),
                output_tokens=int(_extract_usage.get("outputTokens", 0)),
            )
        except Exception as _rec_exc:  # non-fatal: tracker failure must not break the reflection
            logger.warning(
                "reflector.spend_record_failed turn=%s (non-fatal): %s",
                ctx.turn_id, _rec_exc,
            )

    # Parse JSON array
    try:
        raw_parsed = json.loads(raw)
        if not isinstance(raw_parsed, list):
            logger.debug("reflector.extraction_bad_json turn=%s", ctx.turn_id)
            return
        extracted: list[Any] = raw_parsed
    except (json.JSONDecodeError, ValueError):
        logger.debug(
            "reflector.extraction_parse_error turn=%s raw=%r",
            ctx.turn_id, raw[:100],
        )
        return

    # Filter and upsert
    for item in extracted:
        if not isinstance(item, dict):
            continue

        content: str = str(item.get("content", "")).strip()
        category: str = str(item.get("category", "")).strip()
        confidence: float = float(item.get("confidence", 0.0))

        if not content or not category:
            continue

        if confidence < 0.5:
            continue

        # Secret filter
        if _contains_secret(content):
            logger.debug(
                "reflector.secret_filtered turn=%s content_preview=%r",
                ctx.turn_id, content[:40],
            )
            continue

        # Embed the fact content
        if not ctx.embed_budget_remaining:
            logger.debug(
                "reflector.embed_budget_exhausted turn=%s", ctx.turn_id
            )
            break

        try:
            embedding = await ctx.embedder.embed(content, kind="background")
            ctx.embed_calls_used += 1
        except Exception as exc:  # non-fatal embed failure
            logger.debug(
                "reflector.embed_failed turn=%s: %s", ctx.turn_id, exc
            )
            continue

        # Check interrupt before each write
        if ctx.interrupt_event.is_set():
            return

        try:
            fact_id = await ctx.semantic.upsert(
                content=content,
                category=category,
                confidence=confidence,
                source_turn_id=ctx.turn_id,
                embedding=embedding,
            )
            if fact_id is not None:
                logger.debug(
                    "reflector.fact_upserted turn=%s fact_id=%s category=%s",
                    ctx.turn_id, fact_id, category,
                )
        except Exception as exc:  # non-fatal
            logger.warning(
                "reflector.upsert_error turn=%s: %s", ctx.turn_id, exc
            )


async def _maybe_summarize(ctx: ReflectionContext) -> None:
    """Trigger summarization if thresholds are met.

    Increments ctx.haiku_calls_used when the summarizer actually calls Bedrock.
    Passes ctx.spend_tracker so cost recording fires inside the summarizer.
    """
    called_bedrock = await ctx.summarizer.maybe_summarize(
        ctx.conversation_id, ctx.episodic, ctx.bedrock,
        spend_tracker=ctx.spend_tracker,
    )
    if called_bedrock:
        ctx.haiku_calls_used += 1


# ---------------------------------------------------------------------------
# Soul-edit tiering heuristic
# ---------------------------------------------------------------------------

# Keywords indicating an explicit user correction/preference statement
_EXPLICIT_PREF_RE = re.compile(
    r"\b(always|never|prefer|please|don'?t|do not|stop|want you|remember|"
    r"i like|i hate|i love|make sure|from now on|going forward|in the future)\b",
    re.IGNORECASE,
)

# Phrases indicating the user is correcting the agent
_CORRECTION_RE = re.compile(
    r"\b(no,?\s*that'?s? wrong|actually|not like that|instead|wrong way|"
    r"told you|already said|stop doing|don'?t do that)\b",
    re.IGNORECASE,
)


def _is_soul_candidate(user_msg: str) -> bool:
    """Heuristic: is this message likely to contain a stable, cross-session preference?

    Returns True if the message is long enough (>20 chars) AND contains an
    explicit preference signal or correction.

    Conservative: prefer false negatives (miss a preference, goes to semantic.db)
    over false positives (soul bloat). The duplicate-guard in
    _maybe_propose_soul_edit also prevents churn.
    """
    msg = user_msg.strip()
    if len(msg) < 20:
        return False
    has_signal = bool(_EXPLICIT_PREF_RE.search(msg) or _CORRECTION_RE.search(msg))
    return has_signal


def _normalize_pref(text: str) -> str:
    """Normalize a preference string for duplicate detection."""
    return re.sub(r"\s+", " ", text.lower().strip())


async def _maybe_propose_soul_edit(ctx: ReflectionContext) -> None:
    """Propose a soul.edit if the turn contains a stable explicit preference.

    Reflection-proposed soul edits are constrained to ``append_item`` ONLY
    (never replace_section, remove_item, or identity).

    The self-permission content filter is applied more strictly here:
    rejection is silent (emits soul.audit blocked, no model round-trip).

    Heuristic constraints:
    - Only propose if soul_manager is present and edits budget is available.
    - Only propose for Known Preferences (never for Operating Principles).
    - Duplicate-guard: skip if the preference (normalized) is already present.
    - Respects the 1-edit-per-turn rate limit (soul_edits_this_turn).
    """
    if ctx.soul_manager is None:
        return
    if ctx.soul_edits_this_turn >= 1:
        return

    if not _is_soul_candidate(ctx.user_message):
        return

    # Build a short preference statement from the user message.
    # Keep it simple: truncate to 150 chars and clean up.
    user_msg = ctx.user_message.strip()
    pref_text = user_msg[:150].rstrip() if len(user_msg) > 150 else user_msg

    # Duplicate-guard: check if a similar preference already exists
    existing = ctx.soul_manager.soul.known_preferences
    existing_norm = _normalize_pref(existing)
    pref_norm = _normalize_pref(pref_text)
    # Simple substring check on normalized text
    if pref_norm in existing_norm:
        logger.debug(
            "reflector.soul_edit_skip turn=%s: preference already in soul Known Preferences",
            ctx.turn_id,
        )
        return

    # Apply self-permission filter strictly on the reflection path
    # (silent rejection - emit soul.audit blocked, no model round-trip).
    from echo_brain.soul.editor import _check_self_permission  # type: ignore[reportPrivateUsage]  # noqa: PLC0415

    matched = _check_self_permission(pref_text)

    # Use the real notify from ctx so soul.audit / soul.changed events reach Swift.
    # Fall back to a no-op only when ctx.notify is None (e.g. unit tests).
    async def _noop_notify(method: str, params: dict[str, Any]) -> None:
        pass

    _real_notify = ctx.notify if ctx.notify is not None else _noop_notify

    if matched is not None:
        logger.warning(
            "reflector.soul_edit_blocked turn=%s: self_permission_rejected matched=%r",
            ctx.turn_id, matched,
        )
        # Emit soul.audit blocked so the rejection is visible in the activity log.
        from echo_brain.soul.editor import _emit_soul_audit  # type: ignore[reportPrivateUsage]  # noqa: PLC0415

        await _emit_soul_audit(
            notify=_real_notify,
            tool="soul.edit",
            section="known_preferences",
            operation="append_item",
            outcome="blocked",
            reason=f"self_permission_rejected (reflection path): {matched!r}",
            old_version=ctx.soul_manager.soul.frontmatter.version,
            new_version=ctx.soul_manager.soul.frontmatter.version,
            user_confirmed=False,
            turn_id=ctx.turn_id,
        )
        return

    logger.info(
        "reflector.soul_edit_propose turn=%s: stable preference candidate detected",
        ctx.turn_id,
    )

    from echo_brain.soul.editor import handle_soul_edit  # noqa: PLC0415

    def _on_commit() -> None:
        ctx.soul_edits_this_turn += 1
        if ctx.soul_edit_commit_cb is not None:
            ctx.soul_edit_commit_cb()

    async def _no_confirm(title: str, body: str, diff: str) -> bool:
        # No confirmation needed for reflection-path Known Preferences appends.
        return True

    # Only append_item is allowed from the reflection path.
    ok, msg = await handle_soul_edit(
        args={
            "section": "known_preferences",
            "operation": "append_item",
            "content": pref_text,
            "reason": "Stable explicit preference detected in conversation",
        },
        soul_manager=ctx.soul_manager,
        soul_edits_this_turn=ctx.soul_edits_this_turn,
        on_commit=_on_commit,
        ui_confirm_fn=_no_confirm,
        notify=_real_notify,
        turn_id=ctx.turn_id,
    )
    if ok:
        logger.info(
            "reflector.soul_edit_committed turn=%s: Known Preferences updated",
            ctx.turn_id,
        )
    else:
        logger.debug(
            "reflector.soul_edit_rejected turn=%s: %s", ctx.turn_id, msg
        )
