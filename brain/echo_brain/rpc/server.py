"""JSON-RPC 2.0 server over stdio.

Architecture:
- One reader task: reads Content-Length frames, demultiplexes by message type.
  - Responses: resolve a pending Future in _pending_responses.
  - Requests: asyncio.create_task(dispatch_request(...)).
  - Notifications: asyncio.create_task(dispatch_notification(...)).
- One writer: all outgoing frames are serialised through _write_lock to
  prevent interleaving.

Back-pressure (stream.token coalescing):
  stream.token notifications are bounded by NOTIFICATION_QUEUE_SIZE.
  When the queue is full, intermediate stream.token frames are dropped
  (oldest kept, newest added, middle coalesced). stream.done is never
  dropped; it is sent directly outside the queue.
  All other notifications are sent directly (no queue, no drop).

Thread safety: all state is accessed from the asyncio event loop only.

RPC trace redaction:
  set_credentials is excluded from full RPC tracing. If RPC_TRACE logging is
  enabled, its params are logged as "<REDACTED>" rather than the JSON.
  Use _should_trace(method) to check before any trace point.
  Use _trace_rpc(direction, method, params) to emit a trace record safely.
"""
from __future__ import annotations

import asyncio
import logging
import uuid
from typing import Any, Callable, Coroutine, cast

from echo_brain.rpc.framing import FramingError, encode_message, read_message
from echo_brain.rpc.schema import (
    BRAIN_UNHEALTHY,
    INTERNAL_ERROR,
    INVALID_PARAMS,
    INVALID_REQUEST,
    METHOD_NOT_FOUND,
    PARSE_ERROR,
    WORKDIR_OUT_OF_SCOPE,
    WORKDIR_OVER_CAP,
    ConversationSummary,
    CreateDefaultEchoignoreParams,
    CreateDefaultEchoignoreResult,
    DismissWorkdirBatchParams,
    GetSoulVersionParams,
    GetSpendStatusResult,
    GetStatusResult,
    GetWorkdirStatusResult,
    HandleUserMessageParams,
    HandleUserMessageResult,
    InterruptParams,
    InterruptResult,
    ListConversationsParams,
    ListConversationsResult,
    LoadConversationParams,
    LoadConversationResult,
    NewConversationParams,
    NewConversationResult,
    RPCCallError,
    ReloadWorkdirIgnoreParams,
    ReloadWorkdirIgnoreResult,
    ResetSpendCounterResult,
    SetCredentialsParams,
    SetCredentialsResult,
    SetCrashReportingConsentResult,
    SetLogLevelParams,
    SetLogLevelResult,
    SetModelConfigParams,
    SetModelConfigResult,
    SetSpendCapParams,
    SetSpendCapResult,
    SetWorkdirSyncPolicyParams,
    SetWorkdirSyncPolicyResult,
    SyncWorkdirBatchParams,
    SyncWorkdirBatchResult,
    TurnSummary,
    VerifyModelAvailabilityParams,
    VerifyModelAvailabilityResult,
)

logger = logging.getLogger(__name__)

# Type alias for a handler coroutine
Handler = Callable[[Any], Coroutine[Any, Any, Any]]

# Back-pressure: max queued stream.token notifications before dropping.
NOTIFICATION_QUEUE_SIZE = 256

# Methods excluded from full RPC trace.
# set_credentials MUST remain in this set forever: its params carry raw AWS
# credentials. Any future rpc.log opt-in must call _should_trace() before
# emitting any trace record.
_NO_TRACE_METHODS: frozenset[str] = frozenset({"set_credentials"})


def _should_trace(method: str) -> bool:
    """Return True iff *method* is safe to include in RPC trace output.

    Methods in ``_NO_TRACE_METHODS`` carry credential values and must never
    appear in trace records. All other methods are traceable.
    """
    return method not in _NO_TRACE_METHODS


def _trace_rpc(  # pyright: ignore[reportUnusedFunction]
    direction: str,
    method: str,
    params: Any,
) -> None:
    """Emit a DEBUG trace record for an RPC message, respecting the allowlist.

    Args:
        direction: ``"recv"`` or ``"send"``.
        method:    The JSON-RPC method name.
        params:    The params value; replaced with ``"<REDACTED>"`` for
                   methods in ``_NO_TRACE_METHODS``.

    No-op at INFO level (the production default); trace output is emitted only
    when the logger is at DEBUG.
    """
    if not logger.isEnabledFor(logging.DEBUG):
        return
    safe_params = params if _should_trace(method) else "<REDACTED>"
    logger.debug("rpc.trace direction=%s method=%s params=%r", direction, method, safe_params)


# ---------------------------------------------------------------------------
# Typed RPC exceptions
# ---------------------------------------------------------------------------


class BrainUnhealthyError(Exception):
    """Raised by handlers when the brain cannot service a request.

    The dispatcher in ``_handle_request`` maps this to a JSON-RPC error
    response with ``code: BRAIN_UNHEALTHY`` (-32003), allowing the Swift
    chat banner UX to branch on the typed error code.

    Usage::

        raise BrainUnhealthyError("Bedrock credentials not configured. Call set_credentials first.")
    """


class RPCServer:
    """Bidirectional JSON-RPC 2.0 server.

    Usage::

        server = RPCServer()
        server.register("ping", handle_ping)
        await server.serve(reader, writer)

    The *serve* coroutine runs until the stream closes or is cancelled.
    """

    def __init__(self) -> None:
        self._handlers: dict[str, Handler] = {}
        self._notification_handlers: dict[str, Handler] = {}

        # Pending outgoing requests: id -> Future[result]
        self._pending: dict[int | str, asyncio.Future[Any]] = {}
        self._next_id: int = 1

        # Writer state - set by serve()
        self._writer: asyncio.StreamWriter | None = None
        self._write_lock: asyncio.Lock = asyncio.Lock()

        # Back-pressure queue for stream.token
        self._token_queue: asyncio.Queue[dict[str, Any]] = asyncio.Queue(
            maxsize=NOTIFICATION_QUEUE_SIZE
        )
        self._token_flush_task: asyncio.Task[None] | None = None

        # Active turn tasks: request_id -> Task.
        # Named without a leading underscore so nested handler closures can
        # access them without pyright reportPrivateUsage warnings.
        self.active_turns: dict[str, asyncio.Task[None]] = {}
        self.active_turns_lock: asyncio.Lock = asyncio.Lock()

        # Last error exposed by get_status.
        self.last_error: str | None = None

    # ------------------------------------------------------------------
    # Registration
    # ------------------------------------------------------------------

    def register(self, method: str, handler: Handler) -> None:
        """Register an async handler for an incoming RPC *method* (request)."""
        self._handlers[method] = handler

    def register_notification(self, method: str, handler: Handler) -> None:
        """Register an async handler for an incoming notification *method*."""
        self._notification_handlers[method] = handler

    # ------------------------------------------------------------------
    # Outgoing: send a request and await the response
    # ------------------------------------------------------------------

    async def call(self, method: str, params: Any = None) -> Any:
        """Send a JSON-RPC request to the remote side and await its response.

        Fully reentrant: multiple concurrent calls are safe.

        Returns:
            The ``result`` field of the response.

        Raises:
            RuntimeError: if called before serve() is running.
            Exception: with the error message if the remote returns an error.
        """
        if self._writer is None:
            raise RuntimeError("RPCServer.call() before serve() is running")

        req_id = self._next_id
        self._next_id += 1

        loop = asyncio.get_running_loop()
        future: asyncio.Future[Any] = loop.create_future()
        self._pending[req_id] = future

        msg = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            msg["params"] = params

        await self._write_frame(msg)
        try:
            return await future
        finally:
            self._pending.pop(req_id, None)

    # ------------------------------------------------------------------
    # Outgoing: send a notification (fire-and-forget)
    # ------------------------------------------------------------------

    async def notify(self, method: str, params: Any = None) -> None:
        """Send a JSON-RPC notification (no response expected).

        For ``stream.token`` notifications, applies back-pressure coalescing:
        if the internal queue is full the oldest queued token is dropped and
        the new one is enqueued. ``stream.done`` bypasses the queue entirely
        and is always delivered.
        """
        msg: dict[str, Any] = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            msg["params"] = params

        if method == "stream.token":
            # Back-pressure: coalesce overflow - drop oldest, keep newest
            if self._token_queue.full():
                try:
                    self._token_queue.get_nowait()  # discard oldest
                except asyncio.QueueEmpty:
                    pass
                logger.debug("stream.token coalesced (queue full)")
            await self._token_queue.put(msg)
        else:
            # stream.done and all other notifications bypass the queue
            await self._write_frame(msg)

    # ------------------------------------------------------------------
    # Main serve loop
    # ------------------------------------------------------------------

    async def serve(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
    ) -> None:
        """Run the JSON-RPC server until the stream closes or is cancelled."""
        self._writer = writer

        # Start the token-flush background task.
        self._token_flush_task = asyncio.create_task(
            self._flush_token_queue(), name="rpc-token-flush"
        )

        logger.info("RPCServer.serve() started")
        try:
            await self._reader_loop(reader)
        except asyncio.CancelledError:
            logger.info("RPCServer reader loop cancelled")
            raise
        finally:
            if self._token_flush_task:
                self._token_flush_task.cancel()
                try:
                    await self._token_flush_task
                except asyncio.CancelledError:
                    pass
            # Reject any pending outgoing requests.
            for fut in self._pending.values():
                if not fut.done():
                    fut.set_exception(ConnectionError("RPC server shutting down"))
            self._pending.clear()
            self._writer = None
            logger.info("RPCServer.serve() exiting")

    # ------------------------------------------------------------------
    # Internal: reader loop
    # ------------------------------------------------------------------

    async def _reader_loop(self, reader: asyncio.StreamReader) -> None:
        while True:
            try:
                msg = await read_message(reader)
            except FramingError as exc:
                logger.warning("Framing error: %s", exc)
                # Can't correlate to an id; send parse-error with id=null
                await self._write_frame(
                    _error_response(None, PARSE_ERROR, str(exc))
                )
                continue
            except asyncio.IncompleteReadError:
                logger.info("Stream closed (IncompleteReadError); exiting reader loop")
                break
            except Exception as exc:
                logger.error("Unexpected reader error: %s", exc, exc_info=True)
                break

            asyncio.create_task(self._dispatch(msg), name="rpc-dispatch")

    async def _dispatch(self, msg: dict[str, Any]) -> None:
        """Classify and route one message.

        The isinstance guard below is a belt-and-suspenders check.
        read_message() always returns dict[str, Any] but malformed JSON could
        theoretically yield a non-dict at the json.loads level.
        """
        if not isinstance(msg, dict):  # pyright: ignore[reportUnnecessaryIsInstance]
            await self._write_frame(
                _error_response(None, INVALID_REQUEST, "Message must be a JSON object")
            )
            return

        if msg.get("jsonrpc") != "2.0":
            req_id = msg.get("id")
            await self._write_frame(
                _error_response(req_id, INVALID_REQUEST, "jsonrpc must be '2.0'")
            )
            return

        has_id = "id" in msg
        has_result = "result" in msg
        has_error = "error" in msg
        has_method = "method" in msg

        # Response to one of our outgoing requests
        if not has_method and has_id and (has_result or has_error):
            await self._handle_response(msg)
            return

        # Incoming request (has id + method)
        if has_method and has_id:
            await self._handle_request(msg)
            return

        # Notification (has method, no id)
        if has_method and not has_id:
            await self._handle_notification(msg)
            return

        # Unrecognised shape
        req_id = msg.get("id")
        await self._write_frame(
            _error_response(req_id, INVALID_REQUEST, "Unrecognised message shape")
        )

    async def _handle_response(self, msg: dict[str, Any]) -> None:
        req_id = msg["id"]
        future = self._pending.get(req_id)
        if future is None:
            logger.warning("Received response for unknown id %r", req_id)
            return
        if "error" in msg:
            err = msg["error"]
            code = int(err.get("code", 0))
            message = str(err.get("message", "unknown error"))
            data = err.get("data")
            future.set_exception(RPCCallError(code=code, message=message, data=data))
        else:
            if not future.done():
                future.set_result(msg.get("result"))

    async def _handle_request(self, msg: dict[str, Any]) -> None:
        req_id = msg["id"]
        method = msg.get("method", "")
        params = msg.get("params")

        handler = self._handlers.get(method)
        if handler is None:
            await self._write_frame(
                _error_response(req_id, METHOD_NOT_FOUND, f"Method not found: {method}")
            )
            return

        try:
            result = await handler(params)
            await self._write_frame(
                {"jsonrpc": "2.0", "id": req_id, "result": result}
            )
        except BrainUnhealthyError as exc:
            # Typed -32003: Swift chat banner branches on this.
            await self._write_frame(
                _error_response(req_id, BRAIN_UNHEALTHY, str(exc))
            )
        except RPCCallError as exc:
            # Typed RPC errors raised by handlers.
            await self._write_frame(
                _error_response(req_id, exc.code, exc.message, exc.data or None)
            )
        except ValueError as exc:
            await self._write_frame(
                _error_response(req_id, INVALID_PARAMS, str(exc))
            )
        except Exception as exc:
            logger.error("Handler %r raised: %s", method, exc, exc_info=True)
            await self._write_frame(
                _error_response(req_id, INTERNAL_ERROR, str(exc))
            )

    async def _handle_notification(self, msg: dict[str, Any]) -> None:
        method = msg.get("method", "")
        params = msg.get("params")
        handler = self._notification_handlers.get(method)
        if handler is None:
            logger.debug("No notification handler for %r", method)
            return
        try:
            await handler(params)
        except Exception as exc:
            logger.error(
                "Notification handler %r raised: %s", method, exc, exc_info=True
            )

    # ------------------------------------------------------------------
    # Internal: writer helpers
    # ------------------------------------------------------------------

    async def _write_frame(self, obj: dict[str, Any]) -> None:
        if self._writer is None:
            return
        try:
            data = encode_message(obj)
        except Exception as exc:
            logger.error("Failed to encode frame: %s", exc, exc_info=True)
            return
        async with self._write_lock:
            try:
                self._writer.write(data)
                await self._writer.drain()
            except Exception as exc:
                logger.error("Write error: %s", exc, exc_info=True)

    async def _flush_token_queue(self) -> None:
        """Background task: drain the stream.token queue."""
        while True:
            msg = await self._token_queue.get()
            await self._write_frame(msg)


# ---------------------------------------------------------------------------
# Module-level singleton (used by __main__ and legacy serve() entry point)
# ---------------------------------------------------------------------------

_server: RPCServer | None = None

# Shared state for the real handlers, set up in get_server().
_bedrock_client: Any | None = None       # BedrockClient instance
_episodic_store: Any | None = None       # EpisodicStore instance
_soul_manager: Any | None = None         # SoulManager instance (set after initialize)
_context_engine: Any | None = None       # ContextEngine instance (set after initialize)
_heartbeat_manager: Any | None = None    # HeartbeatManager instance (set after initialize)
_spend_tracker: Any | None = None        # SpendTracker singleton (set after initialize)
_workdir_indexer: Any | None = None      # WorkdirIndexer singleton (set after initialize)
_crash_reporting_python_consent: bool = False  # Python-side Sentry consent flag


def get_server() -> RPCServer:
    """Return the module-level RPCServer singleton, creating it if needed."""
    global _server
    if _server is None:
        _server = RPCServer()
        _register_default_handlers(_server)
    return _server


def _register_default_handlers(server: RPCServer) -> None:
    """Wire the built-in handlers."""
    global _heartbeat_manager, _spend_tracker, _crash_reporting_python_consent, _workdir_indexer
    from echo_brain.llm.bedrock import BedrockClient, is_configured, set_credentials
    from echo_brain.context.episodic import EpisodicStore
    from echo_brain.agent.interrupt import set_interrupt
    from echo_brain.agent.loop import run_turn

    # Lazy-created shared instances
    _bc = BedrockClient()
    _es = EpisodicStore()

    # ------------------------------------------------------------------
    # NotifyFn: closure that calls server.notify()
    # ------------------------------------------------------------------

    async def _notify(method: str, params: dict[str, Any]) -> None:
        await server.notify(method, params)

    # ------------------------------------------------------------------
    # Ping
    # ------------------------------------------------------------------

    async def handle_ping(params: Any) -> dict[str, bool]:
        return {"pong": True}

    server.register("ping", handle_ping)

    # ------------------------------------------------------------------
    # set_credentials
    # Never trace params for this method: they carry raw AWS credentials.
    # ------------------------------------------------------------------

    async def handle_set_credentials(params: Any) -> dict[str, Any]:
        # Log method name only, never params (they carry raw credentials).
        logger.info("set_credentials called")
        try:
            validated = SetCredentialsParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid set_credentials params: {exc}") from exc

        bedrock_creds = cast(dict[str, Any], validated.bedrock)  # type: ignore[attr-defined]
        await set_credentials(
            access_key_id=str(bedrock_creds.get("access_key_id", "")),
            secret_access_key=str(bedrock_creds.get("secret_access_key", "")),
            region=str(bedrock_creds.get("region", "us-east-1")),
            session_token=(
                str(bedrock_creds["session_token"])
                if bedrock_creds.get("session_token") is not None
                else None
            ),
        )
        # Discard the cached boto3 client so next call rebuilds with new creds.
        _bc.invalidate_client()
        return cast(dict[str, Any], SetCredentialsResult(ok=True).model_dump())  # type: ignore[attr-defined]

    server.register("set_credentials", handle_set_credentials)

    # ------------------------------------------------------------------
    # handle_user_message
    # ------------------------------------------------------------------

    async def handle_user_message(params: Any) -> dict[str, Any]:
        # Gate on credentials.
        if not await is_configured():
            raise BrainUnhealthyError(
                "Bedrock credentials not configured. Call set_credentials first."
            )

        try:
            _v_um = HandleUserMessageParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid handle_user_message params: {exc}") from exc

        validated_um = cast(HandleUserMessageParams, _v_um)
        if not validated_um.text or not validated_um.text.strip():
            raise ValueError("text must be non-empty")

        if validated_um.attachments:
            raise ValueError(
                "Attachments are not supported (INVALID_PARAMS)."
            )

        # If an explicit conversation_id is provided, switch to it.
        if validated_um.conversation_id is not None:
            from echo_brain.context.episodic import EpisodicError  # noqa: PLC0415
            try:
                await _es.set_active_conversation(validated_um.conversation_id)
            except EpisodicError as exc:
                raise RPCCallError(
                    code=INVALID_PARAMS,
                    message=f"conversation not found: {validated_um.conversation_id}",
                ) from exc

        # Hard-stop at 110% of monthly spend cap.
        # User turns are blocked; the heartbeat is disabled first.
        if _spend_tracker is not None:
            _current_total = await _spend_tracker.get_current_total()
            if _spend_tracker.should_hard_stop(_current_total):
                raise BrainUnhealthyError(
                    f"Monthly Bedrock spend cap exceeded "
                    f"(${_current_total:.4f} >= 110% of "
                    f"${_spend_tracker.cap_usd:.2f} cap). "
                    "Reset the counter in Settings or wait for a new billing month."
                )

        request_id = f"req-{uuid.uuid4().hex}"

        async def _turn_task() -> None:
            try:
                # User turns run at phase=7 when fully initialized, giving the
                # model access to the UI tool catalog (ui.show_artifact,
                # ui.ask_user, ui.notification). If initialize was not called,
                # _soul_manager / _context_engine remain None and the loop
                # degrades gracefully to a lower phase.
                _effective_phase = 7 if _soul_manager is not None else (
                    3 if _context_engine is not None else 2
                )
                # Warn when degraded: the model won't be able to call UI tools
                # without soul_manager.
                if _effective_phase < 7:
                    logger.warning(
                        "run_turn: phase=%d (degraded) - ui.show_artifact / ui.ask_user / ui.notification are NOT in this turn's tool catalog. Initialize requires both soul_manager and context_engine for phase=7.",
                        _effective_phase,
                    )
                await run_turn(
                    text=validated_um.text,
                    request_id=request_id,
                    attachments=None,
                    notify=_notify,
                    episodic=_es,
                    bedrock=_bc,
                    rpc_client=server,  # server acts as rpc_client for Swift calls
                    phase=_effective_phase,
                    soul_manager=_soul_manager,
                    context_engine=_context_engine,
                    spend_tracker=_spend_tracker,
                )
            except Exception as exc:  # broad: run_turn should catch everything, but just in case
                logger.error(
                    "Uncaught exception in turn task %r: %s",
                    request_id,
                    exc,
                    exc_info=True,
                )
            finally:
                async with server.active_turns_lock:
                    server.active_turns.pop(request_id, None)

        task = asyncio.create_task(_turn_task(), name=f"turn-{request_id}")
        async with server.active_turns_lock:
            server.active_turns[request_id] = task

        return cast(dict[str, Any], HandleUserMessageResult(request_id=request_id).model_dump())  # type: ignore[attr-defined]

    server.register("handle_user_message", handle_user_message)

    # ------------------------------------------------------------------
    # interrupt
    # ------------------------------------------------------------------

    async def handle_interrupt(params: Any) -> dict[str, Any]:
        try:
            _v_int = InterruptParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            # Even with bad params, return success (idempotent).
            # Log at DEBUG so the silent swallow is visible in development.
            logger.debug("interrupt: ignoring params validation error: %s", exc)
            return cast(dict[str, Any], InterruptResult().model_dump())  # type: ignore[attr-defined]

        validated_int = cast(InterruptParams, _v_int)
        await set_interrupt(validated_int.request_id)
        return cast(dict[str, Any], InterruptResult().model_dump())  # type: ignore[attr-defined]

    server.register("interrupt", handle_interrupt)

    # ------------------------------------------------------------------
    # get_status
    # ------------------------------------------------------------------

    async def handle_get_status(params: Any) -> dict[str, Any]:
        configured = await is_configured()
        async with server.active_turns_lock:
            active_count = len(server.active_turns)
        state: str
        if not configured:
            state = "unconfigured"
        elif active_count > 0:
            state = "busy"
        else:
            state = "ready"

        return cast(dict[str, Any], GetStatusResult(  # type: ignore[attr-defined]
            state=state,
            pending_tasks=active_count,
            last_error=server.last_error,
            bedrock_configured=configured,
        ).model_dump())

    server.register("get_status", handle_get_status)

    # ------------------------------------------------------------------
    # Main handlers
    # ------------------------------------------------------------------

    async def handle_initialize(params: Any) -> dict[str, Any]:
        """Initialize the brain: load soul.md, ContextEngine, HeartbeatManager.

        Sets _soul_manager (soul injection + soul.edit),
        _context_engine (retrieval / summarization / embeddings),
        _heartbeat_manager (tick dispatch), and _spend_tracker (monthly spend cap).
        All are module-level globals so downstream handlers see them.
        """
        global _soul_manager, _context_engine, _heartbeat_manager, _spend_tracker, _workdir_indexer
        logger.info("initialize called")
        soul_version = 0

        p: Any = params or {}
        workdir_str: str = p.get("workdir", "") if isinstance(p, dict) else ""

        # Build SpendTracker first so it can be passed to TitanEmbedder and
        # HeartbeatManager for cost wiring.
        try:
            from echo_brain.llm.spend_tracker import get_spend_tracker  # noqa: PLC0415

            # Read cap from settings if provided. Accept it at the top-level or
            # inside the nested ``config`` object (Swift wraps optional flags there).
            _cap: float = 50.0
            settings_cap = None
            if isinstance(p, dict):
                settings_cap = p.get("spend_cap_monthly_usd")
                if settings_cap is None:
                    nested_cfg = p.get("config")
                    if isinstance(nested_cfg, dict):
                        settings_cap = nested_cfg.get("spend_cap_monthly_usd")
            if settings_cap is not None:
                try:
                    _cap = float(settings_cap)
                except (TypeError, ValueError):
                    pass
            _spend_tracker = await get_spend_tracker(cap_usd=_cap)
            logger.info(
                "initialize: SpendTracker built cap_usd=%.2f",
                _cap,
            )
        except Exception as exc:
            logger.error(
                "initialize: SpendTracker build failed (non-fatal): %s", exc
            )

        # Load soul.md from workdir.
        if workdir_str:
            try:
                from echo_brain.soul.loader import ensure_default_soul  # noqa: PLC0415
                from echo_brain.soul.editor import SoulManager  # noqa: PLC0415
                import pathlib  # noqa: PLC0415

                workdir = pathlib.Path(workdir_str)
                soul = ensure_default_soul(workdir)
                history_dir = workdir / "soul.history"
                _soul_manager = SoulManager(
                    soul=soul,
                    last_known_good=soul,
                    soul_path=workdir / "soul.md",
                    history_dir=history_dir,
                )
                soul_version = soul.frontmatter.version
                logger.info("initialize: soul.md loaded v%d", soul_version)
            except Exception as exc:
                logger.error("initialize: soul load failed (non-fatal): %s", exc)

            # Build ContextEngine so retrieval and reflection are live.
            # All stores share the same workdir SQLite databases.
            #
            # Rebind _es to workdir/episodic.db BEFORE constructing ContextEngine.
            # This guarantees the write store is always unified to workdir even
            # if ContextEngine construction later fails.
            #
            # initialize() is non-idempotent w.r.t. active-conversation state.
            # Expected Swift call order: set_credentials -> initialize -> first message.
            # Calling initialize() while a turn is in-flight is not safe.
            import pathlib  # noqa: PLC0415
            from echo_brain.context.episodic import EpisodicStore  # noqa: PLC0415

            workdir = pathlib.Path(workdir_str)

            nonlocal _es
            _es = EpisodicStore(path=workdir / "episodic.db")
            logger.info(
                "initialize: episodic store rebound to %s",
                workdir / "episodic.db",
            )

            # Build ContextEngine using the already-rebound _es. If this block
            # raises, _es is still correctly bound to workdir/episodic.db so
            # writes remain consistent; only retrieval is unavailable.
            try:
                from echo_brain.context.semantic import SemanticStore  # noqa: PLC0415
                from echo_brain.context.procedural import ProceduralStore  # noqa: PLC0415
                from echo_brain.context.retrieval import HybridRetriever  # noqa: PLC0415
                from echo_brain.context.summarizer import EpisodicSummarizer  # noqa: PLC0415
                from echo_brain.context.embeddings import TitanEmbedder  # noqa: PLC0415
                from echo_brain.context.engine import ContextEngine  # noqa: PLC0415

                # Pass the SAME _es instance to ContextEngine so reads and
                # writes share one SQLite file.
                ce_semantic = SemanticStore(path=workdir / "semantic.db")
                ce_procedural = ProceduralStore(path=workdir / "procedural.db")
                # TitanEmbedder manages its own BedrockClient credentials internally.
                # Pass spend_tracker so embed call costs are recorded.
                ce_embedder = TitanEmbedder(
                    cache_db_path=workdir / "embed_cache.db",
                    spend_tracker=_spend_tracker,
                )
                ce_retriever = HybridRetriever(
                    semantic=ce_semantic,
                    procedural=ce_procedural,
                    embedder=ce_embedder,
                )
                ce_summarizer = EpisodicSummarizer()
                _context_engine = ContextEngine(
                    episodic=_es,
                    semantic=ce_semantic,
                    procedural=ce_procedural,
                    retriever=ce_retriever,
                    summarizer=ce_summarizer,
                    embedder=ce_embedder,
                    bedrock=_bc,
                )
                logger.info("initialize: ContextEngine built (context + retrieval active)")
            except Exception as exc:
                # Log at ERROR with exc_info so the degradation is diagnosable.
                logger.error(
                    "initialize: ContextEngine build failed (non-fatal, running without long-term memory): %s",
                    exc,
                    exc_info=True,
                )

        # Build HeartbeatManager. Pass spend_tracker so heartbeat ticks count
        # toward the monthly cap.
        if workdir_str:
            try:
                import pathlib as _pathlib  # noqa: PLC0415
                from echo_brain.heartbeat.scheduler import HeartbeatManager  # noqa: PLC0415

                workdir = _pathlib.Path(workdir_str)
                _heartbeat_manager = HeartbeatManager(
                    workdir=workdir,
                    spend_tracker=_spend_tracker,
                )
                logger.info("initialize: HeartbeatManager built (heartbeat active)")
            except Exception as exc:
                logger.error(
                    "initialize: HeartbeatManager build failed (non-fatal): %s", exc
                )

        return {"version": "0.1.0", "capabilities": [], "soul_version": soul_version}

    async def handle_reload_heartbeat(params: Any) -> dict[str, Any]:
        """Reload heartbeat.md from disk (FSEvents-triggered or Settings change).

        Returns the effective {enabled, interval_minutes, ok} so Swift can
        re-arm the timer with the new interval.
        """
        if _heartbeat_manager is None:
            logger.warning("reload_heartbeat: heartbeat manager not initialized; skipping")
            return {"enabled": False, "interval_minutes": 15, "ok": False}

        from echo_brain.heartbeat.scheduler import reload_heartbeat_doc  # noqa: PLC0415

        async def _notify_local(method: str, notif_params: dict[str, Any]) -> None:
            await server.notify(method, notif_params)

        result = reload_heartbeat_doc(_heartbeat_manager, notify_fn=_notify_local)
        logger.info(
            "reload_heartbeat: enabled=%s interval=%d ok=%s",
            result["enabled"], result["interval_minutes"], result["ok"],
        )
        return result

    async def handle_shutdown(params: Any) -> dict[str, Any]:
        logger.info("shutdown called")
        return {}

    async def handle_run_heartbeat_tick(params: Any) -> dict[str, Any]:
        """Run a heartbeat tick - blocks until complete.

        Re-reads heartbeat.md, determines applicable tasks, runs them sequentially.
        Returns only after the whole tick completes so Swift clears aTickIsAlreadyRunning.
        Swift sets its RPC timeout to tickWallClockCeiling + 30s.
        """
        from echo_brain.rpc.schema import RunHeartbeatTickParams  # noqa: PLC0415

        logger.info("run_heartbeat_tick called")

        try:
            _vht = RunHeartbeatTickParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid run_heartbeat_tick params: {exc}") from exc

        timestamp: str = cast(Any, _vht).timestamp  # type: ignore[attr-defined]

        # Bail early if not yet initialized.
        if _heartbeat_manager is None:
            logger.warning(
                "run_heartbeat_tick: heartbeat manager not initialized "
                "(was initialize called?); skipping tick"
            )
            return {"tasks_run": 0, "notifications": [], "would_have_count": 0}

        # Blocking tick execution.
        result = await _heartbeat_manager.on_tick(
            timestamp=timestamp,
            bedrock=_bc,
            rpc_client=server,
            context_engine=_context_engine,
            soul_manager=_soul_manager,
            notify_fn=_notify,
        )
        return result

    async def handle_ingest_event(params: Any) -> dict[str, Any]:
        # Stub: no agent loop dispatch yet.
        logger.info("ingest_event called (stub, no agent loop dispatch)")
        return {}

    async def handle_reload_soul(params: Any) -> dict[str, Any]:
        """Re-parse soul.md from disk (FSEvents-triggered).

        Last-known-good fallback:
        - Valid: backup previous, swap in, return new soul_version.
        - Invalid: keep current, log, surface system message, return unchanged version.
        - Self-write guard: if (version, last_editor) matches expected write, no-op.
        """
        global _soul_manager
        if _soul_manager is None:
            logger.warning("reload_soul: soul_manager not initialized; skipping")
            return {"soul_version": 0}

        async def _notify(method: str, params: dict[str, Any]) -> None:
            await server.notify(method, params)

        from echo_brain.soul.editor import reload_soul_from_disk  # noqa: PLC0415
        from echo_brain.soul.loader import SoulParseError  # noqa: PLC0415

        # Check for parse failure so we can surface a system message.
        try:
            text = _soul_manager.soul_path.read_text(encoding="utf-8")
        except OSError as exc:
            logger.error("reload_soul: cannot read soul.md: %s", exc)
            await server.notify(
                "ui.show_in_chat",
                {
                    "role": "system",
                    "content": (
                        f"soul.md could not be read ({exc}). "
                        "Echo is running on the last valid version "
                        f"(v{_soul_manager.soul.frontmatter.version}). "
                        "Check the file and fix or roll back from Settings."
                    ),
                },
            )
            return {"soul_version": _soul_manager.soul.frontmatter.version}

        try:
            from echo_brain.soul.loader import parse_soul as _parse_soul  # noqa: PLC0415
            _parse_soul(text)  # validate before calling reload_soul_from_disk
        except SoulParseError as exc:
            logger.error("reload_soul: parse failed: %s; keeping last-known-good", exc)
            await server.notify(
                "ui.show_in_chat",
                {
                    "role": "system",
                    "content": (
                        f"soul.md failed to load ({exc}). "
                        "Echo is still running on the last valid version "
                        f"(v{_soul_manager.soul.frontmatter.version}). "
                        "Fix the file or roll back from Settings > Identity."
                    ),
                },
            )
            return {"soul_version": _soul_manager.soul.frontmatter.version}

        new_version = await reload_soul_from_disk(_soul_manager, _notify)
        return {"soul_version": new_version}

    async def handle_rollback_soul(params: Any) -> dict[str, Any]:
        """Restore a historical soul version (non-destructive).

        Validates the target (historical) version, not the current one.
        Immutability check is skipped (user-initiated).
        """
        global _soul_manager
        if _soul_manager is None:
            return {"soul_version": 0, "ok": False}

        from echo_brain.rpc.schema import RollbackSoulParams  # noqa: PLC0415
        from echo_brain.soul.editor import rollback_soul, SoulRollbackError  # noqa: PLC0415

        try:
            rsp = RollbackSoulParams.model_validate(params or {})
        except Exception as exc:
            raise ValueError(f"Invalid rollback_soul params: {exc}") from exc

        async def _notify(method: str, notif_params: dict[str, Any]) -> None:
            await server.notify(method, notif_params)

        try:
            result = await rollback_soul(
                target_version=rsp.version,
                soul_manager=_soul_manager,
                notify=_notify,
            )
            return {"soul_version": result.new_version, "ok": result.ok}
        except SoulRollbackError as exc:
            logger.error("rollback_soul failed: %s", exc)
            return {"soul_version": _soul_manager.soul.frontmatter.version, "ok": False}

    # ------------------------------------------------------------------
    # get_soul_version
    # ------------------------------------------------------------------

    async def handle_get_soul_version(params: Any) -> dict[str, Any]:
        """Return the raw text of soul.history/v<version>.md.

        Read-only; does not go through the immutability/edit pathway.
        Content is the full raw soul.md text, shown only to the user in
        the rollback UI. Logged as "get_soul_version v<N>" without content.
        """
        global _soul_manager
        if _soul_manager is None:
            raise ValueError("soul_manager not initialized; call initialize first")

        try:
            _vp = GetSoulVersionParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid get_soul_version params: {exc}") from exc

        vp = cast(GetSoulVersionParams, _vp)
        logger.info("get_soul_version v%d", vp.version)  # type: ignore[attr-defined]

        history_path = _soul_manager.history_dir / f"v{vp.version}.md"  # type: ignore[attr-defined]
        if not history_path.exists():
            # INVALID_PARAMS with structured reason.
            raise ValueError(
                f"version_not_found: soul.history/v{vp.version}.md does not exist"  # type: ignore[attr-defined]
            )

        try:
            content = history_path.read_text(encoding="utf-8")
        except OSError as exc:
            raise ValueError(
                f"version_not_found: cannot read soul.history/v{vp.version}.md: {exc}"  # type: ignore[attr-defined]
            ) from exc

        return {"content": content, "version": vp.version}  # type: ignore[attr-defined]

    # ------------------------------------------------------------------
    # list_soul_versions
    # ------------------------------------------------------------------

    async def handle_list_soul_versions(params: Any) -> dict[str, Any]:
        """Return all available soul history versions, newest-first.

        Parses frontmatter of each v*.md to extract timestamp and last_editor.
        Unparseable files return empty strings for those fields.
        Log as "list_soul_versions" without content.
        """
        global _soul_manager
        if _soul_manager is None:
            raise ValueError("soul_manager not initialized; call initialize first")

        logger.info("list_soul_versions called")

        history_dir = _soul_manager.history_dir
        entries: list[dict[str, Any]] = []

        if history_dir.exists():
            import re as _re  # noqa: PLC0415

            _version_re = _re.compile(r"^v(\d+)\.md$")
            for fpath in sorted(history_dir.iterdir()):
                m = _version_re.match(fpath.name)
                if not m or not fpath.is_file():
                    continue
                ver = int(m.group(1))
                timestamp = ""
                last_editor = ""
                try:
                    text = fpath.read_text(encoding="utf-8")
                    # Fast frontmatter parse: look for version/last_edited/last_editor lines
                    for line in text.splitlines():
                        if line.startswith("last_edited:"):
                            timestamp = line.split(":", 1)[1].strip()
                        elif line.startswith("last_editor:"):
                            last_editor = line.split(":", 1)[1].strip()
                        elif line.startswith("---") and timestamp:
                            break
                except OSError:
                    pass
                entries.append({
                    "version": ver,
                    "timestamp": timestamp,
                    "last_editor": last_editor,
                    "summary": None,
                })

        # newest-first
        entries.sort(key=lambda e: e["version"], reverse=True)
        return {"versions": entries}

    # ------------------------------------------------------------------
    # clear_soul_history
    # ------------------------------------------------------------------

    async def handle_clear_soul_history(params: Any) -> dict[str, Any]:
        """Delete all soul.history/v*.md files.

        Does not delete the current soul.md. Non-destructive to live state.
        """
        global _soul_manager
        if _soul_manager is None:
            raise ValueError("soul_manager not initialized; call initialize first")

        from echo_brain.soul.editor import clear_soul_history as _clear_history  # noqa: PLC0415

        logger.info("clear_soul_history called")
        deleted = _clear_history(_soul_manager.history_dir)
        return {"deleted": deleted, "ok": True}

    # ------------------------------------------------------------------
    # Spend cap RPCs
    # ------------------------------------------------------------------

    async def handle_get_spend_status(params: Any) -> dict[str, Any]:
        """Return month-to-date Bedrock spend status (Swift Settings UI)."""
        from datetime import datetime as _dt, timezone as _tz  # noqa: PLC0415

        def _cycle_start(month_yyyymm: str) -> str:
            """Return ISO date string for first day of the given YYYYMM month."""
            year = int(month_yyyymm[:4])
            month = int(month_yyyymm[4:])
            return f"{year:04}-{month:02}-01"

        def _current_month_key() -> str:
            now = _dt.now(_tz.utc)
            return now.strftime("%Y%m")

        if _spend_tracker is None:
            # Return zeros before initialize is called.
            _month = _current_month_key()
            return cast(dict[str, Any], GetSpendStatusResult(
                month_to_date_usd=0.0,
                monthly_cap_usd=50.0,
                percent_used=0.0,
                hard_stop_active=False,
                cycle_start=_cycle_start(_month),
                month_yyyymm=_month,
                request_count=0,
            ).model_dump())
        status = await _spend_tracker.get_month_status()
        mtd = float(status["total_usd"])
        cap = float(status["cap_usd"])
        month_key = str(status["month_yyyymm"])
        return cast(dict[str, Any], GetSpendStatusResult(
            month_to_date_usd=mtd,
            monthly_cap_usd=cap,
            percent_used=float(status["percent_used"]),
            hard_stop_active=_spend_tracker.should_hard_stop(mtd),
            cycle_start=_cycle_start(month_key),
            month_yyyymm=month_key,
            request_count=int(status["request_count"]),
        ).model_dump())

    async def handle_set_spend_cap(params: Any) -> dict[str, Any]:
        """Update the monthly spend cap."""
        try:
            _vsc = SetSpendCapParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid set_spend_cap params: {exc}") from exc
        new_cap = float(cast(Any, _vsc).monthly_cap_usd)
        if _spend_tracker is not None:
            _spend_tracker.set_cap(new_cap)
        logger.info("set_spend_cap monthly_cap_usd=%.2f", new_cap)
        return cast(dict[str, Any], SetSpendCapResult(ok=True, cap_usd=new_cap).model_dump())

    async def handle_reset_spend_counter(params: Any) -> dict[str, Any]:
        """Delete current month's spend row (admin / test reset)."""
        if _spend_tracker is not None:
            await _spend_tracker.reset_month()
            post_reset_total = await _spend_tracker.get_current_total()
        else:
            post_reset_total = 0.0
        logger.info("reset_spend_counter: current month reset post_total=%.6f", post_reset_total)
        return cast(dict[str, Any], ResetSpendCounterResult(
            ok=True,
            month_to_date_usd=post_reset_total,
        ).model_dump())

    # ------------------------------------------------------------------
    # Crash reporting consent RPC
    # ------------------------------------------------------------------

    async def handle_set_crash_reporting_consent(params: Any) -> dict[str, Any]:
        """Set crash-reporting opt-in flags.

        Python-side Sentry is initialized if python_enabled=True.
        Swift-side Sentry is handled by Swift (out of scope here).
        """
        global _crash_reporting_python_consent
        import os as _os  # noqa: PLC0415
        p_raw: Any = params or {}
        python_consent: bool = bool(
            p_raw.get("python_enabled", False) if isinstance(p_raw, dict) else False
        )
        _crash_reporting_python_consent = python_consent
        if python_consent:
            from echo_brain.util.crash_reporting import (  # noqa: PLC0415
                get_dsn_from_env,
                init_sentry,
            )
            dsn = get_dsn_from_env()
            _sentry_env = _os.environ.get("ECHO_SENTRY_ENVIRONMENT", "production")
            _sentry_ver = _os.environ.get("ECHO_APP_VERSION", "0.1.0")
            init_sentry(dsn=dsn, environment=_sentry_env, version=_sentry_ver)
            logger.info("set_crash_reporting_consent: python Sentry enabled")
        else:
            logger.info("set_crash_reporting_consent: python Sentry disabled/no-op")
        return cast(
            dict[str, Any],
            SetCrashReportingConsentResult(ok=True).model_dump(),
        )

    # ------------------------------------------------------------------
    # Runtime settings: set_log_level
    # ------------------------------------------------------------------

    async def handle_set_log_level(params: Any) -> dict[str, Any]:
        """Set the root Python logger level at runtime (e.g. from Swift Settings)."""
        try:
            _vll = SetLogLevelParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid set_log_level params: {exc}") from exc
        level_str = cast(Any, _vll).level.upper()  # type: ignore[attr-defined]
        logging.getLogger().setLevel(level_str)
        logger.info("set_log_level: root logger level set to %s", level_str)
        return cast(dict[str, Any], SetLogLevelResult(ok=True).model_dump())

    # ------------------------------------------------------------------
    # Runtime settings: set_model_config
    # ------------------------------------------------------------------

    async def handle_set_model_config(params: Any) -> dict[str, Any]:
        """Update BedrockClient model IDs / region from Swift Settings > Models pane.

        Re-creates _bc with the new defaults so subsequent turns pick them up.
        Returns {ok: true, applied: [list of fields that changed]}.
        """
        nonlocal _bc
        try:
            _vmc = SetModelConfigParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid set_model_config params: {exc}") from exc

        from echo_brain.llm.bedrock import BedrockClient  # noqa: PLC0415

        p_mc = cast(SetModelConfigParams, _vmc)
        applied: list[str] = []

        cur_main: str = cast(Any, _bc)._model_id  # type: ignore[attr-defined]
        new_main = p_mc.main_model_id if p_mc.main_model_id is not None else cur_main
        if p_mc.main_model_id is not None and p_mc.main_model_id != cur_main:
            applied.append("main_model_id")

        # For region: invalidate the cached boto3 client so the next call
        # re-reads credentials (which carry the region).
        if p_mc.region is not None:
            applied.append("region")
            _bc.invalidate_client()

        # Recreate _bc with the new main model ID.
        _bc = BedrockClient(model_id=new_main)

        if p_mc.reflection_model_id is not None:
            applied.append("reflection_model_id")
            # Reflection model override is logged; wiring through context is future work.
            logger.info(
                "set_model_config: reflection_model_id=%s (override noted, not yet wired)",
                p_mc.reflection_model_id,
            )

        if p_mc.embedding_model_id is not None:
            applied.append("embedding_model_id")
            logger.info(
                "set_model_config: embedding_model_id=%s (override noted, not yet wired)",
                p_mc.embedding_model_id,
            )

        logger.info("set_model_config applied=%r main_model=%s", applied, new_main)
        return cast(dict[str, Any], SetModelConfigResult(ok=True, applied=applied).model_dump())

    # ------------------------------------------------------------------
    # verify_model_availability
    # ------------------------------------------------------------------

    async def handle_verify_model_availability(params: Any) -> dict[str, Any]:
        """Check whether *model_id* is accessible in the current region."""
        try:
            _vva = VerifyModelAvailabilityParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid verify_model_availability params: {exc}") from exc

        model_id: str = cast(Any, _vva).model_id  # type: ignore[attr-defined]
        try:
            available = await _bc.verify_model_availability(model_id)
            return cast(
                dict[str, Any],
                VerifyModelAvailabilityResult(available=available).model_dump(),
            )
        except Exception as exc:
            err_str = str(exc)
            logger.warning(
                "verify_model_availability model=%s error: %s", model_id, err_str
            )
            return cast(
                dict[str, Any],
                VerifyModelAvailabilityResult(available=False, error=err_str).model_dump(),
            )

    # ------------------------------------------------------------------
    # Conversation persistence
    # ------------------------------------------------------------------

    async def handle_new_conversation(params: Any) -> dict[str, Any]:
        """Create a new conversation (hard reset). Returns the new conversation_id."""
        # Validate params (empty object - forward-compat)
        try:
            NewConversationParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid new_conversation params: {exc}") from exc

        new_id = await _es.force_new_conversation()
        logger.info("new_conversation: created %s", new_id)
        return cast(dict[str, Any], NewConversationResult(conversation_id=new_id).model_dump())

    async def handle_list_conversations(params: Any) -> dict[str, Any]:
        """Return a paginated list of conversations ordered by last_active_at DESC."""
        try:
            _vlc = ListConversationsParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid list_conversations params: {exc}") from exc

        vlc = cast(ListConversationsParams, _vlc)
        await _es.initialise()
        rows = await _es.list_conversations(limit=vlc.limit, offset=vlc.offset)  # type: ignore[attr-defined]
        summaries = [
            ConversationSummary(
                id=r["id"],
                started_at=r["started_at"],
                last_active_at=r["last_active_at"],
                title=r["title"],
            )
            for r in rows
        ]
        return cast(
            dict[str, Any],
            ListConversationsResult(conversations=summaries).model_dump(),
        )

    async def handle_load_conversation(params: Any) -> dict[str, Any]:
        """Load all turns for a conversation; sets it as the active conversation."""
        from echo_brain.context.episodic import EpisodicError  # noqa: PLC0415

        try:
            _vload = LoadConversationParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid load_conversation params: {exc}") from exc

        vload = cast(LoadConversationParams, _vload)
        await _es.initialise()
        try:
            turns_raw = await _es.load_conversation(vload.conversation_id)  # type: ignore[attr-defined]
        except EpisodicError as exc:
            raise RPCCallError(
                code=INVALID_PARAMS,
                message="conversation not found",
            ) from exc

        # Determine truncation: load_conversation returns at most 500.
        # The store sets truncated implicitly - we infer from the raw row count
        # by checking against the cap via a fresh count query.  For simplicity,
        # the store's load_conversation only returns turns; we detect truncation
        # by comparing len(turns_raw) == 500 meaning there *might* be more.
        # The store already computed this - expose it via a sentinel: if exactly
        # 500 rows are returned we set truncated=True (conservative; accurate
        # for conversations with exactly 500 turns too, acceptable per spec).
        truncated = len(turns_raw) == 500

        turn_summaries = [
            TurnSummary(
                id=t["id"],
                role=t["role"],
                content=t["content"],
                ts=t["ts"],
                metadata=t["metadata"] if t.get("metadata") else None,
            )
            for t in turns_raw
        ]
        return cast(
            dict[str, Any],
            LoadConversationResult(turns=turn_summaries, truncated=truncated).model_dump(),
        )

    # ------------------------------------------------------------------
    # Workdir semantic index RPCs
    # ------------------------------------------------------------------

    async def handle_sync_workdir_batch(params: Any) -> dict[str, Any]:
        """Index a batch of files or trigger a full reindex.

        params: {paths: list[str] | null, force: bool = false}
        Returns: {indexed, skipped, failed, embed_calls_used}
        Raises -32004 WORKDIR_OVER_CAP if cap exceeded and not force.
        """
        try:
            _vswb = SyncWorkdirBatchParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid sync_workdir_batch params: {exc}") from exc

        p_swb = cast(SyncWorkdirBatchParams, _vswb)

        if _workdir_indexer is None:
            logger.warning("sync_workdir_batch: WorkdirIndexer not initialized; skipping")
            return cast(dict[str, Any], SyncWorkdirBatchResult(
                indexed=0, skipped=0, failed=[], embed_calls_used=0
            ).model_dump())

        from echo_brain.workdir.indexer import WorkdirOverCapError, WorkdirOutOfScopeError  # noqa: PLC0415

        raw_paths: list[str] | None = p_swb.paths
        force: bool = p_swb.force

        # Convert str paths -> Path objects; None means full reindex
        path_objs: list[Any] | None = None
        if raw_paths is not None:
            import pathlib as _pl  # noqa: PLC0415
            path_objs = [_pl.Path(p) for p in raw_paths]

            # Belt-and-suspenders pre-flight in the handler layer.
            workdir_root: str = str(cast(Any, _workdir_indexer)._workdir)
            bad: list[str] = []
            for _p in path_objs:
                try:
                    resolved_str = str(_pl.Path(_p).resolve())
                except (OSError, ValueError):
                    resolved_str = str(_p)
                if not resolved_str.startswith(workdir_root):
                    bad.append(resolved_str)
            if bad:
                logger.warning(
                    "handle_sync_workdir_batch F1_preflight: %d path(s) outside workdir "
                    "workdir=%s bad=%s - refusing batch (tamper signal)",
                    len(bad), workdir_root, bad,
                )
                raise RPCCallError(
                    code=WORKDIR_OUT_OF_SCOPE,
                    message=f"Path(s) outside workdir: {bad[0]}",
                    data={"type": "WORKDIR_OUT_OF_SCOPE", "bad_paths": bad},
                )

        batch_id = str(uuid.uuid4())

        async def _progress_notify(method: str, notif_params: dict[str, Any]) -> None:
            await _notify(method, notif_params)

        try:
            result = await cast(Any, _workdir_indexer).sync_batch(
                path_objs,
                notify_fn=_progress_notify,
                force=force,
            )
        except WorkdirOutOfScopeError as exc:
            # indexer-layer scope violation (defense in depth layer 2)
            logger.warning(
                "sync_workdir_batch F1_indexer_violation bad_path=%s workdir=%s",
                exc.bad_path, exc.workdir,
            )
            raise RPCCallError(
                code=WORKDIR_OUT_OF_SCOPE,
                message=str(exc),
                data={"type": "WORKDIR_OUT_OF_SCOPE", "bad_path": exc.bad_path},
            ) from exc
        except WorkdirOverCapError as exc:
            logger.info(
                "sync_workdir_batch over_cap reason=%s estimated_usd=%.6f",
                exc.reason,
                exc.estimate.estimated_usd,
            )
            cap_usd: float = 0.0
            current_usd: float = 0.0
            if _spend_tracker is not None:
                try:
                    current_usd = await _spend_tracker.get_current_total()
                    cap_usd = float(cast(Any, _spend_tracker).cap_usd)
                except Exception:  # non-fatal: notification must not mask the real error
                    pass
            await _notify(
                "workdir.over_cap",
                {
                    "reason": exc.reason,
                    "current_total_usd": current_usd,
                    "estimated_usd": exc.estimate.estimated_usd,
                    "cap_usd": cap_usd,
                },
            )
            raise RPCCallError(
                code=WORKDIR_OVER_CAP,
                message=exc.reason,
                data={"type": "WORKDIR_OVER_CAP", "estimated_usd": exc.estimate.estimated_usd},
            ) from exc

        await _notify(
            "workdir.sync_done",
            {
                "batch_id": batch_id,
                "indexed": result.indexed,
                "skipped": result.skipped,
                "failed": result.failed,
                "embed_calls_used": result.embed_calls_used,
            },
        )

        logger.info(
            "sync_workdir_batch done batch_id=%s indexed=%d skipped=%d failed=%d",
            batch_id, result.indexed, result.skipped, len(result.failed),
        )
        return cast(dict[str, Any], SyncWorkdirBatchResult(
            indexed=result.indexed,
            skipped=result.skipped,
            failed=result.failed,
            embed_calls_used=result.embed_calls_used,
        ).model_dump())

    async def handle_dismiss_workdir_batch(params: Any) -> dict[str, Any]:
        """Acknowledge a dismissed batch (no-op - Swift uses this to drop a batch).

        params: {batch_id: str}
        Returns: {ok: true}

        batch_id is validated via DismissWorkdirBatchParams (max 128 chars).
        """
        try:
            _vdwb = DismissWorkdirBatchParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid dismiss_workdir_batch params: {exc}") from exc
        batch_id_str = cast(Any, _vdwb).batch_id
        logger.info("dismiss_workdir_batch batch_id=%s (acknowledged, no-op)", batch_id_str)
        return {"ok": True}

    async def handle_get_workdir_status(params: Any) -> dict[str, Any]:
        """Return current workdir index statistics.

        Returns: {indexed_files, total_size_mb, last_sync_at, workdir_index_available}
        """
        if _workdir_indexer is None:
            return cast(dict[str, Any], GetWorkdirStatusResult(
                indexed_files=0,
                total_size_mb=0.0,
                last_sync_at="",
                workdir_index_available=False,
            ).model_dump())

        indexer_store = cast(Any, _workdir_indexer)._store
        try:
            file_count = await indexer_store.count_files()
            total_bytes = await indexer_store.total_size_bytes()
            all_files = await indexer_store.list_files()
        except Exception as exc:
            logger.warning("get_workdir_status: store query failed: %s", exc)
            return cast(dict[str, Any], GetWorkdirStatusResult(
                indexed_files=0,
                total_size_mb=0.0,
                last_sync_at="",
                workdir_index_available=True,
            ).model_dump())

        total_mb = total_bytes / (1024 * 1024)

        last_sync_at = ""
        for f in all_files:
            ts = f.get("last_synced_at", "")
            if ts and (not last_sync_at or ts > last_sync_at):
                last_sync_at = ts

        return cast(dict[str, Any], GetWorkdirStatusResult(
            indexed_files=file_count,
            total_size_mb=round(total_mb, 3),
            last_sync_at=last_sync_at,
            workdir_index_available=True,
        ).model_dump())

    async def handle_set_workdir_sync_policy(params: Any) -> dict[str, Any]:
        """Persist per-file size cap to workdir_meta.

        params: {file_size_cap_mb: float}
        Returns: {ok: true}
        """
        try:
            _vwsp = SetWorkdirSyncPolicyParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid set_workdir_sync_policy params: {exc}") from exc

        cap_mb = float(cast(Any, _vwsp).file_size_cap_mb)

        if _workdir_indexer is not None:
            indexer_store = cast(Any, _workdir_indexer)._store
            try:
                await indexer_store.set_meta("file_size_cap_mb", str(cap_mb))
                cast(Any, _workdir_indexer)._max_file_size_bytes = int(cap_mb * 1024 * 1024)
            except Exception as exc:
                logger.warning("set_workdir_sync_policy: store write failed: %s", exc)

        logger.info("set_workdir_sync_policy file_size_cap_mb=%.2f", cap_mb)
        return cast(dict[str, Any], SetWorkdirSyncPolicyResult(ok=True).model_dump())

    async def handle_reload_workdir_ignore(params: Any) -> dict[str, Any]:
        """Reload .gitignore + .echoignore and purge newly-ignored files from the DB.

        Actively deletes newly-ignored files from the DB and fires a notification.

        params: {} (no params - uses workdir already known to indexer)
        Returns: {purged_count: int, purged_paths: list[str]}
        """
        try:
            ReloadWorkdirIgnoreParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid reload_workdir_ignore params: {exc}") from exc

        if _workdir_indexer is None:
            logger.warning("reload_workdir_ignore: WorkdirIndexer not initialized; skipping")
            return cast(dict[str, Any], ReloadWorkdirIgnoreResult(
                purged_count=0, purged_paths=[],
            ).model_dump())

        newly_ignored = await cast(Any, _workdir_indexer).reload_ignore()

        await _notify(
            "workdir.ignore_changed",
            {"newly_ignored_paths": newly_ignored},
        )

        logger.info(
            "reload_workdir_ignore done purged_count=%d", len(newly_ignored)
        )
        return cast(dict[str, Any], ReloadWorkdirIgnoreResult(
            purged_count=len(newly_ignored),
            purged_paths=newly_ignored,
        ).model_dump())

    async def handle_create_default_echoignore(params: Any) -> dict[str, Any]:
        """Create the default .echoignore file in the workdir if it doesn't exist.

        Uses O_CREAT|O_EXCL for true exclusive create (never overwrites).
        Sets permissions to 0o600 (owner read/write only).

        params: {} (no params - uses workdir already known to indexer)
        Returns: {ok: bool, reason: str}
        """
        try:
            CreateDefaultEchoignoreParams.model_validate(params or {})  # type: ignore[attr-defined]
        except Exception as exc:
            raise ValueError(f"Invalid create_default_echoignore params: {exc}") from exc

        if _workdir_indexer is None:
            logger.warning("create_default_echoignore: WorkdirIndexer not initialized")
            return cast(dict[str, Any], CreateDefaultEchoignoreResult(
                ok=False, reason="WorkdirIndexer not initialized",
            ).model_dump())

        import os  # noqa: PLC0415
        from echo_brain.workdir.ignore import ECHOIGNORE_DEFAULT_TEMPLATE  # noqa: PLC0415

        workdir_path = cast(Any, _workdir_indexer)._workdir  # type: ignore[redundant-cast]
        echoignore_path = workdir_path / ".echoignore"

        try:
            fd = os.open(str(echoignore_path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            try:
                os.write(fd, ECHOIGNORE_DEFAULT_TEMPLATE.encode("utf-8"))
            finally:
                os.close(fd)
            os.chmod(str(echoignore_path), 0o600)
            logger.info(
                "create_default_echoignore: wrote %s (mode=0o600)", echoignore_path
            )
            return cast(dict[str, Any], CreateDefaultEchoignoreResult(ok=True).model_dump())
        except FileExistsError:
            logger.info(
                "create_default_echoignore: %s already exists, skipping", echoignore_path
            )
            return cast(dict[str, Any], CreateDefaultEchoignoreResult(
                ok=False, reason="already exists",
            ).model_dump())
        except OSError as exc:
            logger.warning(
                "create_default_echoignore: write failed path=%s error=%s", echoignore_path, exc
            )
            return cast(dict[str, Any], CreateDefaultEchoignoreResult(
                ok=False, reason=f"write failed: {exc}",
            ).model_dump())

    server.register("initialize", handle_initialize)
    server.register("shutdown", handle_shutdown)
    server.register("run_heartbeat_tick", handle_run_heartbeat_tick)
    server.register("reload_heartbeat", handle_reload_heartbeat)
    server.register("ingest_event", handle_ingest_event)
    server.register("reload_soul", handle_reload_soul)
    server.register("rollback_soul", handle_rollback_soul)
    server.register("get_soul_version", handle_get_soul_version)
    server.register("list_soul_versions", handle_list_soul_versions)
    server.register("clear_soul_history", handle_clear_soul_history)
    server.register("get_spend_status", handle_get_spend_status)
    server.register("set_spend_cap", handle_set_spend_cap)
    server.register("new_conversation", handle_new_conversation)
    server.register("list_conversations", handle_list_conversations)
    server.register("load_conversation", handle_load_conversation)
    server.register("reset_spend_counter", handle_reset_spend_counter)
    server.register("set_crash_reporting_consent", handle_set_crash_reporting_consent)
    server.register("set_log_level", handle_set_log_level)
    server.register("set_model_config", handle_set_model_config)
    server.register("verify_model_availability", handle_verify_model_availability)
    server.register("sync_workdir_batch", handle_sync_workdir_batch)
    server.register("dismiss_workdir_batch", handle_dismiss_workdir_batch)
    server.register("get_workdir_status", handle_get_workdir_status)
    server.register("set_workdir_sync_policy", handle_set_workdir_sync_policy)
    server.register("reload_workdir_ignore", handle_reload_workdir_ignore)
    server.register("create_default_echoignore", handle_create_default_echoignore)


async def serve(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    """Entry point used by __main__.py. Delegates to the singleton RPCServer."""
    server = get_server()
    await server.serve(reader, writer)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _error_response(
    req_id: Any,
    code: int,
    message: str,
    data: Any = None,
) -> dict[str, Any]:
    err: dict[str, Any] = {"code": code, "message": message}
    if data is not None:
        err["data"] = data
    return {"jsonrpc": "2.0", "id": req_id, "error": err}
