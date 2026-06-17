"""boto3 wrapper for AWS Bedrock.

Credential holder
-----------------
``_BedrockCredentialHolder`` is a module-private frozen dataclass that holds
access_key_id, secret_access_key, region, and an optional session_token
in-memory only. A module-level asyncio.Lock serialises concurrent
``set_credentials`` / ``is_configured`` calls.

Credentials are never persisted and never logged (RedactingFilter is an
additional belt-and-suspenders; ``__repr__`` is also redacted).
``is_configured()`` returns bool only - no credential values are ever
returned outside this module.

BedrockClient
-------------
Wraps the ``bedrock-runtime`` Converse API. The boto3 client is constructed
lazily and discarded on re-key. The streaming ``converse_stream`` method runs
the blocking boto3 iterator in a thread, feeding events into an asyncio.Queue
so the event loop is never blocked.

Streaming cancellation safety:
  ``converse_stream`` holds the asyncio.Task returned by
  ``asyncio.create_task(asyncio.to_thread(...))`` and passes a
  ``threading.Event`` (cancel_event) into ``_stream_in_thread``. When the
  async generator is dropped (GeneratorExit) or the caller cancels, the
  finally block sets cancel_event and cancels the Task. The thread's
  retry-sleep loop checks the event between sleeps and breaks early.

Retry policy:
  3 retries with exponential backoff (0.5 s, 1 s, 2 s, with ±10% jitter).
  Only ``ThrottlingException`` and HTTP 5xx trigger retries. Auth errors,
  validation errors, and ``ModelStreamErrorException`` fail fast.
  On final failure: raises ``BedrockUnavailableError``.

Cost recording:
  After every successful Bedrock call, the caller is responsible for recording
  cost via SpendTracker. BedrockClient exposes ``last_usage`` (set after each
  converse_stream / invoke_haiku call) so callers can read input/output tokens
  and pass them to SpendTracker.record_converse_cost().
  The converse_stream generator sets ``self.last_usage`` atomically at
  stream end (from the Bedrock ``metadata`` event).
"""
from __future__ import annotations

import asyncio
import dataclasses
import logging
import random
import re
import threading
import time
from decimal import Decimal
from typing import Any, AsyncIterator, cast

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Model ID constants
# Verified 2026-05-23 against the AWS Bedrock public model catalog.
# Verify again before each production deploy (model IDs may be region-gated).
#
# Claude Sonnet 4.6:
#   In-region ID:         anthropic.claude-sonnet-4-6
#   US geo cross-region:  us.anthropic.claude-sonnet-4-6   <-- DEFAULT
#   EU geo cross-region:  eu.anthropic.claude-sonnet-4-6
#   Global:               global.anthropic.claude-sonnet-4-6
#   Sonnet 4.6 uses a short ID format (no date suffix, no v1:0).
#   Launch date: Feb 17 2026. Model lifecycle: Active. Context: 1M tokens.
#
# Claude Haiku 4.5:
#   In-region ID:         anthropic.claude-haiku-4-5-20251001-v1:0
#   US geo cross-region:  us.anthropic.claude-haiku-4-5-20251001-v1:0  <-- DEFAULT
#   EU geo cross-region:  eu.anthropic.claude-haiku-4-5-20251001-v1:0
#   Launch date: Oct 16 2025. EOL: no sooner than Oct 1 2026.
#
# Titan Embeddings v2:
#   Model ID: amazon.titan-embed-text-v2:0  (no cross-region profile for embeddings)
#   Dimensions: pass {"dimensions": 1536, "normalize": true} in request body.
#
# Fail-explicit policy: if DEFAULT_MAIN_MODEL_ID is unavailable in the user's
# region, surface BRAIN_UNHEALTHY; do not silently fall back. Non-US regions:
# use the appropriate geo prefix (eu., au., jp.) or global. prefix.
# ---------------------------------------------------------------------------

# Main agent model: Claude Sonnet 4.6 (US geo cross-region inference profile).
DEFAULT_MAIN_MODEL_ID = "us.anthropic.claude-sonnet-4-6"

# Reflection / summarisation model: Haiku 4.5.
DEFAULT_REFLECTION_MODEL_ID = "us.anthropic.claude-haiku-4-5-20251001-v1:0"

# Embeddings: Titan Embeddings v2, 1536-dim.
DEFAULT_EMBEDDING_MODEL_ID = "amazon.titan-embed-text-v2:0"
DEFAULT_EMBEDDING_DIMENSIONS = 1536

# ---------------------------------------------------------------------------
# Retry policy constants
# ---------------------------------------------------------------------------

_MAX_RETRIES = 3
_BASE_BACKOFF = 0.5  # seconds
_JITTER_FACTOR = 0.1  # ±10 % of sleep

# Exception class names that are retryable (throttle + 5xx).
_RETRYABLE_EXCEPTION_NAMES = frozenset(
    {
        "ThrottlingException",
        "ServiceUnavailableException",
        "InternalServerException",
        "ModelTimeoutException",
    }
)

# Exception class names that are fail-fast (auth, validation).
# NOTE: ValidationException is NOT in this set - it is handled separately as
# BedrockInvalidRequestError so the agent loop can display a meaningful
# "this is a bug, not a network problem" message and attempt repair.
_FAIL_FAST_EXCEPTION_NAMES = frozenset(
    {
        "UnrecognizedClientException",
        "InvalidSignatureException",
        "AccessDeniedException",
        "ModelNotReadyException",
        "ModelStreamErrorException",
        "ModelErrorException",
    }
)

# Exception class names that indicate a malformed request (our bug, not AWS).
_INVALID_REQUEST_EXCEPTION_NAMES = frozenset(
    {
        "ValidationException",
    }
)

# ---------------------------------------------------------------------------
# Domain exceptions
# ---------------------------------------------------------------------------


class BedrockUnavailableError(Exception):
    """Raised when Bedrock is unreachable after retries, or on a fast-fail error.

    The message is a one-line human-readable summary suitable for display in
    ``ui.show_in_chat``. Examples:

        BedrockUnavailableError("ThrottlingException: retries exhausted (3/3)")
        BedrockUnavailableError("UnrecognizedClientException: invalid credentials")

    The agent loop catches this and emits ``ui.show_in_chat``.
    """


class BedrockInvalidRequestError(Exception):
    """Raised when Bedrock rejects the request as malformed (ValidationException).

    This indicates a bug in our prompt assembly or message structure, NOT a
    network or credential problem. The agent loop catches this separately and
    emits a ``ui.show_in_chat`` message with kind="bedrock_invalid_request" so
    the UI can guide the user to retry (the sanitizer repairs history) rather
    than showing a misleading "Bedrock unreachable" error.

    The message is a one-line summary of the ValidationException.
    """


class BedrockCredentialError(Exception):
    """Raised when Bedrock credentials are missing."""


# ---------------------------------------------------------------------------
# Security helpers
# ---------------------------------------------------------------------------

# Regex that matches AWS access key ID shapes that may appear in botocore
# ClientError messages.  Covers long-term keys (AKIA…) and temporary/STS
# session keys (ASIA…), both followed by exactly 16 upper-case alphanumerics.
# Pattern: (AKIA|ASIA)[A-Z0-9]{16}
_AWS_KEY_RE = re.compile(r"\b(AKIA|ASIA)[A-Z0-9]{16}\b")
_KEY_REDACTED = "AKIA****REDACTED"


def _safe_exc_str(exc: BaseException) -> str:
    """Return a safe one-line summary of *exc* with AWS key IDs scrubbed.

    botocore's ClientError.__str__ can embed the access key ID in some
    auth-error messages. This helper masks any AKIA/ASIA-shaped tokens before
    the string reaches a log or error message.

    Returns: ``"ExcClassName: <scrubbed message>"``
    """
    raw = str(exc)
    scrubbed = _AWS_KEY_RE.sub(_KEY_REDACTED, raw)
    return f"{type(exc).__name__}: {scrubbed}"


# ---------------------------------------------------------------------------
# Credential holder
# ---------------------------------------------------------------------------


@dataclasses.dataclass(frozen=True, slots=True)
class _BedrockCredentialHolder:
    """Immutable snapshot of Bedrock credentials (in-memory only).

    Never logged. __repr__ is redacted so accidental str() conversions
    do not leak secrets. This class is intentionally module-private.
    """

    access_key_id: str
    secret_access_key: str
    region: str
    session_token: str | None

    def __repr__(self) -> str:  # noqa: D105
        return f"<_BedrockCredentialHolder set=True region={self.region!r}>"

    def __str__(self) -> str:  # noqa: D105
        return repr(self)


# Module-level state - never exposed outside this module.
_creds: _BedrockCredentialHolder | None = None
_creds_lock: asyncio.Lock | None = None  # created lazily (event loop may not exist yet)


def _get_lock() -> asyncio.Lock:
    """Return the module-level asyncio.Lock, creating it on first call."""
    global _creds_lock
    if _creds_lock is None:
        _creds_lock = asyncio.Lock()
    return _creds_lock


async def set_credentials(
    access_key_id: str,
    secret_access_key: str,
    region: str,
    session_token: str | None = None,
) -> None:
    """Store Bedrock credentials in-memory. Invalidates any cached boto3 client.

    Thread-safety: protected by asyncio.Lock (all callers run in the event loop).
    Never logs credential values; only the region is logged.
    """
    global _creds
    async with _get_lock():
        _creds = _BedrockCredentialHolder(
            access_key_id=access_key_id,
            secret_access_key=secret_access_key,
            region=region,
            session_token=session_token,
        )
        # Individual BedrockClient instances discard their cached boto3 client
        # when they next call _get_boto3_client() and detect the creds changed.
        logger.info(
            "auth.credentials.updated region=%s bedrock_configured=true", region
        )


async def is_configured() -> bool:
    """Return True iff credentials have been set via set_credentials()."""
    async with _get_lock():
        return _creds is not None


def _get_creds_sync() -> _BedrockCredentialHolder:
    """Return current credentials synchronously. Raises if not set.

    Must only be called from within the event loop or a thread where no
    concurrent modification is possible.
    """
    if _creds is None:
        raise BedrockCredentialError(
            "Bedrock credentials not set. Call set_credentials() first."
        )
    return _creds


# ---------------------------------------------------------------------------
# BedrockClient
# ---------------------------------------------------------------------------


class BedrockClient:
    """Async wrapper around boto3 bedrock-runtime Converse API.

    Usage::

        client = BedrockClient()
        async for event in client.converse_stream(messages, system, tools):
            ...

    The boto3 client is created lazily and cached. It is discarded whenever
    ``set_credentials`` is called again (tracked via a credentials snapshot).

    Attributes:
        last_usage: Dict with ``inputTokens`` / ``outputTokens`` keys from the
                    most recent successful Bedrock call. Set to None before the
                    first call and after an error. Callers read this after
                    iteration ends to record cost via SpendTracker.
    """

    # Sentinel probed by evals/runner.py to detect whether spend-cap enforcement
    # is active. True when the spend pre-flight check is wired.
    SPEND_CAP_ENFORCED: bool = True

    def __init__(self, model_id: str = DEFAULT_MAIN_MODEL_ID) -> None:
        self._model_id = model_id
        # Cache: (creds_snapshot, boto3_client). Invalidated on re-key.
        self._cached_client: tuple[_BedrockCredentialHolder, Any] | None = None
        # Usage tokens from the last Bedrock call (set at stream end).
        self.last_usage: dict[str, int] | None = None

    def _get_boto3_client(self) -> Any:
        """Return a cached boto3 bedrock-runtime client, recreating on re-key.

        Synchronous: must be called from a thread (inside asyncio.to_thread).
        """
        import boto3  # type: ignore[import-untyped]

        current_creds = _get_creds_sync()
        if (
            self._cached_client is not None
            and self._cached_client[0] is current_creds
        ):
            return self._cached_client[1]

        kwargs: dict[str, Any] = {
            "service_name": "bedrock-runtime",
            "region_name": current_creds.region,
            "aws_access_key_id": current_creds.access_key_id,
            "aws_secret_access_key": current_creds.secret_access_key,
        }
        if current_creds.session_token is not None:
            kwargs["aws_session_token"] = current_creds.session_token

        client: Any = boto3.client(**kwargs)  # type: ignore[no-untyped-call]
        self._cached_client = (current_creds, client)
        return client  # type: ignore[return-value]

    async def converse_stream(
        self,
        messages: list[dict[str, Any]],
        system: list[dict[str, Any]] | None = None,
        tools: list[dict[str, Any]] | None = None,
        model_id: str | None = None,
    ) -> AsyncIterator[dict[str, Any]]:
        """Stream events from the Bedrock Converse API.

        The blocking boto3 streaming response is consumed in a thread, events
        are fed into an asyncio.Queue, and this coroutine yields them to the
        caller.  The event loop is never blocked.

        Cancellation safety:
            The asyncio.Task wrapping the thread is held in a local variable.
            A ``threading.Event`` (cancel_event) is passed into the thread.
            When the async iterator is dropped (GeneratorExit) or the caller
            cancels, the finally block sets cancel_event and cancels the Task
            so the thread exits its retry-sleep loop promptly.

        Args:
            messages: Converse-format message list.
            system: Optional system prompt blocks.
            tools: Optional tool spec list (Converse toolSpec format).
            model_id: Override the instance model_id for this call.

        Yields:
            Raw event dicts from the Bedrock ConverseStream event stream.
            e.g. ``{"contentBlockDelta": {...}}``, ``{"messageStop": {...}}``, etc.

        Raises:
            BedrockUnavailableError: on final failure or fail-fast error.
            BedrockCredentialError: if credentials are not set.
        """
        effective_model = model_id or self._model_id
        queue: asyncio.Queue[dict[str, Any] | BaseException] = asyncio.Queue(maxsize=256)
        loop = asyncio.get_running_loop()
        cancel_event = threading.Event()

        def _stream_in_thread() -> None:
            """Run the blocking boto3 stream and enqueue events."""
            last_exc: Exception | None = None
            for attempt in range(_MAX_RETRIES + 1):
                if cancel_event.is_set():
                    logger.debug("Bedrock stream thread: cancel_event set; aborting")
                    return

                try:
                    client = self._get_boto3_client()
                    request: dict[str, Any] = {
                        "modelId": effective_model,
                        "messages": messages,
                    }
                    if system:
                        request["system"] = system
                    if tools:
                        request["toolConfig"] = {"tools": tools}

                    response = client.converse_stream(**request)
                    stream = response.get("stream")
                    if stream is None:
                        raise BedrockUnavailableError(
                            "Bedrock returned no stream in response"
                        )

                    for event in stream:
                        if cancel_event.is_set():
                            logger.debug(
                                "Bedrock stream thread: cancel_event set mid-stream; aborting"
                            )
                            return
                        loop.call_soon_threadsafe(queue.put_nowait, event)

                    # Signal end-of-stream
                    loop.call_soon_threadsafe(queue.put_nowait, StopAsyncIteration())
                    return

                except Exception as exc:  # broad: must distinguish retryable vs fast-fail
                    exc_name = type(exc).__name__
                    last_exc = exc

                    if exc_name in _INVALID_REQUEST_EXCEPTION_NAMES:
                        logger.error(
                            "Bedrock invalid-request error %s on attempt %d/%d "
                            "(malformed message structure - not retrying)",
                            exc_name,
                            attempt + 1,
                            _MAX_RETRIES + 1,
                        )
                        err = BedrockInvalidRequestError(_safe_exc_str(exc))
                        loop.call_soon_threadsafe(queue.put_nowait, err)
                        return

                    if exc_name in _FAIL_FAST_EXCEPTION_NAMES:
                        logger.error(
                            "Bedrock fast-fail error %s on attempt %d/%d",
                            exc_name,
                            attempt + 1,
                            _MAX_RETRIES + 1,
                        )
                        err = BedrockUnavailableError(_safe_exc_str(exc))
                        loop.call_soon_threadsafe(queue.put_nowait, err)
                        return

                    # Check for HTTP 5xx via botocore ClientError
                    is_5xx = _is_5xx_error(exc)
                    is_throttle = exc_name in _RETRYABLE_EXCEPTION_NAMES

                    if not is_throttle and not is_5xx:
                        # Unknown error - fail fast
                        logger.error(
                            "Bedrock unknown error %s on attempt %d/%d: %s",
                            exc_name,
                            attempt + 1,
                            _MAX_RETRIES + 1,
                            _safe_exc_str(exc),
                        )
                        err = BedrockUnavailableError(_safe_exc_str(exc))
                        loop.call_soon_threadsafe(queue.put_nowait, err)
                        return

                    if attempt < _MAX_RETRIES:
                        sleep_s = _BASE_BACKOFF * (2 ** attempt)
                        jitter = sleep_s * _JITTER_FACTOR * (random.random() * 2 - 1)
                        sleep_s = max(0.0, sleep_s + jitter)
                        logger.warning(
                            "Bedrock retryable error %s (attempt %d/%d); "
                            "retrying in %.2fs",
                            exc_name,
                            attempt + 1,
                            _MAX_RETRIES + 1,
                            sleep_s,
                        )
                        # Sleep in small increments so cancel_event is checked
                        # frequently - prevents a long backoff from stalling
                        # shutdown after the consumer has been cancelled.
                        _interruptible_sleep(sleep_s, cancel_event)
                    else:
                        logger.error(
                            "Bedrock retries exhausted after %d attempts: %s",
                            _MAX_RETRIES + 1,
                            exc_name,
                        )

            if cancel_event.is_set():
                logger.debug("Bedrock stream thread: cancel_event set after retries; aborting")
                return

            # All retries exhausted
            assert last_exc is not None  # loop body always sets last_exc before here
            err = BedrockUnavailableError(
                f"{type(last_exc).__name__}: retries exhausted "
                f"({_MAX_RETRIES + 1}/{_MAX_RETRIES + 1})"
            )
            loop.call_soon_threadsafe(queue.put_nowait, err)

        # Hold the Task so we can cancel it on early exit.
        stream_task = asyncio.create_task(
            asyncio.to_thread(_stream_in_thread), name="bedrock-stream-thread"
        )

        # Capture a reference to self so the iterator can set last_usage.
        _self = self

        async def _iter() -> AsyncIterator[dict[str, Any]]:
            try:
                async for event in _queue_to_async_iter(queue):
                    # Capture usage metadata when Bedrock reports it.
                    if "metadata" in event:
                        usage: Any = event.get("metadata", {}).get("usage")
                        if isinstance(usage, dict):
                            _self.last_usage = {
                                "inputTokens": int(usage.get("inputTokens", 0)),
                                "outputTokens": int(usage.get("outputTokens", 0)),
                            }
                    yield event
            finally:
                # Signal the thread to exit its retry/sleep loop.
                cancel_event.set()
                stream_task.cancel()
                try:
                    await stream_task
                except (asyncio.CancelledError, Exception):
                    # CancelledError: normal on cancellation.
                    # Exception: thread raised; already handled via queue.
                    pass

        return _iter()

    async def invoke_haiku(
        self,
        messages: list[dict[str, Any]],
        system: str | None = None,
        max_tokens: int = 1024,
    ) -> str:
        """Non-streaming Haiku 4.5 call for reflection and summarisation.

        Uses the Bedrock Converse API (non-streaming variant). Retries capped
        at 2 - these calls are cheap and fail-fast is preferable.

        Args:
            messages:   Converse-format message list.
            system:     Optional system prompt text.
            max_tokens: Maximum output tokens (default 1024).

        Returns:
            The assistant's text response.

        Raises:
            BedrockUnavailableError: on failure after 2 retries.
            BedrockCredentialError: if credentials are not set.
        """
        return await asyncio.to_thread(
            self._sync_invoke_haiku, messages, system, max_tokens
        )

    def _sync_invoke_haiku(
        self,
        messages: list[dict[str, Any]],
        system: str | None,
        max_tokens: int,
    ) -> str:
        """Synchronous body of invoke_haiku. Runs inside asyncio.to_thread."""
        _HAIKU_MAX_RETRIES = 2
        last_exc: Exception | None = None

        for attempt in range(_HAIKU_MAX_RETRIES + 1):
            try:
                client = self._get_boto3_client()
                request: dict[str, Any] = {
                    "modelId": DEFAULT_REFLECTION_MODEL_ID,
                    "messages": messages,
                    "inferenceConfig": {"maxTokens": max_tokens},
                }
                if system:
                    request["system"] = [{"text": system}]

                response: dict[str, Any] = client.converse(**request)
                # Capture usage tokens for cost recording.
                usage_meta: Any = response.get("usage")
                if isinstance(usage_meta, dict):
                    self.last_usage = {
                        "inputTokens": int(usage_meta.get("inputTokens", 0)),
                        "outputTokens": int(usage_meta.get("outputTokens", 0)),
                    }
                # Converse (non-streaming) returns the full message
                output = response.get("output", {})
                msg = output.get("message", {})
                content_blocks: list[dict[str, Any]] = msg.get("content", [])
                text_parts: list[str] = []
                for block in content_blocks:
                    if isinstance(block, dict) and "text" in block:
                        text_parts.append(str(block["text"]))
                return "".join(text_parts)

            except Exception as exc:  # broad: distinguish retryable vs fast-fail
                exc_name = type(exc).__name__
                last_exc = exc

                if exc_name in _INVALID_REQUEST_EXCEPTION_NAMES:
                    raise BedrockInvalidRequestError(_safe_exc_str(exc)) from exc

                if exc_name in _FAIL_FAST_EXCEPTION_NAMES:
                    raise BedrockUnavailableError(_safe_exc_str(exc)) from exc

                is_5xx = _is_5xx_error(exc)
                is_throttle = exc_name in _RETRYABLE_EXCEPTION_NAMES

                if not is_throttle and not is_5xx:
                    raise BedrockUnavailableError(_safe_exc_str(exc)) from exc

                if attempt < _HAIKU_MAX_RETRIES:
                    sleep_s = _BASE_BACKOFF * (2 ** attempt)
                    jitter = sleep_s * _JITTER_FACTOR * (random.random() * 2 - 1)
                    sleep_s = max(0.0, sleep_s + jitter)
                    logger.warning(
                        "invoke_haiku retryable %s (attempt %d/%d); retrying in %.2fs",
                        exc_name,
                        attempt + 1,
                        _HAIKU_MAX_RETRIES + 1,
                        sleep_s,
                    )
                    time.sleep(sleep_s)

        assert last_exc is not None
        raise BedrockUnavailableError(
            f"{type(last_exc).__name__}: haiku retries exhausted "
            f"({_HAIKU_MAX_RETRIES + 1}/{_HAIKU_MAX_RETRIES + 1})"
        ) from last_exc

    async def invoke_titan_embed(
        self,
        text: str,
        dim: int = 1536,
    ) -> list[float]:
        """Non-streaming Titan Embeddings v2 call.

        Uses ``InvokeModel`` (not Converse; embedding models use InvokeModel).
        Wraps the blocking boto3 call in asyncio.to_thread.

        Prefer ``TitanEmbedder.embed()`` for cached + cap-limited calls.
        This method is a low-level bypass for one-off calls (e.g. from tests).

        Args:
            text: Text to embed.
            dim:  Output dimension (must be 1536).

        Returns:
            List of *dim* normalised floats.

        Raises:
            BedrockUnavailableError: on failure.
            BedrockCredentialError: if credentials are not set.
        """
        return await asyncio.to_thread(self._sync_invoke_titan_embed, text, dim)

    def _sync_invoke_titan_embed(self, text: str, dim: int) -> list[float]:
        """Synchronous body of invoke_titan_embed. Runs inside asyncio.to_thread."""
        import json as _json  # noqa: PLC0415

        client = self._get_boto3_client()
        body = _json.dumps(
            {"inputText": text, "dimensions": dim, "normalize": True}
        )
        try:
            resp = client.invoke_model(
                modelId=DEFAULT_EMBEDDING_MODEL_ID,
                contentType="application/json",
                accept="application/json",
                body=body,
            )
            result: dict[str, Any] = _json.loads(resp["body"].read())
            vec: list[float] = result["embedding"]
            if len(vec) != dim:
                raise BedrockUnavailableError(
                    f"Titan returned {len(vec)}-dim vector; expected {dim}. "
                    "Verify amazon.titan-embed-text-v2:0 supports "
                    "dimensions=1536 in your region."
                )
            return vec
        except BedrockUnavailableError:
            raise
        except Exception as exc:  # broad: wrap as BedrockUnavailableError
            raise BedrockUnavailableError(_safe_exc_str(exc)) from exc

    def invalidate_client(self) -> None:
        """Discard the cached boto3 client.

        The next Bedrock call will create a new client with the updated
        credentials.
        """
        self._cached_client = None

    async def verify_model_availability(self, model_id: str) -> bool:
        """Return True if *model_id* is available in the configured region.

        Sends a minimal Converse request (1-token prompt, max_tokens=1).
        Returns False on ValidationException (model not found or not accessible)
        or BedrockCredentialError (not configured).

        Called by the Models settings pane to verify a model ID before saving
        it. This call consumes a small amount of Bedrock quota; use sparingly.
        """
        if not await is_configured():
            logger.warning(
                "verify_model_availability: credentials not set; returning False"
            )
            return False
        try:
            result = await asyncio.to_thread(
                self._sync_verify_model, model_id
            )
            return result
        except BedrockCredentialError:
            return False
        except Exception as exc:  # unexpected; log and report unavailable
            logger.warning(
                "verify_model_availability model=%s unexpected error: %s",
                model_id,
                _safe_exc_str(exc),
            )
            return False

    def _sync_verify_model(self, model_id: str) -> bool:
        """Synchronous body of verify_model_availability. Runs in a thread."""
        try:
            client = self._get_boto3_client()
            client.converse(
                modelId=model_id,
                messages=[{"role": "user", "content": [{"text": "hi"}]}],
                inferenceConfig={"maxTokens": 1},
            )
            logger.info("verify_model_availability model=%s available=True", model_id)
            return True
        except Exception as exc:
            exc_name = type(exc).__name__
            if (
                exc_name in _FAIL_FAST_EXCEPTION_NAMES
                or exc_name in _INVALID_REQUEST_EXCEPTION_NAMES
            ):
                # ValidationException or AccessDeniedException - model unavailable
                logger.info(
                    "verify_model_availability model=%s available=False reason=%s",
                    model_id,
                    exc_name,
                )
                return False
            # Network / throttle / 5xx → treat as "can't tell"; return False
            logger.warning(
                "verify_model_availability model=%s check_failed reason=%s",
                model_id,
                _safe_exc_str(exc),
            )
            return False

    # ------------------------------------------------------------------
    # Cost-estimate hook
    # ------------------------------------------------------------------

    def estimate_cost(
        self,
        messages: list[dict[str, Any]],
        model_id: str | None = None,
    ) -> Decimal | None:
        """Return a pre-flight cost estimate, or None when spend tracking is inactive.

        When a SpendTracker is wired, callers use SpendTracker.pre_flight_estimate()
        directly in run_turn. This stub is kept for backward compatibility with
        tests that do not wire a SpendTracker.
        """
        return None

    # ------------------------------------------------------------------
    # Token count helper
    # ------------------------------------------------------------------

    def count_tokens(self, messages: list[dict[str, Any]]) -> int:
        """Conservative local token estimate: len(all text) // 4.

        Accurate to ~25% for English text. Bedrock reports exact counts
        server-side via usage fields; this is used for pre-flight budget checks.
        """
        total_chars = 0
        for msg in messages:
            content = msg.get("content", "")
            if isinstance(content, str):
                total_chars += len(content)
            elif isinstance(content, list):
                for block in cast(list[Any], content):
                    if isinstance(block, dict):
                        b = cast(dict[str, Any], block)
                        total_chars += len(str(b.get("text", "")))
                        total_chars += len(str(b.get("toolResult", "")))
                        total_chars += len(str(b.get("toolUse", "")))
        return total_chars // 4


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _interruptible_sleep(duration: float, cancel_event: threading.Event) -> None:
    """Sleep for *duration* seconds, waking early if *cancel_event* is set.

    Polls in 50 ms increments so the thread responds to cancellation promptly
    even during a multi-second backoff sleep.
    """
    _POLL_INTERVAL = 0.05
    elapsed = 0.0
    while elapsed < duration:
        if cancel_event.is_set():
            return
        chunk = min(_POLL_INTERVAL, duration - elapsed)
        time.sleep(chunk)
        elapsed += chunk


async def _queue_to_async_iter(
    queue: asyncio.Queue[dict[str, Any] | BaseException],
) -> AsyncIterator[dict[str, Any]]:
    """Drain *queue* as an async iterator until StopAsyncIteration or an exception."""
    while True:
        item = await queue.get()
        if isinstance(item, StopAsyncIteration):
            return
        if isinstance(item, BedrockInvalidRequestError):
            raise item
        if isinstance(item, BedrockUnavailableError):
            raise item
        if isinstance(item, BaseException):
            raise BedrockUnavailableError(_safe_exc_str(item))
        yield item


def _is_5xx_error(exc: Exception) -> bool:
    """Return True if *exc* is a botocore ClientError with an HTTP 5xx status."""
    try:
        # botocore.exceptions.ClientError has .response["ResponseMetadata"]["HTTPStatusCode"]
        code = int(exc.response["ResponseMetadata"]["HTTPStatusCode"])  # type: ignore[attr-defined]
        return 500 <= code < 600
    except (AttributeError, KeyError, TypeError):
        return False
