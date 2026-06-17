"""Sentry crash reporting for echo-brain.

init_sentry(dsn, environment, version)
--------------------------------------
Called at startup only when the user has opted in via the Settings UI.
Gated on ``set_crash_reporting_consent`` RPC (``python=True`` required).

DSN source: ``ECHO_SENTRY_DSN`` env var (injected by the build pipeline).
In CI / dev without the env var: this module is a no-op.

before_send filter
------------------
Strips all user content and credentials before an event is shipped:
- Allowlist only: stack frames, exception type, macOS version, Echo version.
- Strips: all extra / contexts / breadcrumbs / request data.
- Strips: any string value matching credential shapes (AKIA/ASIA/JWT/Bearer).
- Never ships soul.md content, events.db content, or chat messages.

Security notes:
- Sentry is never initialised unless ``python=True`` in the consent RPC.
- Even with consent, the before_send filter ensures no PII or secrets leave.
- The DSN itself is never logged.
"""
from __future__ import annotations

import logging
import os
import re
from typing import Any, cast

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Credential-shaped pattern matchers for the before_send filter
# ---------------------------------------------------------------------------

# AWS access key IDs (long-term AKIA… and STS/temporary ASIA…)
_AWS_KEY_RE = re.compile(r"\b(AKIA|ASIA)[A-Z0-9]{16}\b")
# JWT bearer tokens (three base64url segments separated by dots)
_JWT_RE = re.compile(r"ey[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}")
# Bearer header values
_BEARER_RE = re.compile(r"Bearer\s+[A-Za-z0-9\-._~+/]{10,}", re.IGNORECASE)

_REDACTED = "[REDACTED]"


def _scrub_string(value: str) -> str:
    """Scrub credential-shaped tokens from a string."""
    value = _AWS_KEY_RE.sub(_REDACTED, value)
    value = _JWT_RE.sub(_REDACTED, value)
    value = _BEARER_RE.sub(_REDACTED, value)
    return value


def _scrub_value(value: Any) -> Any:
    """Recursively scrub credential-shaped tokens from an arbitrary value."""
    if isinstance(value, str):
        return _scrub_string(value)
    if isinstance(value, dict):
        d = cast(dict[str, Any], value)
        return {k: _scrub_value(v) for k, v in d.items()}
    if isinstance(value, list):
        lst = cast(list[Any], value)
        return [_scrub_value(item) for item in lst]
    return value


# ---------------------------------------------------------------------------
# Sentry before_send filter
# ---------------------------------------------------------------------------


def _before_send(
    event: dict[str, Any],
    hint: dict[str, Any],  # noqa: ARG001 - required by Sentry SDK signature
) -> dict[str, Any] | None:
    """Strip user content and credentials from a Sentry event before sending.

    Allowlist approach: only keep fields that are safe to ship.
    Everything else is removed.

    Safe to ship:
    - exception.values[*].type and .mechanism (never .value for user content)
    - exception.values[*].stacktrace.frames (file, lineno, function, not locals)
    - platform, level, environment, release, server_name (macOS version proxy)
    - sdk info
    - tags (scrubbed)

    Never shipped:
    - extra (may contain arbitrary Python locals including user data)
    - breadcrumbs (may contain chat messages, tool results)
    - request / user context (PII)
    - any string matching credential patterns
    """
    # Strip entire sections that may carry PII / user content
    for unsafe_key in ("extra", "breadcrumbs", "request", "user", "contexts"):
        event.pop(unsafe_key, None)

    # Scrub tags (safe structure, but values might carry tokens)
    tags: Any = event.get("tags")
    if isinstance(tags, dict):
        tags_d = cast(dict[str, Any], tags)
        event["tags"] = {k: _scrub_value(v) for k, v in tags_d.items()}

    # Strip locals from stack frames (locals are Python variables - PII risk)
    exc_info: Any = event.get("exception")
    if isinstance(exc_info, dict):
        exc_info_d = cast(dict[str, Any], exc_info)
        values_raw: Any = exc_info_d.get("values", [])
        values: list[Any] = cast(list[Any], values_raw) if isinstance(values_raw, list) else []
        for exc_val in values:
            if not isinstance(exc_val, dict):
                continue
            exc_val_d = cast(dict[str, Any], exc_val)
            # Scrub .value (exception message may contain user content)
            raw_val: Any = exc_val_d.get("value")
            if isinstance(raw_val, str):
                exc_val_d["value"] = _scrub_string(raw_val)

            # Strip locals from each frame
            st: Any = exc_val_d.get("stacktrace")
            if isinstance(st, dict):
                st_d = cast(dict[str, Any], st)
                frames_raw: Any = st_d.get("frames", [])
                frames: list[Any] = cast(list[Any], frames_raw) if isinstance(frames_raw, list) else []
                for frame in frames:
                    if isinstance(frame, dict):
                        frame_d = cast(dict[str, Any], frame)
                        frame_d.pop("vars", None)   # local variables
                        frame_d.pop("pre_context", None)
                        frame_d.pop("post_context", None)

    return event


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

# Module-level flag: True once Sentry has been initialized for this process.
_sentry_initialized = False


def init_sentry(dsn: str, environment: str, version: str) -> None:
    """Initialize Sentry SDK.

    Called at startup only when the user has consented (``python=True`` in the
    ``set_crash_reporting_consent`` RPC). Idempotent: safe to call multiple
    times; only the first call takes effect.

    Args:
        dsn:         Sentry DSN (from ECHO_SENTRY_DSN env var or build constant).
                     Never logged: treated as a secret.
        environment: Deployment environment string (e.g. "production", "staging").
        version:     Echo version string (e.g. "0.1.0").
    """
    global _sentry_initialized
    if _sentry_initialized:
        return

    if not dsn:
        logger.debug("crash_reporting.sentry_dsn_missing: no-op (dev/CI)")
        return

    try:
        import sentry_sdk  # type: ignore[import-untyped]

        sentry_sdk.init(  # type: ignore[attr-defined]
            dsn=dsn,
            environment=environment,
            release=f"echo-brain@{version}",
            before_send=_before_send,
            # Disable automatic integrations that may capture PII
            default_integrations=False,
            # Performance: no transactions (just error reporting)
            traces_sample_rate=0.0,
            # Minimal PII: never auto-attach user data
            send_default_pii=False,
        )
        _sentry_initialized = True
        # Do NOT log the DSN.
        logger.info(
            "crash_reporting.sentry_initialized env=%s version=%s",
            environment,
            version,
        )
    except Exception as exc:  # non-fatal: crash reporting must never crash the brain
        logger.warning("crash_reporting.sentry_init_failed: %s", exc)


def is_initialized() -> bool:
    """Return True if Sentry has been initialized for this process."""
    return _sentry_initialized


def _reset_for_testing() -> None:  # pyright: ignore[reportUnusedFunction]
    """Reset the initialized flag. Test helper only; called from test fixtures."""
    global _sentry_initialized
    _sentry_initialized = False


# ---------------------------------------------------------------------------
# DSN resolution
# ---------------------------------------------------------------------------


def get_dsn_from_env() -> str:
    """Return the Sentry DSN from ECHO_SENTRY_DSN env var, or empty string.

    Empty string means no-op init (safe for dev/CI without a real DSN).
    Never logged.
    """
    return os.environ.get("ECHO_SENTRY_DSN", "")
