"""Main agent loop.

Entry point: ``run_turn`` - called from the ``handle_user_message`` RPC handler.

Per-turn lifecycle:
1. Validate and persist user turn to episodic memory.
2. Register interrupt event.
3. Run the inner turn coroutine under a 300-second wall-clock cap.
4. On timeout/Bedrock error: emit ``ui.show_in_chat`` system message.
5. Always emit exactly one ``stream.done``.

Inner turn (``_run_turn_inner``):
- Assemble context (system prompt + episodic tail + tools).
- Stream Bedrock Converse events.
- On text delta: emit ``stream.token``.
- On tool use: validate input, emit ``stream.tool_call``, dispatch Swift RPC
  with 30-second timeout, emit ``stream.tool_result``, feed result back.
- On Action Gate RPC errors (-32000/-32001/-32002/-32602): feed system-role
  messages back to the model and continue the turn.
- Repeated-denial backstop: third semantically-similar denial in a turn
  is auto-blocked client-side.
- Enforce caps: 20 tool calls, 300 s wall-clock, 200K tokens.
- Persist assistant + tool turns to episodic memory.

NotifyFn signature:

    NotifyFn = Callable[[str, dict[str, Any]], Coroutine[Any, Any, None]]

    The first argument is the RPC method (e.g. "stream.token", "ui.show_in_chat").
    The second argument is the params dict.

Note: _run_turn_inner contains its own Bedrock-streaming + tool-dispatch body
that is structurally parallel to executor._drive_tool_loop (heartbeat). The
foreground-specific concerns are deeply interleaved (denial backstop, soul.edit
intercept, stream notifications, per-tool episodic persistence, tool input
validation), so a bug fix in common RPC error handling MUST be applied to both
this file and executor.py until they are unified.
"""
from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import re
import uuid
from typing import Any, Callable, Coroutine, cast

from echo_brain.agent.interrupt import clear_interrupt, register_interrupt
from echo_brain.context.engine import AssembledContext, ContextEngine
from echo_brain.context.episodic import EpisodicStore
from echo_brain.llm.bedrock import (
    BedrockClient,
    BedrockInvalidRequestError,
    BedrockUnavailableError,
)
from echo_brain.llm.prompt_assembly import (
    DEFAULT_EPISODIC_TAIL_N,
    MessageTooLargeError,
    assemble,
    sanitize_converse_messages,
)
from echo_brain.llm.tool_protocol import (
    ToolStreamAccumulator,
    ToolUse,
    TextDelta,
    make_tool_result_block,
    to_bedrock_tool_use_block,
    truncate_for_model,
    truncate_for_ui,
)
from echo_brain.rpc.schema import RPCCallError

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# BudgetClock: wall-clock turn budget with pause/resume support
# ---------------------------------------------------------------------------


class BudgetClock:
    """Track "accrued active time" for the per-turn wall-clock budget.

    Time spent waiting inside ``ui.ask_user`` does NOT count against the
    5-minute turn budget. The clock can be paused/resumed any number of times.

    Usage:
        clock = BudgetClock(budget_seconds=300.0)
        # ... work ...
        async with clock.paused():
            result = await rpc_client.call("ui.ask_user", ...)
        # ... work continues; deadline shifted forward by pause duration ...
        if clock.is_expired():
            raise asyncio.TimeoutError()

    Implementation:
        ``deadline`` is computed as ``start + budget_seconds`` and then
        SHIFTED FORWARD by the duration of each pause. ``is_expired()``
        compares the current wall-clock time against the shifted deadline.
    """

    def __init__(self, budget_seconds: float) -> None:
        import time as _time
        self._budget = budget_seconds
        self._start = _time.monotonic()
        self._deadline = self._start + budget_seconds
        self._pause_start: float | None = None

    def is_expired(self) -> bool:
        """Return True if the accrued active time exceeds the budget."""
        import time as _time
        if self._pause_start is not None:
            # Currently paused: active time is frozen; cannot be expired.
            return False
        return _time.monotonic() >= self._deadline

    def remaining_seconds(self) -> float:
        """Return the number of active seconds remaining (may be negative)."""
        import time as _time
        if self._pause_start is not None:
            return self._deadline - self._pause_start
        return self._deadline - _time.monotonic()

    def _pause(self) -> None:
        """Record the pause start timestamp."""
        import time as _time
        if self._pause_start is None:
            self._pause_start = _time.monotonic()

    def _resume(self) -> None:
        """Shift deadline forward by the pause duration."""
        import time as _time
        if self._pause_start is not None:
            pause_duration = _time.monotonic() - self._pause_start
            self._deadline += pause_duration
            self._pause_start = None

    class _PauseContext:
        def __init__(self, clock: "BudgetClock") -> None:
            self._clock = clock

        async def __aenter__(self) -> "BudgetClock._PauseContext":
            self._clock._pause()
            return self

        async def __aexit__(self, *_: object) -> None:
            self._clock._resume()

    def paused(self) -> "_PauseContext":
        """Async context manager that pauses the budget clock for its duration.

        Example::

            async with budget_clock.paused():
                result = await rpc_client.call("ui.ask_user", params)

        While the context is active, ``is_expired()`` always returns False and
        the deadline is shifted forward on exit by the time spent inside.
        """
        return self._PauseContext(self)


# ---------------------------------------------------------------------------
# Type alias
# ---------------------------------------------------------------------------

# NotifyFn: (method: str, params: dict) -> Coroutine
# Used for all outgoing notifications (stream.*, ui.*).
NotifyFn = Callable[[str, dict[str, Any]], Coroutine[Any, Any, None]]

# ---------------------------------------------------------------------------
# Per-turn budget constants
# ---------------------------------------------------------------------------

_MAX_TOOL_CALLS = 20
_WALL_CLOCK_TIMEOUT_S = 300.0  # 5 minutes
_MAX_INPUT_TOKENS = 200_000
_TOOL_RPC_TIMEOUT_S = 30.0

# ---------------------------------------------------------------------------
# Action Gate RPC error codes
# ---------------------------------------------------------------------------

_CODE_BLOCKED = -32000    # Tool permission denied (policy)
_CODE_CANCELLED = -32001  # User cancelled
_CODE_TIMEOUT = -32002    # RPC timeout
_CODE_BRAIN_UNHEALTHY = -32003
_CODE_INVALID_PARAMS = -32602  # e.g. binary file, reserved path

# How many prior denials before auto-blocking a repeated attempt.
_DENIAL_AUTO_BLOCK_THRESHOLD = 2  # after 2 denials, the 3rd is auto-blocked


# ---------------------------------------------------------------------------
# Repeated-denial backstop helpers
# ---------------------------------------------------------------------------


def _primary_string_arg(tool_name: str, args: dict[str, Any]) -> str:
    """Extract the primary string argument for similarity comparison.

    Heuristic:
    - exec.terminal, exec.js: the ``command`` / ``code`` field.
    - files.*: the ``path`` field.
    - input.execute_macro: full JSON serialisation.
    - Others: full JSON serialisation.
    """
    if tool_name in ("exec.terminal",):
        val = args.get("command", "")
        return str(val)
    if tool_name in ("exec.js",):
        val = args.get("code", "")
        return str(val)
    if tool_name.startswith("files."):
        val = args.get("path", "")
        return str(val)
    # Fallback: whole args as JSON
    return json.dumps(args, sort_keys=True)


def _args_cwd(args: dict[str, Any]) -> str:
    """Return the ``cwd`` field if present, else empty string."""
    return str(args.get("cwd", ""))


def _similarity_ratio(a: str, b: str) -> float:
    """Approximate string similarity in [0.0, 1.0].

    Uses a stdlib-only approximation:
        ratio = (len(common_prefix) + len(common_suffix)) / max(len(a), len(b))

    This is a cheap approximation, not the standard Levenshtein ratio, but it
    is sufficient for the repeated-denial backstop:
    - The same command repeated verbatim → ratio = 1.0 (caught).
    - Minor whitespace/flag differences → high ratio (caught if > 70%).
    - Completely different commands → low ratio (not caught, correct).
    ``python-Levenshtein`` is not required; this avoids adding a dependency.
    Can be defeated by adversarial padding but the model has no incentive to
    evade its own self-loop guard.
    """
    if not a and not b:
        return 1.0
    if not a or not b:
        return 0.0
    denom = max(len(a), len(b))
    if denom == 0:
        return 1.0

    # Common prefix length
    prefix_len = 0
    for ca, cb in zip(a, b):
        if ca != cb:
            break
        prefix_len += 1

    # Common suffix length (don't double-count prefix chars)
    suffix_len = 0
    min_remaining = min(len(a) - prefix_len, len(b) - prefix_len)
    for i in range(1, min_remaining + 1):
        if a[-i] != b[-i]:
            break
        suffix_len += 1

    common = prefix_len + suffix_len
    return common / denom


def _is_similar_denial(
    tool_name: str,
    args: dict[str, Any],
    prior_primary: str,
    prior_cwd: str,
) -> bool:
    """Return True if the given call is semantically similar to a prior denial.

    Criteria:
    - Same tool (caller already checks this).
    - Same ``cwd`` (if applicable).
    - Similarity ratio of the primary string arg >= 70%.
    """
    if _args_cwd(args) != prior_cwd:
        return False
    primary = _primary_string_arg(tool_name, args)
    ratio = _similarity_ratio(primary, prior_primary)
    return ratio >= 0.70


class _DenialLog:
    """Per-turn denial tracker for the repeated-denial backstop.

    Stores, per tool name, a list of (primary_string_arg, cwd) pairs for
    denied/cancelled calls. On the third semantically-similar attempt the
    caller should auto-block without contacting Swift.
    """

    def __init__(self) -> None:
        # tool_name -> list of (primary_str, cwd) tuples
        self._log: dict[str, list[tuple[str, str]]] = {}

    def record_denial(self, tool_name: str, args: dict[str, Any]) -> None:
        """Record a denied/cancelled call."""
        primary = _primary_string_arg(tool_name, args)
        cwd = _args_cwd(args)
        if tool_name not in self._log:
            self._log[tool_name] = []
        self._log[tool_name].append((primary, cwd))

    def should_auto_block(self, tool_name: str, args: dict[str, Any]) -> bool:
        """Return True if this call should be auto-blocked (denial threshold exceeded).

        True when there are already >= _DENIAL_AUTO_BLOCK_THRESHOLD similar
        prior denials for this tool in this turn.
        """
        prior_entries = self._log.get(tool_name, [])
        if len(prior_entries) < _DENIAL_AUTO_BLOCK_THRESHOLD:
            return False
        # Check if this attempt is similar to enough prior denials
        similar_count = sum(
            1
            for primary, cwd in prior_entries
            if _is_similar_denial(tool_name, args, primary, cwd)
        )
        return similar_count >= _DENIAL_AUTO_BLOCK_THRESHOLD


# ---------------------------------------------------------------------------
# Public entry point
# ---------------------------------------------------------------------------


async def run_turn(
    text: str,
    request_id: str,
    attachments: list[Any] | None,
    notify: NotifyFn,
    episodic: EpisodicStore,
    bedrock: BedrockClient,
    rpc_client: Any | None = None,  # RPCClient for Swift calls; None in tests
    config: dict[str, Any] | None = None,
    phase: int = 2,  # production default; tests may pass phase=1
    context_engine: ContextEngine | None = None,  # context engine (phase >= 3)
    soul_manager: Any | None = None,  # None disables soul editing
    spend_tracker: Any | None = None,  # None disables spend-cap check
) -> None:
    """Run one user turn end-to-end.

    Streams ``stream.token`` / ``stream.tool_call`` / ``stream.tool_result``
    via *notify*. Concludes with exactly one ``stream.done``.
    Errors result in a ``ui.show_in_chat`` system message followed by ``stream.done``.

    Args:
        text:          The user's message text.
        request_id:    Unique id for this turn (generated by ``handle_user_message``).
        attachments:   Attachments are not yet supported; passing a non-empty list
                       causes an immediate error response.
        notify:        Async callable: ``await notify(method, params)``.
        episodic:      EpisodicStore instance.
        bedrock:       BedrockClient instance.
        rpc_client:    RPCClient for Swift tool calls. None disables tool dispatch.
        config:        Optional config dict.
        phase:         Product phase (1, 2, 3, or 4). Controls system prompt + tool set.
                       Production handler passes 2; tests default to 2 but may pass 1.
        soul_manager:  SoulManager for soul.edit intercepts. None disables soul editing.
        spend_tracker: SpendTracker for monthly spend-cap pre-flight check. If provided,
                       emits ui.confirm when the turn would push spend over the cap.
                       None disables the check.
    """
    # Reject attachments immediately (not yet supported).
    if attachments:
        await notify(
            "ui.show_in_chat",
            {
                "role": "system",
                "content": "Attachments are not supported in this version.",
            },
        )
        await notify("stream.done", {"request_id": request_id, "final_text": ""})
        return

    # Register the interrupt event for this turn.
    interrupt_event = await register_interrupt(request_id)
    final_text: str = ""

    # Build a BudgetClock so wall-clock time spent inside ui.ask_user does NOT
    # accrue against the 5-minute cap. The inner loop checks clock.is_expired()
    # before each Bedrock call.
    budget_clock = BudgetClock(budget_seconds=_WALL_CLOCK_TIMEOUT_S)

    try:
        final_text = await _run_turn_inner(
            text=text,
            request_id=request_id,
            interrupt_event=interrupt_event,
            notify=notify,
            episodic=episodic,
            bedrock=bedrock,
            rpc_client=rpc_client,
            config=config,
            phase=phase,
            context_engine=context_engine,
            soul_manager=soul_manager,
            spend_tracker=spend_tracker,
            budget_clock=budget_clock,
        )
    except asyncio.TimeoutError:
        logger.error("Turn %r exceeded 5-minute wall-clock budget", request_id)
        await notify(
            "ui.show_in_chat",
            {
                "role": "system",
                "content": "Turn exceeded the 5-minute time limit. Please try again.",
                "metadata": {"kind": "timeout"},
            },
        )
        # Persist error turn
        await _safe_append(
            episodic,
            "assistant",
            "",
            {"error": "wall_clock_timeout", "request_id": request_id},
        )
    except BedrockInvalidRequestError as exc:
        short_msg = str(exc)
        logger.error(
            "Bedrock invalid request for turn %r (bug in prompt assembly): %s",
            request_id,
            short_msg,
        )
        await notify(
            "ui.show_in_chat",
            {
                "role": "system",
                "content": (
                    "Echo built an invalid request to Bedrock (this is a bug, "
                    f"not a network problem). Details: {short_msg}. "
                    "The conversation has been repaired — retrying should work."
                ),
                "metadata": {"kind": "bedrock_invalid_request"},
            },
        )
        await _safe_append(
            episodic,
            "assistant",
            "",
            {"error": "bedrock_invalid_request", "request_id": request_id},
        )
    except BedrockUnavailableError as exc:
        short_msg = str(exc)
        logger.error("Bedrock unavailable for turn %r: %s", request_id, short_msg)
        await notify(
            "ui.show_in_chat",
            {
                "role": "system",
                "content": (
                    f"Cannot reach AWS Bedrock right now. Details: {short_msg}. "
                    "Check your credentials and network."
                ),
                "metadata": {"kind": "bedrock_unreachable"},
            },
        )
        await _safe_append(
            episodic,
            "assistant",
            "",
            {"error": "bedrock_unreachable", "request_id": request_id},
        )
    except MessageTooLargeError as exc:
        logger.error("Message too large for turn %r: %s", request_id, exc)
        await notify(
            "ui.show_in_chat",
            {
                "role": "system",
                "content": (
                    "Your message is too large to process (over 200K tokens). "
                    "Please shorten it."
                ),
                "metadata": {"kind": "message_too_large"},
            },
        )
    except Exception as exc:  # broad: last resort; log class + message, not full params
        logger.error(
            "Unexpected error in turn %r: %s: %s",
            request_id,
            type(exc).__name__,
            exc,
            exc_info=True,
        )
        await notify(
            "ui.show_in_chat",
            {
                "role": "system",
                "content": f"An unexpected error occurred: {type(exc).__name__}.",
                "metadata": {"kind": "internal_error"},
            },
        )
    finally:
        # INVARIANT: exactly one stream.done per turn.
        await notify(
            "stream.done", {"request_id": request_id, "final_text": final_text}
        )
        await clear_interrupt(request_id)


# ---------------------------------------------------------------------------
# Spend cap confirm helper
# ---------------------------------------------------------------------------


async def _spend_cap_confirm(
    reason: str,
    notify: NotifyFn,
    rpc_client: Any | None,
    request_id: str,
) -> bool:
    """Show a ui.confirm dialog for the spend cap pre-flight check.

    Returns True if the user confirms (or if rpc_client is None, i.e. test mode).
    Returns False if the user cancels or the RPC times out.
    """
    if rpc_client is None:
        # Test mode: no real Swift call; auto-confirm
        return True
    try:
        result = await asyncio.wait_for(
            rpc_client.call(
                "ui.confirm",
                {
                    "title": "Monthly spend cap warning",
                    "body": reason + "\n\nContinue with this turn?",
                    "danger": False,
                },
            ),
            timeout=_TOOL_RPC_TIMEOUT_S,
        )
        r = result if isinstance(result, dict) else {}
        choice: str = str(cast(dict[str, Any], r).get("choice", "cancel"))
        confirmed = choice not in ("cancel", "no")
        logger.info(
            "spend_cap.preflight request_id=%s choice=%s confirmed=%s",
            request_id,
            choice,
            confirmed,
        )
        return confirmed
    except Exception as exc:
        # On error (timeout, RPC unavailable): allow the turn to proceed.
        logger.warning(
            "spend_cap.preflight_confirm_failed request_id=%s error=%s: defaulting to allow",
            request_id,
            exc,
        )
        return True


# ---------------------------------------------------------------------------
# ui.ask_user: blocking RPC call with budget-clock pause
# ---------------------------------------------------------------------------


async def call_ui_ask_user(
    rpc_client: Any,
    params: dict[str, Any],
    budget_clock: "BudgetClock",
    request_id: str,
) -> dict[str, Any]:
    """Call the ``ui.ask_user`` Swift RPC with the budget clock paused.

    This is the only call site for ``ui.ask_user`` in the brain. It enforces:
      1. The turn-budget clock is paused while awaiting the user.
      2. Heartbeat ticks must never call ui.ask_user (enforced upstream by
         the heartbeat executor not offering the tool).
      3. On brain-side transport error (Swift crash, reconnect, etc.), the
         awaitable rejects with an RPCCallError or asyncio.CancelledError;
         the caller propagates it up to run_turn which emits stream.done.
      4. A user "Stop" interrupt while ask_user is pending is queued: the
         interrupt flag is set but the brain stays paused until the user
         answers. The loop checks interrupt_event.is_set() after this
         function returns and bails if needed.

    Args:
        rpc_client:   Swift RPC client; may be None in test mode.
        params:       UIAskUserParams-compatible dict.
        budget_clock: The turn's BudgetClock; paused for the duration.
        request_id:   The active turn's request_id (for logging).

    Returns:
        A dict matching UIAskUserResult: {"value": str, "cancelled": bool}.
        In test mode (rpc_client is None), returns {"value": "", "cancelled": False}.
    """
    # Heartbeat ticks must not reach this call. The heartbeat executor uses
    # rpc_client=None and does not include ui.ask_user in the tool catalog.
    if rpc_client is None:
        # Test / stub mode: auto-answer with empty string.
        logger.debug(
            "call_ui_ask_user request_id=%s: stub mode, returning empty answer",
            request_id,
        )
        return {"value": "", "cancelled": False}

    logger.info(
        "call_ui_ask_user request_id=%s kind=%s prompt_len=%d",
        request_id,
        params.get("kind"),
        len(str(params.get("prompt", ""))),
    )

    # Pause the budget clock for the entire duration of the user interaction.
    # The deadline is shifted forward by the pause duration on exit.
    async with budget_clock.paused():
        result = await rpc_client.call("ui.ask_user", params)

    result_dict: dict[str, Any] = result if isinstance(result, dict) else {}
    logger.info(
        "call_ui_ask_user request_id=%s answered value_len=%d cancelled=%s",
        request_id,
        len(str(result_dict.get("value", ""))),
        result_dict.get("cancelled", False),
    )
    return result_dict


# ---------------------------------------------------------------------------
# Inner turn coroutine
# ---------------------------------------------------------------------------


async def _run_turn_inner(
    text: str,
    request_id: str,
    interrupt_event: asyncio.Event,
    notify: NotifyFn,
    episodic: EpisodicStore,
    bedrock: BedrockClient,
    rpc_client: Any | None,
    config: dict[str, Any] | None,
    phase: int,
    context_engine: ContextEngine | None = None,
    soul_manager: Any | None = None,
    spend_tracker: Any | None = None,
    budget_clock: BudgetClock | None = None,
) -> str:
    """Core agent loop. Returns the accumulated assistant text.

    Persists the user turn, then enters the Bedrock streaming loop.
    Handles tool calls, Action Gate denials, interrupt checks, and budget
    enforcement. Persists the assistant turn at the end.

    budget_clock: BudgetClock instance created by run_turn. If None
    (e.g. tests that call this directly), a fresh clock is created so the
    5-minute cap still applies.
    """
    # Ensure there is always a budget clock; tests may not pass one.
    if budget_clock is None:
        budget_clock = BudgetClock(budget_seconds=_WALL_CLOCK_TIMEOUT_S)
    cfg = config or {}
    tail_n: int = int(cfg.get("episodic_tail_n", DEFAULT_EPISODIC_TAIL_N))

    # Persist user turn.
    turn_id = await episodic.append_turn("user", text, {"request_id": request_id})

    # Pre-flight spend-cap check.
    # Heartbeat ticks do not run pre-flight (no user available; hard-stop is
    # enforced in the heartbeat scheduler instead). User turns get a prompt at
    # 100% of the cap and a hard-stop at 110% (enforced in handle_user_message).
    if spend_tracker is not None:
        from echo_brain.llm.bedrock import DEFAULT_MAIN_MODEL_ID as _DEFAULT_MODEL  # noqa: PLC0415
        _preflight_model: str = getattr(bedrock, "_model_id", _DEFAULT_MODEL)
        # Build a minimal messages list for the estimate (actual messages
        # assembled below; use text as a proxy for input size)
        _proxy_msgs: list[dict[str, Any]] = [{"role": "user", "content": text}]
        _estimated = spend_tracker.pre_flight_estimate(
            messages=_proxy_msgs,
            model_id=_preflight_model,
        )
        _current_total = await spend_tracker.get_current_total()
        _should_prompt, _reason = spend_tracker.should_prompt_user(
            estimated_cost=_estimated,
            current_total_usd=_current_total,
        )
        if _should_prompt:
            # Emit ui.confirm to ask the user whether to proceed.
            # On cancel: emit -32001 friendly message + return immediately.
            _confirmed = await _spend_cap_confirm(
                reason=_reason,
                notify=notify,
                rpc_client=rpc_client,
                request_id=request_id,
            )
            if not _confirmed:
                _cancel_msg = (
                    "Turn cancelled: approaching monthly Bedrock spend cap. "
                    "You can adjust the cap in Settings."
                )
                # Emit as stream.token so the message appears in the chat stream
                # and is captured in stream.done final_text.
                await notify(
                    "stream.token",
                    {"request_id": request_id, "delta": _cancel_msg},
                )
                return _cancel_msg

    # Use ContextEngine for full context assembly when available.
    assembled_ctx: AssembledContext | None = None
    if phase >= 3 and context_engine is not None:
        try:
            conv_id = await episodic.ensure_open_conversation()
            assembled_ctx = await context_engine.assemble_context(
                user_message=text,
                conversation_id=conv_id,
            )
            history_turns = assembled_ctx.episodic_turns
        except Exception as exc:  # non-fatal: fall back to basic episodic
            logger.warning("loop.context_engine_failed: %s", exc)
            history_turns = await episodic.last_n_turns(n=tail_n)
    else:
        # Basic episodic history only.
        history_turns = await episodic.last_n_turns(n=tail_n)

    # Assemble context - use the phase parameter for system prompt + tools.
    # Pass soul to assemble() for injection at the top of the system prompt
    # when soul_manager is available.
    _soul_for_prompt = soul_manager.soul if soul_manager is not None else None
    context = assemble(
        user_message=text,
        last_n_turns=history_turns,
        tools_phase=phase,
        config=cfg,
        assembled_context=assembled_ctx,
        soul=_soul_for_prompt,
    )
    messages: list[dict[str, Any]] = context["messages"]
    system: list[dict[str, Any]] = context["system"]
    tools: list[dict[str, Any]] = context["tools"]

    assistant_text = ""
    tool_call_count = 0
    total_input_tokens = 0
    interrupted = False
    # Per-turn soul-edit rate limit: max 1 committed edit per turn.
    soul_edits_this_turn = 0

    # Per-turn denial log for the repeated-denial backstop.
    denial_log = _DenialLog()

    # Track text offset so we can extract per-iteration text for intermediate
    # assistant turn persistence. Each Bedrock iteration may produce some text
    # before emitting toolUse blocks; we persist an intermediate assistant turn
    # per iteration so the episodic history faithfully mirrors the in-memory
    # messages list (toolUse blocks must be paired with toolResult blocks in the
    # reassembled history, or Bedrock raises ValidationException next turn).
    _iteration_text_offset: int = 0

    while True:
        # --- Check interrupt before each Bedrock call ---
        if interrupt_event.is_set():
            interrupted = True
            break

        # --- Check budget clock before each Bedrock call ---
        # ui.ask_user pauses the clock via budget_clock.paused().
        # Time spent waiting on the user does not accrue against the 5-minute cap.
        if budget_clock.is_expired():
            raise asyncio.TimeoutError()

        # --- Pre-flight token check ---
        estimated_tokens = bedrock.count_tokens(messages)
        if estimated_tokens > _MAX_INPUT_TOKENS:
            logger.warning(
                "Turn %r: estimated input tokens %d > %d; trimming history",
                request_id,
                estimated_tokens,
                _MAX_INPUT_TOKENS,
            )
            # Re-assemble with trimming
            context = assemble(
                user_message=text,
                last_n_turns=[],  # history already in messages; start clean
                tools_phase=phase,
                config=cfg,
            )
            messages = context["messages"]

        # --- Stream from Bedrock ---
        accumulator = ToolStreamAccumulator()
        tool_uses_this_iteration: list[ToolUse] = []

        # Apply sanitizer immediately before each Bedrock call (defence-in-depth).
        # This repairs any structural inconsistencies introduced by interrupts,
        # history reassembly, or trimming.
        messages = sanitize_converse_messages(messages)

        async for event in await bedrock.converse_stream(
            messages=messages,
            system=system,
            tools=tools,
        ):
            # Check interrupt between chunks
            if interrupt_event.is_set():
                interrupted = True
                break

            # Track token usage if reported
            if "metadata" in event:
                usage = event.get("metadata", {}).get("usage", {})
                if usage:
                    total_input_tokens = usage.get("inputTokens", total_input_tokens)

            # Feed to accumulator
            results = accumulator.feed(event)
            for item in results:
                if isinstance(item, TextDelta):
                    assistant_text += item.text
                    await notify(
                        "stream.token",
                        {"request_id": request_id, "delta": item.text},
                    )
                else:
                    # ToolUse (accumulator only emits TextDelta or ToolUse)
                    tool_uses_this_iteration.append(item)

        if interrupted:
            break

        # Record actual cost of the Bedrock call that just finished.
        # Runs once per iteration of the tool loop (each iteration = one Converse call).
        # Exception-isolated: a tracker failure must never break a turn.
        # The clear is unconditional - last_usage must always be reset after a
        # call site reads it so stale data never cross-contaminates the next call.
        _loop_usage: dict[str, Any] | None = getattr(bedrock, "last_usage", None)
        bedrock.last_usage = None  # always clear, even if spend_tracker is None
        if spend_tracker is not None and _loop_usage is not None:
            try:
                from echo_brain.llm.bedrock import DEFAULT_MAIN_MODEL_ID as _DEFAULT_MAIN  # noqa: PLC0415
                await spend_tracker.record_converse_cost(
                    model_id=getattr(bedrock, "_model_id", _DEFAULT_MAIN),
                    input_tokens=int(_loop_usage.get("inputTokens", 0)),
                    output_tokens=int(_loop_usage.get("outputTokens", 0)),
                )
            except Exception as _rec_exc:  # non-fatal: tracker failure must not break a turn
                logger.warning("loop.spend_record_failed (non-fatal): %s", _rec_exc)

        # --- Process tool uses from this iteration ---
        if not tool_uses_this_iteration:
            # No tools: turn is complete
            break

        # Extract text produced in THIS iteration only (before toolUse blocks).
        iteration_text = assistant_text[_iteration_text_offset:]
        _iteration_text_offset = len(assistant_text)

        # Build next message: append the assistant response with tool use blocks,
        # then process each tool call.
        tool_use_content: list[dict[str, Any]] = []
        if iteration_text:
            tool_use_content.append({"text": iteration_text})
        for tu in tool_uses_this_iteration:
            # Use the wire (underscored) tool name in the history so it lines
            # up with the toolSpec list Bedrock receives on the next turn.
            # The internal ToolUse keeps the canonical dotted name; the helper
            # rewrites it for the wire boundary.
            tool_use_content.append({"toolUse": to_bedrock_tool_use_block(tu)})
        messages.append({"role": "assistant", "content": tool_use_content})

        # Persist an intermediate assistant turn for this iteration.
        # This ensures the episodic history mirrors the in-memory messages list:
        # each assistant turn with toolUse blocks is paired with the immediately
        # following tool turns so history reassembly produces valid Bedrock input.
        # tool_uses stores the wire-format blocks (underscored names + input).
        _iter_tool_uses_meta: list[dict[str, Any]] = [
            to_bedrock_tool_use_block(tu) for tu in tool_uses_this_iteration
        ]
        await _safe_append(
            episodic,
            "assistant",
            iteration_text,
            {
                "request_id": request_id,
                "tool_uses": _iter_tool_uses_meta,
                "iteration": True,  # marks this as an intermediate (not final) turn
                "interrupted": False,
                "input_tokens": total_input_tokens,
            },
        )

        # Process each tool call; collect results into a single user message
        tool_results_content: list[dict[str, Any]] = []

        for tu in tool_uses_this_iteration:
            # --- Budget check ---
            if tool_call_count >= _MAX_TOOL_CALLS:
                logger.warning(
                    "Turn %r: tool-call budget exhausted (%d/%d)",
                    request_id,
                    tool_call_count,
                    _MAX_TOOL_CALLS,
                )
                tool_results_content.append(
                    make_tool_result_block(
                        tu.tool_use_id,
                        "error: tool-call budget exhausted",
                        is_error=True,
                    )
                )
                continue

            tool_call_count += 1

            # Validate input before dispatching
            validation_error = _validate_tool_input(tu)
            if validation_error:
                logger.warning(
                    "Turn %r: tool %r input validation failed: %s",
                    request_id,
                    tu.name,
                    validation_error,
                )
                tool_results_content.append(
                    make_tool_result_block(
                        tu.tool_use_id,
                        f"error: {validation_error}",
                        is_error=True,
                    )
                )
                continue

            # Check repeated-denial backstop BEFORE emitting stream.tool_call.
            if denial_log.should_auto_block(tu.name, tu.input):
                logger.warning(
                    "agent.audit tool=%s turn=%s outcome=auto_blocked "
                    "reason=repeated_denial",
                    tu.name,
                    request_id,
                )
                # Emit stream.tool_call for traceability.
                args_summary = _redact_args_summary(tu.name, tu.input)
                await notify(
                    "stream.tool_call",
                    {
                        "request_id": request_id,
                        "tool": tu.name,
                        "args": args_summary,
                        "gate_state": "blocked",
                    },
                )
                # Synthesize -32000 response client-side (no RPC)
                synthetic_content = (
                    f"Tool '{tu.name}' was blocked: repeated_denial. "
                    "Suggest an alternative or ask the user for guidance."
                )
                await notify(
                    "stream.tool_result",
                    {
                        "request_id": request_id,
                        "tool": tu.name,
                        "result_summary": f"{tu.name}: auto-blocked (repeated_denial)",
                    },
                )
                tool_results_content.append(
                    make_tool_result_block(
                        tu.tool_use_id,
                        synthetic_content,
                        is_error=True,
                    )
                )
                # Check interrupt after each tool
                if interrupt_event.is_set():
                    interrupted = True
                    break
                continue

            # Emit stream.tool_call (with redacted args summary)
            args_summary = _redact_args_summary(tu.name, tu.input)
            await notify(
                "stream.tool_call",
                {
                    "request_id": request_id,
                    "tool": tu.name,
                    "args": args_summary,
                },
            )

            # Audit log: record tool + args_hash, NOT raw args (to avoid logging
            # sensitive content). Audit rows for tool invocations are written by
            # the Swift tool handlers; this stderr log is a backup/debug trail.
            args_hash = hashlib.sha256(
                json.dumps(tu.input, sort_keys=True).encode()
            ).hexdigest()[:12]
            logger.info(
                "agent.audit tool=%s args_hash=%s turn=%s",
                tu.name,
                args_hash,
                request_id,
            )

            # Dispatch Swift RPC with 30-second timeout
            rpc_result: dict[str, Any] = {}
            rpc_error: bool = False
            model_content: str = ""
            tool_handled_as_gate_response = False

            # Intercept soul.edit before Swift dispatch.
            # soul.edit is Python-internal and must not go through Swift RPC.
            # Rate-limit: max 1 committed soul edit per turn.
            if tu.name == "soul.edit" and soul_manager is not None:
                from echo_brain.soul.editor import handle_soul_edit  # noqa: PLC0415

                def _soul_edit_on_commit() -> None:
                    nonlocal soul_edits_this_turn
                    soul_edits_this_turn += 1

                async def _ui_confirm(title: str, body: str, diff: str) -> bool:
                    """Call Swift ui.confirm for soul-edit confirmations."""
                    if rpc_client is None:
                        return True  # test mode: auto-confirm
                    try:
                        result = await asyncio.wait_for(
                            rpc_client.call(
                                "ui.confirm",
                                {
                                    "title": title,
                                    "body": body + ("\n\n" + diff if diff else ""),
                                    "danger": True,
                                },
                            ),
                            timeout=_TOOL_RPC_TIMEOUT_S,
                        )
                        r = result if isinstance(result, dict) else {}
                        return str(r.get("choice", "cancel")) not in ("cancel", "no")
                    except Exception as exc:
                        logger.warning("soul.edit ui.confirm failed: %s", exc)
                        return False  # decline on error

                ok, soul_msg = await handle_soul_edit(
                    args=tu.input,
                    soul_manager=soul_manager,
                    soul_edits_this_turn=soul_edits_this_turn,
                    on_commit=_soul_edit_on_commit,
                    ui_confirm_fn=_ui_confirm,
                    notify=notify,
                    turn_id=request_id,
                )
                model_content = soul_msg
                rpc_error = not ok
                tool_handled_as_gate_response = True

            elif tu.name == "soul.edit" and soul_manager is None:
                # soul_manager not initialized: reject.
                model_content = (
                    "soul.edit is not available in this version "
                    "(soul.md not loaded)."
                )
                rpc_error = True
                tool_handled_as_gate_response = True

            elif tu.name == "ui.show_artifact":
                # ui.show_artifact is intercepted Python-side. The brain validates
                # params, generates a UUIDv4 artifact_id, emits a stream.artifact
                # notification, and returns {ok: true, artifact_id: <uuid>} to the
                # model. This call never reaches Swift over RPC; Swift only receives
                # the downstream stream.artifact notification.
                from echo_brain.rpc.schema import (  # noqa: PLC0415
                    StreamArtifactParams,
                    UIShowArtifactParams,
                )
                from pydantic import ValidationError as _ValidationError  # noqa: PLC0415

                try:
                    _artifact_params = UIShowArtifactParams.model_validate(tu.input)
                except _ValidationError as _val_exc:
                    model_content = (
                        f"ui.show_artifact: invalid params ({_val_exc}). "
                        "Fix the params and try again."
                    )
                    rpc_error = True
                    tool_handled_as_gate_response = True
                else:
                    artifact_id = str(uuid.uuid4())
                    try:
                        _notif_payload = StreamArtifactParams(
                            request_id=request_id,
                            artifact_id=artifact_id,
                            schema_version=1,
                            mime="text/html",
                            title=_artifact_params.title,
                            icon=_artifact_params.icon,
                            html=_artifact_params.html,
                        ).model_dump()
                        await notify("stream.artifact", _notif_payload)
                        model_content = json.dumps(
                            {"ok": True, "artifact_id": artifact_id},
                            ensure_ascii=False,
                        )
                        rpc_result = {"ok": True, "artifact_id": artifact_id}
                        logger.info(
                            "agent.audit tool=ui.show_artifact turn=%s "
                            "artifact_id=%s html_bytes=%d outcome=success",
                            request_id,
                            artifact_id,
                            len(_artifact_params.html.encode("utf-8")),
                        )
                    except Exception as _emit_exc:
                        model_content = (
                            f"ui.show_artifact: failed to emit artifact "
                            f"({type(_emit_exc).__name__}: {_emit_exc})"
                        )
                        rpc_error = True
                    tool_handled_as_gate_response = True

            elif tu.name == "ui.ask_user":
                # ui.ask_user is a fully-idle blocking RPC. The budget clock is
                # paused for the duration (call_ui_ask_user wraps it).
                # Heartbeat ticks must never reach this branch; they don't include
                # ui.ask_user in their tool catalog.
                assert tu.name != "heartbeat", (
                    "ui.ask_user must never be called from a heartbeat tick"
                )

                # Validate params before calling Swift: malformed input should
                # be fed back to the model as an error, not sent over the wire.
                from echo_brain.rpc.schema import UIAskUserParams  # noqa: PLC0415
                try:
                    UIAskUserParams(**tu.input)
                except Exception as _validation_exc:
                    model_content = (
                        f"ui.ask_user: invalid params ({_validation_exc}). "
                        "Fix the params and try again."
                    )
                    rpc_error = True
                    tool_handled_as_gate_response = True
                else:
                    # Params are valid; dispatch with budget-clock pause.
                    try:
                        ask_result = await call_ui_ask_user(
                            rpc_client=rpc_client,
                            params=tu.input,
                            budget_clock=budget_clock,
                            request_id=request_id,
                        )
                        # The interrupt flag may have been set while waiting for
                        # the user. We do not bail here; we feed the user's answer
                        # back to the model first, then the standard interrupt
                        # check below will exit the loop.
                        model_content = (
                            f"User answered: {ask_result.get('value', '')}"
                        )
                        rpc_result = ask_result
                    except Exception as _ask_exc:
                        # Brain-side transport error (Swift crash, etc.).
                        model_content = (
                            "ui.ask_user: the user interaction was interrupted "
                            f"({type(_ask_exc).__name__}). Please try again."
                        )
                        rpc_error = True
                    tool_handled_as_gate_response = True

            if not tool_handled_as_gate_response:
                try:
                    if rpc_client is not None:
                        raw = await asyncio.wait_for(
                            rpc_client.call(tu.name, tu.input),
                            timeout=_TOOL_RPC_TIMEOUT_S,
                        )
                        rpc_result = raw if isinstance(raw, dict) else {}  # type: ignore[assignment]
                    else:
                        # Test/stub mode: no real Swift call
                        rpc_result = {"_stub": True}

                except asyncio.TimeoutError:
                    timeout_ms = int(_TOOL_RPC_TIMEOUT_S * 1000)
                    logger.warning(
                        "Turn %r: tool %r RPC timed out after %ss",
                        request_id,
                        tu.name,
                        _TOOL_RPC_TIMEOUT_S,
                    )
                    model_content = (
                        f"Tool timed out after {timeout_ms}ms. "
                        "Try again or simplify the request."
                    )
                    rpc_error = True
                    tool_handled_as_gate_response = True

                except RPCCallError as rpc_exc:
                    # Action Gate response handling.
                    tool_handled_as_gate_response = True
                    rpc_error = True
                    model_content = _handle_rpc_error(
                        rpc_exc=rpc_exc,
                        tool_name=tu.name,
                    )
                    # Record denial for repeated-denial backstop if blocked or cancelled
                    if rpc_exc.code in (_CODE_BLOCKED, _CODE_CANCELLED):
                        denial_log.record_denial(tu.name, tu.input)
                        denial_reason: str = rpc_exc.data.get("reason", "")
                        logger.warning(
                            "agent.audit tool=%s turn=%s outcome=%s reason=%r (denial recorded)",
                            tu.name,
                            request_id,
                            "blocked" if rpc_exc.code == _CODE_BLOCKED else "cancelled",
                            denial_reason,
                        )
                        if rpc_exc.code == _CODE_BLOCKED:
                            # Prefer the structured reason from rpc_exc.data,
                            # but fall back to rpc_exc.message. Swift tools
                            # like ScreenshotTool put the full instruction
                            # (e.g. "Screen Recording permission is required...")
                            # in the error message rather than in data.reason,
                            # and that text is what the user needs to see.
                            reason: str = (
                                rpc_exc.data.get("reason")
                                or rpc_exc.message
                                or "permission denied"
                            )
                            # Heuristic: TCC-style messages mention permission,
                            # privacy, accessibility, or screen recording.
                            tcc_keywords = (
                                "permission", "privacy", "screen recording",
                                "accessibility", "system settings",
                            )
                            looks_like_tcc = any(
                                kw.lower() in reason.lower() for kw in tcc_keywords
                            )
                            if looks_like_tcc:
                                ui_text = (
                                    f"{tu.name} could not run: {reason}"
                                )
                            else:
                                ui_text = (
                                    f"Echo refused or blocked the {tu.name} "
                                    f"tool call. Reason: {reason}"
                                )
                            await notify(
                                "ui.show_in_chat",
                                {
                                    "role": "system",
                                    "content": ui_text,
                                    "metadata": {"kind": "tool_blocked", "reason": reason},
                                },
                            )
                        elif rpc_exc.code == _CODE_CANCELLED:
                            await notify(
                                "ui.show_in_chat",
                                {
                                    "role": "system",
                                    "content": f"User cancelled the {tu.name} action.",
                                    "metadata": {"kind": "tool_cancelled"},
                                },
                            )

                except Exception as exc:  # unexpected RPC errors: feed isError back to model
                    logger.warning(
                        "Turn %r: tool %r RPC error: %s: %s",
                        request_id,
                        tu.name,
                        type(exc).__name__,
                        exc,
                    )
                    rpc_result = {"error": str(exc)}
                    rpc_error = True

            # Build model content from RPC result (if not already set above).
            if not tool_handled_as_gate_response:
                result_bytes = len(json.dumps(rpc_result).encode())
                logger.info(
                    "agent.audit tool=%s result_bytes=%d outcome=%s turn=%s",
                    tu.name,
                    result_bytes,
                    "error" if rpc_error else "success",
                    request_id,
                )

                truncated = truncate_for_model(tu.name, rpc_result)
                model_content = truncated.get("text", "")
                if rpc_error and not model_content:
                    model_content = "error: tool call failed"

            # UI-facing summary (512-char cap).
            ui_summary = truncate_for_ui(tu.name, rpc_result)

            # Emit stream.tool_result. The auto-block path hits `continue` above
            # and never reaches this point, so there is no double-emission risk.
            await notify(
                "stream.tool_result",
                {
                    "request_id": request_id,
                    "tool": tu.name,
                    "result_summary": ui_summary,
                },
            )

            # Persist tool turn to episodic
            await _safe_append(
                episodic,
                "tool",
                model_content,
                {
                    "tool_use_id": tu.tool_use_id,
                    "tool_name": tu.name,
                    "is_error": rpc_error or bool(validation_error),
                    "request_id": request_id,
                },
            )

            tool_results_content.append(
                make_tool_result_block(
                    tu.tool_use_id,
                    model_content,
                    is_error=rpc_error,
                )
            )

            # Check interrupt after each tool call completes
            if interrupt_event.is_set():
                interrupted = True
                break

        if interrupted:
            # An intermediate assistant turn (with tool_uses) was already persisted
            # above. We must persist cancelled toolResult turns for any tool_uses
            # in this iteration that did NOT yet get a tool turn persisted - otherwise
            # the next message reload will see dangling toolUse blocks in episodic
            # (the sanitizer will add placeholders, but it's cleaner to persist
            # canonical cancelled results here).
            _processed_tool_ids: set[str] = {
                block["toolResult"]["toolUseId"]
                for block in tool_results_content
                if isinstance(block, dict) and "toolResult" in block
            }
            for _pending_tu in tool_uses_this_iteration:
                if _pending_tu.tool_use_id not in _processed_tool_ids:
                    await _safe_append(
                        episodic,
                        "tool",
                        "Cancelled by user.",
                        {
                            "tool_use_id": _pending_tu.tool_use_id,
                            "tool_name": _pending_tu.name,
                            "is_error": True,
                            "request_id": request_id,
                            "cancelled": True,
                        },
                    )
            break

        # Feed tool results back for next Converse iteration
        messages.append({"role": "user", "content": tool_results_content})

    # --- Persist final assistant turn ---
    # Text produced in the last (tool-free) iteration. If the turn never had
    # any tool cycles, _iteration_text_offset is 0 and this captures all text.
    # If the turn had tool cycles, intermediate assistant turns were already
    # persisted above; the final assistant turn contains only the text produced
    # after all tools completed.
    _final_text = assistant_text[_iteration_text_offset:]
    _assistant_turn_id = await _safe_append(
        episodic,
        "assistant",
        _final_text,
        {
            "request_id": request_id,
            "tool_calls": tool_call_count,
            "interrupted": interrupted,
            "input_tokens": total_input_tokens,
        },
        token_count=total_input_tokens if total_input_tokens > 0 else None,
    )

    # Update the token correction factor from the reported usage.
    if phase >= 3 and context_engine is not None and total_input_tokens > 0:
        context_engine.update_correction_factor(
            reported_input_tokens=total_input_tokens,
            estimated_input_tokens=bedrock.count_tokens(messages),
        )

    # Spawn a background reflection task (fire-and-forget).
    # Spawned AFTER the assistant turn is persisted so the reflector sees it.
    # Non-blocking: the next user message can begin immediately.
    if phase >= 3 and context_engine is not None and not interrupted:
        conv_id_for_reflect = await episodic.ensure_open_conversation()
        _spawn_reflection(
            text=text,
            assistant_text=assistant_text,
            turn_id=turn_id,
            conversation_id=conv_id_for_reflect,
            interrupt_event=interrupt_event,
            context_engine=context_engine,
            episodic=episodic,
            bedrock=bedrock,
            soul_manager=soul_manager,
            soul_edits_this_turn=soul_edits_this_turn,
            notify=notify,
            spend_tracker=spend_tracker,
        )

    # Check the assistant response for a model-emitted propose_save_skill tag
    # and offer to save it as a reusable skill.
    if phase >= 3 and rpc_client is not None and assistant_text:
        await _maybe_offer_skill_save(
            assistant_text=assistant_text,
            notify=notify,
            rpc_client=rpc_client,
            request_id=request_id,
            context_engine=context_engine,
        )

    if interrupted:
        await notify(
            "ui.show_in_chat",
            {
                "role": "system",
                "content": "Interrupted by user.",
                "metadata": {"kind": "interrupted"},
            },
        )

    return assistant_text


# ---------------------------------------------------------------------------
# Reflection spawn helper
# ---------------------------------------------------------------------------


def _spawn_reflection(
    text: str,
    assistant_text: str,
    turn_id: str,
    conversation_id: str,
    interrupt_event: asyncio.Event,
    context_engine: "ContextEngine",
    episodic: "EpisodicStore",
    bedrock: "BedrockClient",
    soul_manager: Any | None = None,
    soul_edits_this_turn: int = 0,
    notify: "NotifyFn | None" = None,
    spend_tracker: Any | None = None,
) -> None:
    """Create a background reflection task (fire-and-forget).

    The task is not awaited; the caller returns immediately.
    On asyncio shutdown, pending tasks are cancelled automatically.

    soul_manager, soul_edits_this_turn, and notify are forwarded to
    ReflectionContext so reflection-path soul edits reach the real notify sink
    (events.db row + UI refresh).
    """
    from echo_brain.agent.reflector import ReflectionContext, reflect  # noqa: PLC0415

    # Build a commit callback that increments the shared per-turn counter.
    # The counter lives in _run_turn_inner's local scope; we capture it via
    # the mutable-list trick (int is immutable in Python).
    # By the time reflection runs the foreground turn has already returned, so
    # soul_edits_this_turn is effectively read-only for budget purposes inside
    # the reflection task. The callback is a best-effort guard.
    edits_counter: list[int] = [soul_edits_this_turn]

    def _on_commit() -> None:
        edits_counter[0] += 1

    # Use a no-op notify if the caller did not wire the real one (e.g. tests
    # that only exercise the reflection sub-pipeline directly).
    async def _noop_notify(method: str, params: dict[str, Any]) -> None:
        pass

    real_notify: NotifyFn = notify if notify is not None else _noop_notify

    ctx = ReflectionContext(
        turn_id=turn_id,
        conversation_id=conversation_id,
        user_message=text,
        assistant_message=assistant_text,
        episodic=episodic,
        semantic=context_engine._semantic,  # type: ignore[attr-defined]
        summarizer=context_engine._summarizer,  # type: ignore[attr-defined]
        embedder=context_engine._embedder,  # type: ignore[attr-defined]
        bedrock=bedrock,
        interrupt_event=interrupt_event,
        soul_manager=soul_manager,
        soul_edits_this_turn=edits_counter[0],
        soul_edit_commit_cb=_on_commit,
        notify=real_notify,
        spend_tracker=spend_tracker,
    )
    task = asyncio.create_task(reflect(ctx), name=f"reflect-{turn_id[:8]}")
    # Attach a callback to log unexpected errors (task is fire-and-forget so
    # exceptions are otherwise silently swallowed by the event loop).
    task.add_done_callback(_reflection_done_callback)


def _reflection_done_callback(task: "asyncio.Task[None]") -> None:
    """Log if the reflection task raised unexpectedly (ignores CancelledError)."""
    exc = task.exception() if not task.cancelled() else None
    if exc is not None:
        logger.error(
            "reflector.task_unexpected_error: %s: %s",
            type(exc).__name__, exc,
        )


# ---------------------------------------------------------------------------
# Skill-save heuristic and model-tag parser
# ---------------------------------------------------------------------------

# Parse model-emitted propose_save_skill tag
_PROPOSE_SKILL_RE = re.compile(
    r'<propose_save_skill\s+name="([^"]+)"\s+description="([^"]+)"',
    re.DOTALL,
)


async def _maybe_offer_skill_save(
    assistant_text: str,
    notify: NotifyFn,
    rpc_client: Any,
    request_id: str,
    context_engine: "ContextEngine | None",
) -> None:
    """Check for skill-save triggers and offer to save as a reusable skill.

    Two paths:
    1. Model-emitted ``<propose_save_skill name="..." description="...">``.
    2. Heuristic: response > 200 chars (suggests non-trivial content).
       The full heuristic (script length + no error + duration > 1s) requires
       tool result metadata not yet wired; this is the simplified version.
    """
    # Path 1: model-emitted tag
    match = _PROPOSE_SKILL_RE.search(assistant_text)
    if match:
        proposed_name = match.group(1).strip()
        proposed_desc = match.group(2).strip()
        logger.info(
            "loop.propose_skill model_tag name=%r desc=%r",
            proposed_name, proposed_desc,
        )
        # Surface to user via ui.confirm (best-effort; non-blocking for next turn)
        try:
            result = await asyncio.wait_for(
                rpc_client.call(
                    "ui.confirm",
                    {
                        "title": "Save as reusable skill?",
                        "body": (
                            f"Echo can recall and reuse this approach.\n"
                            f"Proposed name: {proposed_name}\n"
                            f"Description: {proposed_desc}"
                        ),
                        "danger": False,
                    },
                ),
                timeout=30.0,
            )
            result_dict = result if isinstance(result, dict) else {}
            choice: str = str(cast(dict[str, Any], result_dict).get("choice", "cancel"))
            if choice not in ("cancel", "no") and context_engine is not None:
                logger.info(
                    "loop.skill_save_allowed name=%r", proposed_name
                )
                # Actual create_skill requires artifact + embedding.
                # Full skill creation UI is not yet wired; log intent only.
                logger.info(
                    "loop.skill_save_intent name=%r (create_skill not yet implemented)",
                    proposed_name,
                )
        except Exception as exc:  # non-fatal
            logger.debug("loop.skill_save_confirm_failed: %s", exc)


# ---------------------------------------------------------------------------
# Action Gate error handling
# ---------------------------------------------------------------------------


def _handle_rpc_error(rpc_exc: RPCCallError, tool_name: str) -> str:
    """Convert an RPC error into a system-role model message.

    Returns the string to feed back to the model as an isError tool result.
    """
    code = rpc_exc.code
    reason: str = rpc_exc.data.get("reason", rpc_exc.message)

    if code == _CODE_BLOCKED:
        return (
            f"Tool '{tool_name}' was blocked: {reason}. "
            "Suggest an alternative or ask the user for guidance."
        )
    elif code == _CODE_CANCELLED:
        return (
            f"User cancelled the '{tool_name}' action. "
            "Acknowledge briefly and ask what they'd prefer."
        )
    elif code == _CODE_TIMEOUT:
        return f"Tool '{tool_name}' timed out. Try again or simplify the request."
    elif code == _CODE_INVALID_PARAMS:
        return (
            f"Invalid request: {reason}. Try a different approach."
        )
    else:
        return f"Tool error: {rpc_exc.message}"


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _validate_tool_input(tu: ToolUse) -> str | None:
    """Validate tool input against known tool schemas.

    Returns an error message string if invalid, None if valid.
    Known tools are validated; unknown tools pass through to Swift-side validation.
    """
    # Required fields per tool
    required_fields: dict[str, list[str]] = {
        "screen.capture": [],
        "files.read": ["path"],
        "files.list": ["path"],
        "screen.get_ax_tree": [],
        "screen.analyze": ["include_ax_tree"],
        "input.execute_macro": ["steps"],
        "exec.terminal": ["command"],
        "exec.js": ["code"],
        "files.edit": ["path", "edits"],
        "files.write": ["path", "content", "mode"],
    }

    if tu.name not in required_fields:
        # Unknown tool: let Swift validate
        return None

    for field in required_fields[tu.name]:
        if field not in tu.input:
            return f"Missing required field: {field!r}"

    # String path fields must be non-empty strings
    if tu.name in ("files.read", "files.list", "files.edit", "files.write"):
        path = tu.input.get("path")
        if not isinstance(path, str) or not path:
            return "Field 'path' must be a non-empty string"

    # exec.terminal: command must be non-empty string
    if tu.name == "exec.terminal":
        cmd = tu.input.get("command")
        if not isinstance(cmd, str) or not cmd:
            return "Field 'command' must be a non-empty string"

    # exec.js: code must be non-empty string
    if tu.name == "exec.js":
        code = tu.input.get("code")
        if not isinstance(code, str) or not code:
            return "Field 'code' must be a non-empty string"

    # input.execute_macro: steps must be a list
    if tu.name == "input.execute_macro":
        steps = tu.input.get("steps")
        if not isinstance(steps, list):
            return "Field 'steps' must be a list"

    return None


def _redact_args_summary(tool_name: str, args: dict[str, Any]) -> dict[str, Any]:
    """Return a safe args summary for stream.tool_call notification.

    Omits potentially sensitive values; keeps structure for UI display.
    """
    if tool_name == "screen.capture":
        safe: dict[str, Any] = {}
        if "display_id" in args:
            safe["display_id"] = args["display_id"]
        if "format" in args:
            safe["format"] = args["format"]
        return safe
    elif tool_name in ("files.read", "files.list", "files.edit", "files.write"):
        safe = {"path": args.get("path", "")}
        if "recursive" in args:
            safe["recursive"] = args["recursive"]
        if "pattern" in args:
            safe["pattern"] = args["pattern"]
        if "mode" in args:
            safe["mode"] = args["mode"]
        return safe
    elif tool_name in ("exec.terminal", "exec.js"):
        # Don't expose raw command/code in the notification.
        safe = {}
        if "cwd" in args:
            safe["cwd"] = args["cwd"]
        if "timeout_ms" in args:
            safe["timeout_ms"] = args["timeout_ms"]
        # Emit length only, not the raw command/code.
        primary_key = "command" if tool_name == "exec.terminal" else "code"
        primary = args.get(primary_key, "")
        safe[f"{primary_key}_length"] = len(str(primary))
        return safe
    elif tool_name == "screen.get_ax_tree":
        safe = {}
        if "bundle_id" in args:
            safe["bundle_id"] = args["bundle_id"]
        if "pid" in args:
            safe["pid"] = args["pid"]
        return safe
    elif tool_name == "screen.analyze":
        return {"include_ax_tree": args.get("include_ax_tree", False)}
    elif tool_name == "input.execute_macro":
        steps_raw = args.get("steps")
        steps_list = cast(list[Any], steps_raw) if isinstance(steps_raw, list) else []
        return {"step_count": len(steps_list)}
    else:
        return {k: "..." for k in args}


async def _safe_append(
    episodic: EpisodicStore,
    role: str,
    content: str,
    metadata: dict[str, Any],
    token_count: int | None = None,
) -> str:
    """Append a turn to episodic memory, swallowing errors to protect stream.done emission.

    Returns the turn_id on success, or an empty string on failure.
    """
    try:
        return await episodic.append_turn(
            role=role,  # type: ignore[arg-type]
            content=content,
            metadata=metadata,
            token_count=token_count,
        )
    except Exception as exc:  # episodic write failures must not kill the turn
        logger.error(
            "Failed to persist %r turn to episodic memory: %s: %s",
            role,
            type(exc).__name__,
            exc,
        )
        return ""
