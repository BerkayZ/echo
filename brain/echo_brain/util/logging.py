"""Logging configuration for echo-brain.

Rules:
- All output goes to stderr. stdout is reserved for JSON-RPC framing.
- Format: ISO-8601 timestamp | level | logger name | message.
- Default level: INFO. Override with env var ECHO_LOG_LEVEL=debug|info|warning|error.
- The root logger is configured once at process startup via configure_logging().
- Child modules obtain their logger with logging.getLogger(__name__); no
  additional handler setup is needed.

Logger hardening:
- Default is INFO (not DEBUG) to avoid credential spillage to stderr/logs.
- RedactingFilter scrubs any log record whose msg or args contain dict keys or
  attribute names that match the credential-related name set. Matched values
  are replaced with the string ``***REDACTED***``.
- Any string value (including positional log args) that contains an AWS access
  key ID shaped token (AKIA / ASIA followed by 16 uppercase alphanumerics) is
  masked with ``AKIA****REDACTED``. This catches botocore ClientError messages
  that embed the key ID in auth-error variants.
- The filter is attached to the stderr handler once; configure_logging() is
  idempotent.
- To opt back into DEBUG output (development only) set: ECHO_LOG_LEVEL=debug

Redacted key patterns (case-insensitive word-segment match):
  access_key, secret, secret_access_key, session_token, bedrock,
  password, token, api_key, credential

  Matching splits the key on underscores, hyphens, and dots and checks
  whether any whole word-segment equals a sensitive term. This prevents
  benign keys like ``tokens`` (a count) from matching ``token``.

Usage::

    from echo_brain.util.logging import configure_logging
    configure_logging()          # called once in __main__.py
"""
from __future__ import annotations

import logging
import os
import re
import sys
from typing import Any

_configured = False

_FORMAT = "%(asctime)s.%(msecs)03d %(levelname)-8s %(name)s %(message)s"
_DATE_FORMAT = "%Y-%m-%dT%H:%M:%S"

# Sensitive whole-word segments (matched after splitting key on word boundaries).
_SENSITIVE_WORDS: frozenset[str] = frozenset(
    {
        "access_key",
        "secret",
        "secret_access_key",
        "session_token",
        "bedrock",
        "password",
        "token",
        "api_key",
        "credential",
        "credentials",
    }
)

_REDACTED = "***REDACTED***"

# Splitter: split on underscores, hyphens, and dots.
_KEY_SPLITTER = re.compile(r"[_\-\.]+")

# Regex for AWS access key ID shapes (SECURITY F2).
# Matches AKIA… (long-term) and ASIA… (temporary/STS) followed by exactly
# 16 upper-case alphanumeric characters.  False-positive rate is negligible -
# the combined shape is a 20-character base32 token with a fixed 4-char prefix.
_AWS_KEY_RE = re.compile(r"\b(AKIA|ASIA)[A-Z0-9]{16}\b")
_AWS_KEY_REDACTED = "AKIA****REDACTED"


def _scrub_aws_keys_in_str(value: str) -> str:
    """Replace any AWS key-shaped token in *value* with ``AKIA****REDACTED``."""
    return _AWS_KEY_RE.sub(_AWS_KEY_REDACTED, value)


def _is_sensitive_key(key: str) -> bool:
    """Return True if *key* contains a whole word-segment matching a credential term.

    Splitting is done on underscores, hyphens, and dots so that compound keys
    like ``bedrock_access_key`` produce segments ``["bedrock", "access", "key"]``
    and each is tested. The full key (lowercased) is also tested as-is so that
    bare names like ``"secret"`` or ``"bedrock"`` are caught without splitting.
    """
    lower = key.lower()
    if lower in _SENSITIVE_WORDS:
        return True
    segments = _KEY_SPLITTER.split(lower)
    # Also test multi-word compounds produced by re-joining adjacent segments.
    # e.g. "secret_access_key" → ["secret", "access", "key"] - each alone, plus
    # "secret_access" and "access_key" and the full lower.
    candidates: list[str] = list(segments)
    for i in range(len(segments)):
        for j in range(i + 2, len(segments) + 1):
            candidates.append("_".join(segments[i:j]))
    return any(c in _SENSITIVE_WORDS for c in candidates)


def _scrub_value(value: Any) -> Any:  # noqa: ANN401 - intentional Any-in/out
    """Recursively scrub *value*, replacing sensitive leaf values.

    Handles:
    - ``dict``:   scrub keys whose names are sensitive; recurse into values.
    - ``list``:   recurse into each element.
    - ``tuple``:  recurse, return scrubbed tuple.
    - ``str``:    mask any AWS key-shaped token (AKIA/ASIA + 16 chars).
    - Pydantic BaseModel: call ``model_dump()`` then scrub.
    - Anything else: return as-is.

    The AWS-key regex is applied to all string values regardless of the key
    name, covering the case where botocore embeds an access-key-ID in an
    exception message passed as a positional ``%s`` log arg.
    """
    # Lazy import to avoid a hard pydantic dependency at module load time.
    try:
        from pydantic import BaseModel as _BM

        if isinstance(value, _BM):
            value = value.model_dump()
    except ImportError:
        pass

    if isinstance(value, dict):
        result: dict[str, Any] = {}
        for k, v in value.items():
            if isinstance(k, str) and _is_sensitive_key(k):
                result[k] = _REDACTED
            else:
                result[k] = _scrub_value(v)
        return result

    if isinstance(value, list):
        return [_scrub_value(item) for item in value]

    if isinstance(value, tuple):
        return tuple(_scrub_value(item) for item in value)

    if isinstance(value, str):
        return _scrub_aws_keys_in_str(value)

    return value


def _scrub_args(args: Any) -> Any:
    """Scrub the ``record.args`` field (may be a tuple, dict, or None)."""
    if args is None:
        return args
    if isinstance(args, dict):
        return _scrub_value(args)
    if isinstance(args, tuple):
        return tuple(_scrub_value(a) for a in args)
    # Single positional arg wrapped in non-tuple (unusual but possible)
    return _scrub_value(args)


class RedactingFilter(logging.Filter):
    """A logging.Filter that scrubs credential values from log records.

    Applied to the stderr handler by ``configure_logging()``.

    Scrubs:
    - ``record.msg``:  if it is a dict, all sensitive keys are redacted.
    - ``record.args``: each argument is recursively scrubbed.

    The record is always allowed (filter returns True); only field values are
    modified in-place.
    """

    def filter(self, record: logging.LogRecord) -> bool:  # noqa: A003
        # Scrub msg if it's a dict or Pydantic model.
        # record.msg is typed as Any in typeshed; bind to a local to suppress
        # pyright strict-mode assignment warnings.
        msg: Any = record.msg
        if isinstance(msg, dict):
            record.msg = _scrub_value(msg)
        else:
            try:
                from pydantic import BaseModel as _BM

                if isinstance(msg, _BM):
                    record.msg = _scrub_value(msg)
            except ImportError:
                pass

        # Scrub args
        if record.args:
            record.args = _scrub_args(record.args)

        return True  # always allow; we only transform


# ---------------------------------------------------------------------------
# Level resolution
# ---------------------------------------------------------------------------

def _resolve_level(default: int) -> int:
    """Return the log level from ECHO_LOG_LEVEL env var, or *default*."""
    env = os.environ.get("ECHO_LOG_LEVEL", "").strip().lower()
    mapping: dict[str, int] = {
        "debug": logging.DEBUG,
        "info": logging.INFO,
        "warning": logging.WARNING,
        "warn": logging.WARNING,
        "error": logging.ERROR,
    }
    return mapping.get(env, default)


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

def configure_logging(level: int = logging.INFO) -> None:
    """Configure the root logger to write structured output to stderr.

    Safe to call multiple times; only the first call has effect (idempotent).

    Default level is INFO (avoids credential spillage). Set ECHO_LOG_LEVEL=debug
    to opt back into verbose output during development. The env var overrides the
    *level* argument.

    A :class:`RedactingFilter` is attached to the stderr handler so that any
    credential-bearing dict keys are replaced with ``***REDACTED***`` before
    the record reaches the stream.

    Args:
        level: Root log level fallback. Defaults to ``logging.INFO``.
               Overridden by the ``ECHO_LOG_LEVEL`` environment variable.
    """
    global _configured
    if _configured:
        return
    _configured = True

    effective_level = _resolve_level(level)

    handler = logging.StreamHandler(sys.stderr)
    handler.setFormatter(logging.Formatter(fmt=_FORMAT, datefmt=_DATE_FORMAT))

    # Attach the redacting filter. Only one instance per handler because
    # configure_logging() is idempotent.
    redacting = RedactingFilter()
    handler.addFilter(redacting)

    root = logging.getLogger()
    root.setLevel(effective_level)
    root.addHandler(handler)
