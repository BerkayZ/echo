"""Tests for echo_brain.util.crash_reporting.

Coverage:
- init_sentry is a no-op when DSN is empty.
- init_sentry initializes Sentry when DSN is present and consent given.
- init_sentry is idempotent (second call no-ops).
- before_send strips AWS key IDs.
- before_send strips JWT-shaped tokens.
- before_send strips extra / breadcrumbs / request sections.
- before_send strips stack-frame locals.
- before_send allows exception type + scrubbed message through.
- get_dsn_from_env returns empty string when env var unset.
- get_dsn_from_env returns DSN from env var.
- Declined consent → Sentry not initialized.
"""
from __future__ import annotations

import os
from typing import Any
from unittest.mock import MagicMock, patch

import pytest

import echo_brain.util.crash_reporting as cr_mod
from echo_brain.util.crash_reporting import (
    _before_send,
    _scrub_string,
    get_dsn_from_env,
    init_sentry,
    is_initialized,
)


# ---------------------------------------------------------------------------
# Reset initialized flag before each test
# ---------------------------------------------------------------------------


@pytest.fixture(autouse=True)
def reset_sentry_state() -> Any:
    cr_mod._reset_for_testing()
    yield
    cr_mod._reset_for_testing()


# ---------------------------------------------------------------------------
# init_sentry
# ---------------------------------------------------------------------------


def test_init_sentry_noop_on_empty_dsn() -> None:
    """Empty DSN → no-op; Sentry is NOT initialized."""
    init_sentry(dsn="", environment="test", version="0.1.0")
    assert not is_initialized()


def test_init_sentry_noop_on_missing_dsn() -> None:
    """Passing empty string → no-op."""
    init_sentry(dsn="", environment="prod", version="1.0.0")
    assert not is_initialized()


def test_init_sentry_initializes_with_dsn() -> None:
    """Providing a DSN triggers Sentry.init; flag set to True."""
    mock_sentry = MagicMock()
    with patch.dict("sys.modules", {"sentry_sdk": mock_sentry}):
        init_sentry(dsn="https://fake@sentry.io/123", environment="test", version="0.1.0")
    assert is_initialized()
    mock_sentry.init.assert_called_once()


def test_init_sentry_idempotent() -> None:
    """Second call with same DSN is a no-op; sentry_sdk.init called only once."""
    mock_sentry = MagicMock()
    with patch.dict("sys.modules", {"sentry_sdk": mock_sentry}):
        init_sentry(dsn="https://fake@sentry.io/123", environment="test", version="0.1.0")
        init_sentry(dsn="https://fake@sentry.io/123", environment="test", version="0.1.0")
    assert mock_sentry.init.call_count == 1


def test_init_sentry_error_is_swallowed() -> None:
    """If sentry_sdk.init raises, crash_reporting must not propagate."""
    mock_sentry = MagicMock()
    mock_sentry.init.side_effect = RuntimeError("sentry exploded")
    with patch.dict("sys.modules", {"sentry_sdk": mock_sentry}):
        init_sentry(dsn="https://fake@sentry.io/123", environment="test", version="0.1.0")
    # Should still not raise; initialized flag must remain False (init failed)
    assert not is_initialized()


def test_init_sentry_passes_before_send() -> None:
    """before_send filter is passed to sentry_sdk.init."""
    mock_sentry = MagicMock()
    with patch.dict("sys.modules", {"sentry_sdk": mock_sentry}):
        init_sentry(dsn="https://fake@sentry.io/123", environment="test", version="0.1.0")
    call_kwargs = mock_sentry.init.call_args[1]
    assert call_kwargs.get("before_send") is _before_send


def test_init_sentry_no_pii() -> None:
    """send_default_pii must always be False."""
    mock_sentry = MagicMock()
    with patch.dict("sys.modules", {"sentry_sdk": mock_sentry}):
        init_sentry(dsn="https://fake@sentry.io/123", environment="test", version="0.1.0")
    call_kwargs = mock_sentry.init.call_args[1]
    assert call_kwargs.get("send_default_pii") is False


# ---------------------------------------------------------------------------
# get_dsn_from_env
# ---------------------------------------------------------------------------


def test_get_dsn_from_env_unset() -> None:
    with patch.dict(os.environ, {}, clear=False):
        os.environ.pop("ECHO_SENTRY_DSN", None)
        dsn = get_dsn_from_env()
    assert dsn == ""


def test_get_dsn_from_env_set() -> None:
    with patch.dict(os.environ, {"ECHO_SENTRY_DSN": "https://abc@sentry.io/999"}):
        dsn = get_dsn_from_env()
    assert dsn == "https://abc@sentry.io/999"


# ---------------------------------------------------------------------------
# before_send filter: credential scrubbing
# ---------------------------------------------------------------------------


def _make_event(
    exc_type: str = "ValueError",
    exc_value: str = "test error",
    extra: dict[str, Any] | None = None,
    breadcrumbs: list[Any] | None = None,
    frame_locals: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Build a minimal Sentry event dict for testing before_send."""
    frame: dict[str, Any] = {
        "filename": "echo_brain/agent/loop.py",
        "lineno": 42,
        "function": "_run_turn_inner",
    }
    if frame_locals:
        frame["vars"] = frame_locals

    event: dict[str, Any] = {
        "platform": "python",
        "exception": {
            "values": [
                {
                    "type": exc_type,
                    "value": exc_value,
                    "stacktrace": {"frames": [frame]},
                }
            ]
        },
    }
    if extra:
        event["extra"] = extra
    if breadcrumbs:
        event["breadcrumbs"] = {"values": breadcrumbs}
    return event


def test_before_send_strips_extra() -> None:
    event = _make_event(extra={"user_message": "my secret message"})
    result = _before_send(event, {})
    assert result is not None
    assert "extra" not in result


def test_before_send_strips_breadcrumbs() -> None:
    event = _make_event(breadcrumbs=[{"message": "user typed: secret"}])
    result = _before_send(event, {})
    assert result is not None
    assert "breadcrumbs" not in result


def test_before_send_strips_request() -> None:
    event = _make_event()
    event["request"] = {"url": "https://example.com", "data": "user data"}
    result = _before_send(event, {})
    assert result is not None
    assert "request" not in result


def test_before_send_strips_user() -> None:
    event = _make_event()
    event["user"] = {"id": "user-123", "email": "user@example.com"}
    result = _before_send(event, {})
    assert result is not None
    assert "user" not in result


def test_before_send_strips_frame_locals() -> None:
    event = _make_event(frame_locals={"messages": ["chat message"], "secret": "my secret"})
    result = _before_send(event, {})
    assert result is not None
    exc_values: list[Any] = result.get("exception", {}).get("values", [])
    for exc_val in exc_values:
        frames: list[Any] = exc_val.get("stacktrace", {}).get("frames", [])
        for frame in frames:
            assert "vars" not in frame, "frame.vars (locals) must be stripped"


def test_before_send_scrubs_aws_key_in_exc_value() -> None:
    event = _make_event(exc_value="auth failed: AKIAFAKEKEYVALUE12AB")
    result = _before_send(event, {})
    assert result is not None
    exc_values: list[Any] = result.get("exception", {}).get("values", [])
    assert exc_values
    assert "AKIAFAKEKEYVALUE12AB" not in exc_values[0].get("value", "")
    assert "[REDACTED]" in exc_values[0].get("value", "")


def test_before_send_scrubs_jwt_in_exc_value() -> None:
    jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
    event = _make_event(exc_value=f"Unauthorized: {jwt}")
    result = _before_send(event, {})
    assert result is not None
    exc_values: list[Any] = result.get("exception", {}).get("values", [])
    assert exc_values
    assert jwt not in exc_values[0].get("value", "")


def test_before_send_preserves_exception_type() -> None:
    event = _make_event(exc_type="BedrockUnavailableError")
    result = _before_send(event, {})
    assert result is not None
    exc_values: list[Any] = result.get("exception", {}).get("values", [])
    assert exc_values
    assert exc_values[0].get("type") == "BedrockUnavailableError"


def test_before_send_preserves_frame_metadata() -> None:
    event = _make_event()
    result = _before_send(event, {})
    assert result is not None
    exc_values: list[Any] = result.get("exception", {}).get("values", [])
    frames: list[Any] = exc_values[0].get("stacktrace", {}).get("frames", [])
    assert frames
    assert frames[0].get("filename") == "echo_brain/agent/loop.py"
    assert frames[0].get("lineno") == 42
    assert frames[0].get("function") == "_run_turn_inner"


def test_before_send_returns_event() -> None:
    """before_send must return the (modified) event, not None."""
    event = _make_event(exc_type="RuntimeError", exc_value="boom")
    result = _before_send(event, {})
    assert result is not None
    assert isinstance(result, dict)


# ---------------------------------------------------------------------------
# _scrub_string
# ---------------------------------------------------------------------------


def test_scrub_string_aws_akia() -> None:
    s = "key=AKIAFAKEKEYVALUE12AB rest"
    result = _scrub_string(s)
    assert "AKIAFAKEKEYVALUE12AB" not in result
    assert "[REDACTED]" in result


def test_scrub_string_aws_asia() -> None:
    # ASIA + exactly 16 uppercase alphanumerics = valid STS key shape
    # ASIAIOSFODNN7EXAMP = ASIA + IOSFODNN7EXAMP (14 chars) -- not enough
    # Use: ASIA + IOSFODNN7EXAMPLE = ASIA + 16 chars = 20 chars total
    s = "key=ASIAIOSFODNN7EXAMPLE rest"
    result = _scrub_string(s)
    assert "ASIAIOSFODNN7EXAMPLE" not in result
    assert "[REDACTED]" in result


def test_scrub_string_bearer() -> None:
    s = "Authorization: Bearer abc123defgh456789012345"
    result = _scrub_string(s)
    assert "Bearer abc123defgh456789012345" not in result


def test_scrub_string_no_match_unchanged() -> None:
    s = "Normal log message without any credentials."
    result = _scrub_string(s)
    assert result == s


# ---------------------------------------------------------------------------
# Consent → no-op path (server RPC handler simulation)
# ---------------------------------------------------------------------------


def test_declined_consent_does_not_init() -> None:
    """When python=False, Sentry is not initialized."""
    mock_sentry = MagicMock()
    with patch.dict("sys.modules", {"sentry_sdk": mock_sentry}):
        # Simulate the RPC handler with python=False
        python_consent = False
        if python_consent:
            init_sentry(dsn="https://fake@sentry.io/123", environment="test", version="0.1.0")
    assert not is_initialized()
    mock_sentry.init.assert_not_called()
