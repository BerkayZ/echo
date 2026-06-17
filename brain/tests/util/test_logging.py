"""Tests for echo_brain.util.logging.

Coverage:
- Default level is INFO (not DEBUG).
- ECHO_LOG_LEVEL=debug env var overrides to DEBUG.
- RedactingFilter scrubs dict params containing bedrock/credential keys.
- RedactingFilter scrubs Pydantic model with credential fields.
- Idempotent: attaching the filter twice yields only one instance.
- configure_logging is idempotent (second call is a no-op).
- Non-credential dicts pass through unchanged.
- Property test: any dict whose key matches the sensitive-key pattern has its
  value replaced with ***REDACTED*** regardless of nesting depth.
"""
from __future__ import annotations

import logging
import os
from typing import Any

import pytest
from pydantic import BaseModel

# We import the module objects we need directly; we do NOT call
# configure_logging() in tests (it mutates global state); instead we
# test the components in isolation.
from echo_brain.util.logging import (
    RedactingFilter,
    _is_sensitive_key,
    _resolve_level,
    _scrub_value,
    _REDACTED,
)


# ---------------------------------------------------------------------------
# _is_sensitive_key
# ---------------------------------------------------------------------------

@pytest.mark.parametrize(
    "key",
    [
        "access_key",
        "ACCESS_KEY",
        "aws_access_key_id",
        "secret",
        "SECRET",
        "secret_access_key",
        "session_token",
        "SESSION_TOKEN",
        "bedrock",
        "bedrock_region",
        "BEDROCK_ACCESS_KEY",
        "password",
        "PASSWORD",
        "my_password_field",
        "token",
        "TOKEN",
        "refresh_token",
        "api_key",
        "API_KEY",
        "my_api_key",
        "credential",
        "CREDENTIAL",
        "credentials",
    ],
)
def test_sensitive_key_detected(key: str) -> None:
    assert _is_sensitive_key(key), f"Expected {key!r} to be sensitive"


@pytest.mark.parametrize(
    "key",
    [
        "username",
        "model_id",
        "region",
        "content",
        "role",
        "message",
        "timestamp",
        "request_id",
    ],
)
def test_non_sensitive_key_not_detected(key: str) -> None:
    assert not _is_sensitive_key(key), f"Expected {key!r} to be non-sensitive"


# ---------------------------------------------------------------------------
# _scrub_value - flat dict
# ---------------------------------------------------------------------------

def test_scrub_flat_dict_redacts_sensitive_keys() -> None:
    d: dict[str, Any] = {
        "model_id": "claude-3",
        "bedrock_access_key": "AKIAIOSFODNN7EXAMPLE",
        "region": "us-east-1",
        "secret": "s3cr3t",
    }
    result = _scrub_value(d)
    assert result["model_id"] == "claude-3"
    assert result["region"] == "us-east-1"
    assert result["bedrock_access_key"] == _REDACTED
    assert result["secret"] == _REDACTED


def test_scrub_non_credential_dict_unchanged() -> None:
    # "tokens" (a count) must NOT be redacted; only exact sensitive segments match.
    d: dict[str, Any] = {"model": "claude", "tokens": 100, "region": "us-east-1"}
    result = _scrub_value(d)
    assert result == d


def test_scrub_non_credential_includes_tokens_count() -> None:
    """tokens (plural, count field) is NOT a sensitive key under word-segment matching."""
    from echo_brain.util.logging import _is_sensitive_key

    assert not _is_sensitive_key("tokens"), (
        "'tokens' must not be redacted; it is a count field, not a credential key"
    )
    assert _is_sensitive_key("token"), "'token' must be redacted"
    assert _is_sensitive_key("session_token"), "'session_token' must be redacted"


# ---------------------------------------------------------------------------
# _scrub_value - nested dicts
# ---------------------------------------------------------------------------

def test_scrub_nested_dict() -> None:
    d: dict[str, Any] = {
        "config": {
            "bedrock": {
                "access_key": "AKI...",
                "region": "us-east-1",
            },
            "safe_key": "safe_val",
        },
        "other": "value",
    }
    result = _scrub_value(d)
    assert result["config"]["bedrock"] == _REDACTED  # "bedrock" is sensitive
    assert result["config"]["safe_key"] == "safe_val"
    assert result["other"] == "value"


def test_scrub_deep_nesting() -> None:
    d: dict[str, Any] = {
        "level1": {
            "level2": {
                "level3": {
                    "secret_access_key": "top-secret",
                    "safe": "ok",
                }
            }
        }
    }
    result = _scrub_value(d)
    assert result["level1"]["level2"]["level3"]["secret_access_key"] == _REDACTED
    assert result["level1"]["level2"]["level3"]["safe"] == "ok"


# ---------------------------------------------------------------------------
# _scrub_value - lists and tuples
# ---------------------------------------------------------------------------

def test_scrub_list_of_dicts() -> None:
    lst = [
        {"token": "abc", "ok": 1},
        {"safe": "x"},
    ]
    result = _scrub_value(lst)
    assert isinstance(result, list)
    assert result[0]["token"] == _REDACTED
    assert result[0]["ok"] == 1
    assert result[1]["safe"] == "x"


def test_scrub_tuple_of_dicts() -> None:
    t = ({"password": "pw"}, {"safe": "v"})
    result = _scrub_value(t)
    assert isinstance(result, tuple)
    assert result[0]["password"] == _REDACTED
    assert result[1]["safe"] == "v"


# ---------------------------------------------------------------------------
# _scrub_value - Pydantic models
# ---------------------------------------------------------------------------

class _CredModel(BaseModel):
    bedrock_access_key: str
    region: str
    session_token: str


def test_scrub_pydantic_model_redacts_credential_fields() -> None:
    m = _CredModel(
        bedrock_access_key="AKIAIOSFODNN7EXAMPLE",
        region="us-east-1",
        session_token="FQoGZXIvYXdz...",
    )
    result = _scrub_value(m)
    assert isinstance(result, dict)
    assert result["bedrock_access_key"] == _REDACTED
    assert result["session_token"] == _REDACTED
    assert result["region"] == "us-east-1"


# ---------------------------------------------------------------------------
# RedactingFilter - integration via a real LogRecord
# ---------------------------------------------------------------------------

def _make_record(
    msg: Any,
    args: Any = None,
    level: int = logging.INFO,
) -> logging.LogRecord:
    record = logging.LogRecord(
        name="test",
        level=level,
        pathname="",
        lineno=0,
        msg=msg,
        args=args,
        exc_info=None,
    )
    return record


def test_filter_scrubs_dict_in_args() -> None:
    """logger.info('params=%s', params) where params contains bedrock_access_key.

    Note: Python's LogRecord unwraps a single-element tuple whose element is a
    dict, so record.args becomes the dict directly (not a tuple).
    """
    filt = RedactingFilter()
    params: dict[str, Any] = {
        "bedrock_access_key": "AKIAIOSFODNN7EXAMPLE",
        "region": "us-east-1",
    }
    record = _make_record("got params=%s", args=(params,))
    filt.filter(record)
    # After LogRecord construction, args is the dict itself (Python unwraps
    # single-element tuples containing dicts).
    scrubbed = record.args
    assert isinstance(scrubbed, dict)
    assert scrubbed["bedrock_access_key"] == _REDACTED
    assert scrubbed["region"] == "us-east-1"


def test_filter_scrubs_dict_msg() -> None:
    filt = RedactingFilter()
    msg: dict[str, Any] = {"token": "abc123", "user": "alice"}
    record = _make_record(msg)
    filt.filter(record)
    assert isinstance(record.msg, dict)
    assert record.msg["token"] == _REDACTED
    assert record.msg["user"] == "alice"


def test_filter_scrubs_pydantic_model_in_args() -> None:
    filt = RedactingFilter()
    m = _CredModel(
        bedrock_access_key="AKI...",
        region="us-east-1",
        session_token="sess...",
    )
    record = _make_record("model=%s", args=(m,))
    filt.filter(record)
    assert isinstance(record.args, tuple)
    scrubbed = record.args[0]
    assert isinstance(scrubbed, dict)
    assert scrubbed["bedrock_access_key"] == _REDACTED


def test_filter_passes_non_credential_dict_unchanged() -> None:
    """Non-credential dict passed as single arg remains unchanged.

    Python's LogRecord unwraps single-element tuples whose element is a dict,
    so record.args is the dict itself after construction.
    """
    filt = RedactingFilter()
    d: dict[str, Any] = {"model": "claude", "region": "us-east-1"}
    record = _make_record("info=%s", args=(d,))
    filt.filter(record)
    # record.args is the dict directly (Python LogRecord unwrapping)
    assert record.args == d


def test_filter_always_returns_true() -> None:
    filt = RedactingFilter()
    record = _make_record("safe string message")
    result = filt.filter(record)
    assert result is True


# ---------------------------------------------------------------------------
# Default level: INFO
# ---------------------------------------------------------------------------

def test_resolve_level_default_is_info(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("ECHO_LOG_LEVEL", raising=False)
    assert _resolve_level(logging.INFO) == logging.INFO


def test_resolve_level_env_debug(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("ECHO_LOG_LEVEL", "debug")
    assert _resolve_level(logging.INFO) == logging.DEBUG


def test_resolve_level_env_warning(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("ECHO_LOG_LEVEL", "warning")
    assert _resolve_level(logging.INFO) == logging.WARNING


def test_resolve_level_env_error(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("ECHO_LOG_LEVEL", "error")
    assert _resolve_level(logging.INFO) == logging.ERROR


def test_resolve_level_env_case_insensitive(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("ECHO_LOG_LEVEL", "DEBUG")
    assert _resolve_level(logging.INFO) == logging.DEBUG


def test_resolve_level_env_unknown_falls_back_to_default(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("ECHO_LOG_LEVEL", "verbose")
    assert _resolve_level(logging.INFO) == logging.INFO


# ---------------------------------------------------------------------------
# configure_logging idempotency
# ---------------------------------------------------------------------------

def test_configure_logging_idempotent() -> None:
    """configure_logging() must not add a second handler on repeated calls."""
    import echo_brain.util.logging as log_mod

    # Reset global state so we can call configure_logging in isolation.
    original = log_mod._configured
    log_mod._configured = False

    root = logging.getLogger()
    before_count = len(root.handlers)

    try:
        log_mod.configure_logging()
        after_first = len(root.handlers)
        log_mod.configure_logging()  # second call
        after_second = len(root.handlers)
        assert after_second == after_first, (
            "Second configure_logging() call added extra handlers"
        )
    finally:
        # Restore state and remove the handlers we added
        added = len(root.handlers) - before_count
        for _ in range(added):
            root.handlers.pop()
        log_mod._configured = original


def test_redacting_filter_attached_to_handler() -> None:
    """The stderr handler installed by configure_logging must carry a RedactingFilter."""
    import echo_brain.util.logging as log_mod

    original = log_mod._configured
    log_mod._configured = False

    root = logging.getLogger()
    before = list(root.handlers)

    try:
        log_mod.configure_logging()
        new_handlers = [h for h in root.handlers if h not in before]
        assert new_handlers, "configure_logging() must add at least one handler"
        handler = new_handlers[0]
        assert any(
            isinstance(f, RedactingFilter) for f in handler.filters
        ), "RedactingFilter must be attached to the handler"
    finally:
        for h in root.handlers[:]:
            if h not in before:
                root.handlers.remove(h)
        log_mod._configured = original


# ---------------------------------------------------------------------------
# Property test: scrub any dict with sensitive key at any nesting depth
# ---------------------------------------------------------------------------

@pytest.mark.parametrize(
    "key",
    [
        "access_key",
        "secret",
        "session_token",
        "bedrock",
        "password",
        "token",
        "api_key",
        "credential",
    ],
)
def test_property_sensitive_key_always_redacted_at_depth_0(key: str) -> None:
    d: dict[str, Any] = {key: "some-secret-value", "safe": "unchanged"}
    result = _scrub_value(d)
    assert result[key] == _REDACTED
    assert result["safe"] == "unchanged"


@pytest.mark.parametrize(
    "key",
    [
        "access_key",
        "secret",
        "password",
        "token",
    ],
)
def test_property_sensitive_key_always_redacted_at_depth_2(key: str) -> None:
    d: dict[str, Any] = {"outer": {"middle": {key: "secret", "safe": "x"}}}
    result = _scrub_value(d)
    assert result["outer"]["middle"][key] == _REDACTED
    assert result["outer"]["middle"]["safe"] == "x"


# ---------------------------------------------------------------------------
# SetCredentialsParams repr safety
# ---------------------------------------------------------------------------

def test_set_credentials_params_repr_is_redacted() -> None:
    from echo_brain.rpc.schema import SetCredentialsParams

    p = SetCredentialsParams(
        bedrock={"access_key_id": "AKI...", "secret_access_key": "secret..."}
    )
    assert "AKI" not in repr(p)
    assert "secret" not in repr(p).lower() or "redacted" in repr(p).lower()
    assert "<redacted>" in repr(p)


def test_set_credentials_params_str_is_redacted() -> None:
    from echo_brain.rpc.schema import SetCredentialsParams

    p = SetCredentialsParams(bedrock={"secret_access_key": "supersecret"})
    assert "supersecret" not in str(p)
    assert "<redacted>" in str(p)


# ---------------------------------------------------------------------------
# AWS key ID scrubbing in string values
# ---------------------------------------------------------------------------

def test_scrub_akia_key_in_string_value() -> None:
    """_scrub_value must mask AKIA… tokens inside bare string values."""
    from echo_brain.util.logging import _scrub_value, _AWS_KEY_REDACTED

    result = _scrub_value("error: AKIAFAKEKEYVALUE12AB is invalid")
    assert "AKIAFAKEKEYVALUE12AB" not in result
    assert _AWS_KEY_REDACTED in result


def test_scrub_asia_key_in_string_value() -> None:
    """_scrub_value must mask ASIA… (STS/temporary) tokens inside bare string values."""
    # ASIA + exactly 16 uppercase alphanumerics = valid STS key shape (20 chars total)
    from echo_brain.util.logging import _scrub_value, _AWS_KEY_REDACTED

    result = _scrub_value("token ASIAIOSFODNN7EXAMPLE expired")
    assert "ASIAIOSFODNN7EXAMPLE" not in result
    assert _AWS_KEY_REDACTED in result


def test_scrub_akia_in_nested_dict_value() -> None:
    """_scrub_value must mask AKIA tokens embedded in dict string values."""
    from echo_brain.util.logging import _scrub_value, _AWS_KEY_REDACTED

    d: dict[str, Any] = {
        "message": "auth failed for key AKIAFAKEKEYVALUE12AB",
        "region": "us-east-1",
    }
    result = _scrub_value(d)
    assert "AKIAFAKEKEYVALUE12AB" not in result["message"]
    assert _AWS_KEY_REDACTED in result["message"]
    assert result["region"] == "us-east-1"


def test_redacting_filter_scrubs_akia_in_positional_arg(caplog: pytest.LogCaptureFixture) -> None:
    """RedactingFilter must scrub AKIA tokens passed as positional log args.

    This covers the case: logger.info("debug: %s", "AKIAFAKEKEYVALUE12AB")
    The caplog text must not contain the raw key after the filter runs.
    """
    import logging as stdlib_logging
    from echo_brain.util.logging import RedactingFilter

    # Build an isolated logger with the RedactingFilter attached
    test_logger = stdlib_logging.getLogger("test_akia_scrub_positional")
    test_logger.handlers.clear()
    handler = stdlib_logging.StreamHandler()
    handler.addFilter(RedactingFilter())
    test_logger.addHandler(handler)
    test_logger.setLevel(stdlib_logging.DEBUG)
    test_logger.propagate = False

    with caplog.at_level(stdlib_logging.INFO, logger="test_akia_scrub_positional"):
        test_logger.info("debug: %s", "AKIAFAKEKEYVALUE12AB")

    # Check the formatted text of the captured record
    for record in caplog.records:
        if record.name == "test_akia_scrub_positional":
            formatted = record.getMessage()
            assert "AKIAFAKEKEYVALUE12AB" not in formatted, (
                f"AKIA key was not scrubbed from positional log arg: {formatted}"
            )
            break
