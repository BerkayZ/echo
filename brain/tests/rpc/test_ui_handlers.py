"""Tests for RPC handler correctness and registration.

Coverage:
- GetSpendStatusResult has month_to_date_usd, monthly_cap_usd,
  hard_stop_active, cycle_start; hard_stop_active flips at 110%.
- SetSpendCapParams uses monthly_cap_usd; cap is actually applied.
- ResetSpendCounterResult has month_to_date_usd (0.0 post-reset).
- set_log_level handler changes root logger level.
- set_model_config handler returns ok + applied fields.
- verify_model_availability handler returns {available, error?}.
- set_crash_reporting_consent reads python_enabled key correctly.
- __main__._maybe_init_sentry reads ECHO_SENTRY_ENVIRONMENT / ECHO_APP_VERSION.
- Register-list: set_log_level, set_model_config, verify_model_availability are registered.
"""
from __future__ import annotations

import asyncio
import logging
import os
import pathlib
import tempfile
from typing import Any
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

import echo_brain.llm.bedrock as bedrock_module
from echo_brain.rpc.schema import (
    GetSpendStatusResult,
    ResetSpendCounterResult,
    SetSpendCapParams,
    VerifyModelAvailabilityResult,
    SetLogLevelResult,
    SetModelConfigResult,
)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


async def _make_server_and_client() -> tuple[Any, Any]:
    """Return (server, client) backed by a socketpair."""
    import socket
    from echo_brain.rpc.server import RPCServer, _register_default_handlers
    from echo_brain.rpc.framing import encode_message, read_message

    loop = asyncio.get_running_loop()
    a, b = socket.socketpair()

    async def _open(sock: socket.socket) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
        reader = asyncio.StreamReader()
        proto = asyncio.StreamReaderProtocol(reader)
        transport, _ = await loop.create_connection(lambda: proto, sock=sock)
        writer = asyncio.StreamWriter(transport, proto, reader, loop)
        return reader, writer

    server_r, server_w = await _open(a)
    client_r, client_w = await _open(b)

    server = RPCServer()
    _register_default_handlers(server)
    asyncio.create_task(server.serve(server_r, server_w), name="test-rpc-server")
    await asyncio.sleep(0)

    class _SimpleClient:
        def __init__(self) -> None:
            self._r = client_r
            self._w = client_w
            self._next_id = 1
            self._pending: dict[int, asyncio.Future[Any]] = {}
            self._task = asyncio.create_task(self._reader_loop())

        async def _reader_loop(self) -> None:
            while True:
                try:
                    msg = await read_message(self._r)
                    if "id" in msg and ("result" in msg or "error" in msg):
                        fut = self._pending.pop(msg["id"], None)
                        if fut and not fut.done():
                            if "error" in msg:
                                fut.set_exception(
                                    Exception(f"{msg['error']['code']}:{msg['error']['message']}")
                                )
                            else:
                                fut.set_result(msg.get("result"))
                except Exception:
                    break

        async def call(self, method: str, params: Any = None) -> Any:
            req_id = self._next_id
            self._next_id += 1
            loop2 = asyncio.get_running_loop()
            fut: asyncio.Future[Any] = loop2.create_future()
            self._pending[req_id] = fut
            msg: dict[str, Any] = {"jsonrpc": "2.0", "id": req_id, "method": method}
            if params is not None:
                msg["params"] = params
            self._w.write(encode_message(msg))
            await self._w.drain()
            return await asyncio.wait_for(fut, timeout=5.0)

    return server, _SimpleClient()


@pytest.fixture(autouse=True)
def reset_credentials_state() -> Any:
    bedrock_module._creds = None
    bedrock_module._creds_lock = None
    yield
    bedrock_module._creds = None
    bedrock_module._creds_lock = None


# ---------------------------------------------------------------------------
# GetSpendStatusResult schema
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_get_spend_status_has_swift_required_fields() -> None:
    """get_spend_status must return all 4 Swift-required fields."""
    _, client = await _make_server_and_client()
    result = await client.call("get_spend_status")
    assert isinstance(result, dict)
    assert "month_to_date_usd" in result, "missing month_to_date_usd"
    assert "monthly_cap_usd" in result, "missing monthly_cap_usd"
    assert "percent_used" in result, "missing percent_used"
    assert "hard_stop_active" in result, "missing hard_stop_active"
    assert "cycle_start" in result, "missing cycle_start"


@pytest.mark.asyncio
async def test_get_spend_status_cycle_start_format() -> None:
    """cycle_start must be a YYYY-MM-01 date string."""
    _, client = await _make_server_and_client()
    result = await client.call("get_spend_status")
    cycle_start = result["cycle_start"]
    assert isinstance(cycle_start, str)
    assert len(cycle_start) == 10  # YYYY-MM-DD
    assert cycle_start.endswith("-01"), f"Expected YYYY-MM-01, got {cycle_start!r}"


@pytest.mark.asyncio
async def test_get_spend_status_hard_stop_active_false_at_zero() -> None:
    """hard_stop_active must be False when spend is zero."""
    _, client = await _make_server_and_client()
    result = await client.call("get_spend_status")
    assert result["hard_stop_active"] is False


@pytest.mark.asyncio
async def test_get_spend_status_hard_stop_active_flips_at_110_percent() -> None:
    """hard_stop_active flips True when month_to_date >= 110% of cap."""
    with tempfile.TemporaryDirectory() as tmpdir:
        from echo_brain.llm.spend_tracker import SpendTracker

        tracker = SpendTracker(cap_usd=50.0, db_path=pathlib.Path(tmpdir) / "spend.db")
        await tracker.initialize()

        import echo_brain.rpc.server as server_mod
        original = server_mod._spend_tracker
        server_mod._spend_tracker = tracker
        try:
            # Inject spend just below 110% ($54.99 < $55.00)
            await tracker._add_cost(54.99)
            _, client = await _make_server_and_client()
            result_below = await client.call("get_spend_status")
            assert result_below["hard_stop_active"] is False, (
                f"Expected False at 109.98%, got {result_below['hard_stop_active']}"
            )
            # Inject $0.02 more to cross 110% ($55.01 >= $55.00)
            await tracker._add_cost(0.02)
            _, client2 = await _make_server_and_client()
            result_above = await client2.call("get_spend_status")
            assert result_above["hard_stop_active"] is True, (
                f"Expected True at >=110%, got {result_above['hard_stop_active']}"
            )
        finally:
            server_mod._spend_tracker = original


@pytest.mark.asyncio
async def test_get_spend_status_pydantic_decode_roundtrip() -> None:
    """GetSpendStatusResult model_validate must parse the RPC result dict."""
    _, client = await _make_server_and_client()
    raw = await client.call("get_spend_status")
    # Should not raise - all Swift-required fields are present and typed correctly
    parsed = GetSpendStatusResult.model_validate(raw)
    assert isinstance(parsed.month_to_date_usd, float)
    assert isinstance(parsed.monthly_cap_usd, float)
    assert isinstance(parsed.percent_used, float)
    assert isinstance(parsed.hard_stop_active, bool)
    assert isinstance(parsed.cycle_start, str)


# ---------------------------------------------------------------------------
# SetSpendCapParams field name
# ---------------------------------------------------------------------------


def test_set_spend_cap_params_field_name() -> None:
    """SetSpendCapParams must use monthly_cap_usd, not amount_usd."""
    p = SetSpendCapParams(monthly_cap_usd=75.0)
    assert p.monthly_cap_usd == 75.0
    assert not hasattr(p, "amount_usd")


@pytest.mark.asyncio
async def test_set_spend_cap_rpc_applies_cap() -> None:
    """Sending {monthly_cap_usd: 75.0} via RPC must set the tracker cap to 75.0."""
    with tempfile.TemporaryDirectory() as tmpdir:
        from echo_brain.llm.spend_tracker import SpendTracker

        tracker = SpendTracker(cap_usd=50.0, db_path=pathlib.Path(tmpdir) / "spend.db")
        await tracker.initialize()

        import echo_brain.rpc.server as server_mod
        original = server_mod._spend_tracker
        server_mod._spend_tracker = tracker
        try:
            _, client = await _make_server_and_client()
            result = await client.call("set_spend_cap", {"monthly_cap_usd": 75.0})
            assert result["ok"] is True
            assert tracker.cap_usd == 75.0
        finally:
            server_mod._spend_tracker = original


@pytest.mark.asyncio
async def test_set_spend_cap_rejects_negative() -> None:
    """set_spend_cap must reject negative values (ge=0.0)."""
    _, client = await _make_server_and_client()
    try:
        await client.call("set_spend_cap", {"monthly_cap_usd": -1.0})
        raise AssertionError("Expected error for negative cap")
    except Exception as exc:
        assert "-32" in str(exc)  # INVALID_PARAMS or INTERNAL_ERROR


# ---------------------------------------------------------------------------
# ResetSpendCounterResult missing field
# ---------------------------------------------------------------------------


def test_reset_spend_counter_result_has_month_to_date_usd() -> None:
    """ResetSpendCounterResult must have month_to_date_usd field."""
    r = ResetSpendCounterResult(ok=True, month_to_date_usd=0.0)
    assert r.month_to_date_usd == 0.0
    # Default should be 0.0
    r2 = ResetSpendCounterResult(ok=True)
    assert r2.month_to_date_usd == 0.0


@pytest.mark.asyncio
async def test_reset_spend_counter_returns_post_reset_total() -> None:
    """reset_spend_counter returns month_to_date_usd == 0.0 after reset."""
    with tempfile.TemporaryDirectory() as tmpdir:
        from echo_brain.llm.spend_tracker import SpendTracker

        tracker = SpendTracker(cap_usd=50.0, db_path=pathlib.Path(tmpdir) / "spend.db")
        await tracker.initialize()
        await tracker.record_converse_cost("any-model", 1000, 500)
        assert await tracker.get_current_total() > 0

        import echo_brain.rpc.server as server_mod
        original = server_mod._spend_tracker
        server_mod._spend_tracker = tracker
        try:
            _, client = await _make_server_and_client()
            result = await client.call("reset_spend_counter")
            assert result["ok"] is True
            assert "month_to_date_usd" in result
            assert result["month_to_date_usd"] == pytest.approx(0.0, abs=1e-9)
        finally:
            server_mod._spend_tracker = original


# ---------------------------------------------------------------------------
# set_log_level
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_set_log_level_debug() -> None:
    """set_log_level debug sets root logger to DEBUG."""
    _, client = await _make_server_and_client()
    result = await client.call("set_log_level", {"level": "debug"})
    assert result["ok"] is True
    assert logging.getLogger().level == logging.DEBUG
    # Restore
    logging.getLogger().setLevel(logging.WARNING)


@pytest.mark.asyncio
async def test_set_log_level_warning() -> None:
    _, client = await _make_server_and_client()
    result = await client.call("set_log_level", {"level": "warning"})
    assert result["ok"] is True
    assert logging.getLogger().level == logging.WARNING


@pytest.mark.asyncio
async def test_set_log_level_invalid_value() -> None:
    """set_log_level with invalid level must return an RPC error."""
    _, client = await _make_server_and_client()
    try:
        await client.call("set_log_level", {"level": "verbose"})
        raise AssertionError("Expected error for invalid level")
    except Exception as exc:
        assert "-32" in str(exc)


# ---------------------------------------------------------------------------
# set_model_config
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_set_model_config_returns_ok() -> None:
    """set_model_config with main_model_id returns ok=True, applied contains field."""
    _, client = await _make_server_and_client()
    result = await client.call(
        "set_model_config",
        {"main_model_id": "us.anthropic.claude-haiku-4-5-20251001-v1:0"},
    )
    assert result["ok"] is True
    assert isinstance(result["applied"], list)


@pytest.mark.asyncio
async def test_set_model_config_applied_tracks_changes() -> None:
    """set_model_config only lists fields that differ from defaults."""
    _, client = await _make_server_and_client()
    result = await client.call(
        "set_model_config",
        {
            "main_model_id": "us.anthropic.claude-haiku-4-5-20251001-v1:0",
            "reflection_model_id": "us.anthropic.claude-haiku-4-5-20251001-v1:0",
        },
    )
    assert result["ok"] is True
    assert "reflection_model_id" in result["applied"]


@pytest.mark.asyncio
async def test_set_model_config_empty_params_returns_ok() -> None:
    """set_model_config with no fields is a no-op but still returns ok=True."""
    _, client = await _make_server_and_client()
    result = await client.call("set_model_config", {})
    assert result["ok"] is True
    assert result["applied"] == []


# ---------------------------------------------------------------------------
# verify_model_availability
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_verify_model_availability_returns_shape() -> None:
    """verify_model_availability returns {available: bool, error: str?}."""
    _, client = await _make_server_and_client()
    # No credentials → verify_model_availability returns False (not an error)
    result = await client.call(
        "verify_model_availability",
        {"model_id": "us.anthropic.claude-sonnet-4-6"},
    )
    assert isinstance(result, dict)
    assert "available" in result
    assert isinstance(result["available"], bool)


@pytest.mark.asyncio
async def test_verify_model_availability_pydantic_decode() -> None:
    """VerifyModelAvailabilityResult must parse from the RPC result."""
    _, client = await _make_server_and_client()
    raw = await client.call(
        "verify_model_availability",
        {"model_id": "us.anthropic.claude-sonnet-4-6"},
    )
    parsed = VerifyModelAvailabilityResult.model_validate(raw)
    assert isinstance(parsed.available, bool)


@pytest.mark.asyncio
async def test_verify_model_availability_missing_model_id() -> None:
    """verify_model_availability without model_id must return RPC error."""
    _, client = await _make_server_and_client()
    try:
        await client.call("verify_model_availability", {})
        raise AssertionError("Expected error for missing model_id")
    except Exception as exc:
        assert "-32" in str(exc)


# ---------------------------------------------------------------------------
# Registration check - all 3 methods must be registered
# ---------------------------------------------------------------------------


def test_s1_handlers_all_registered() -> None:
    """set_log_level, set_model_config, and verify_model_availability must be registered."""
    from echo_brain.rpc.server import RPCServer, _register_default_handlers

    server = RPCServer()
    _register_default_handlers(server)
    assert "set_log_level" in server._handlers, "set_log_level not registered"
    assert "set_model_config" in server._handlers, "set_model_config not registered"
    assert "verify_model_availability" in server._handlers, "verify_model_availability not registered"


# ---------------------------------------------------------------------------
# set_crash_reporting_consent field names
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_set_crash_reporting_consent_python_enabled_key() -> None:
    """python_enabled=True must enable Python crash reporting consent flag."""
    import echo_brain.rpc.server as server_mod

    original = server_mod._crash_reporting_python_consent
    try:
        _, client = await _make_server_and_client()
        # Patch init_sentry so no real Sentry is initialised
        with patch("echo_brain.util.crash_reporting.init_sentry") as mock_init, \
             patch("echo_brain.util.crash_reporting.get_dsn_from_env", return_value="https://fake@sentry.io/1"):
            result = await client.call(
                "set_crash_reporting_consent",
                {"swift_enabled": True, "python_enabled": True},
            )
        assert result["ok"] is True
        assert server_mod._crash_reporting_python_consent is True
    finally:
        server_mod._crash_reporting_python_consent = original


@pytest.mark.asyncio
async def test_set_crash_reporting_consent_python_disabled_key() -> None:
    """python_enabled=False (or absent) leaves Python crash reporting disabled."""
    import echo_brain.rpc.server as server_mod

    original = server_mod._crash_reporting_python_consent
    try:
        server_mod._crash_reporting_python_consent = True  # pre-set to True
        _, client = await _make_server_and_client()
        result = await client.call(
            "set_crash_reporting_consent",
            {"swift_enabled": True, "python_enabled": False},
        )
        assert result["ok"] is True
        assert server_mod._crash_reporting_python_consent is False
    finally:
        server_mod._crash_reporting_python_consent = original


@pytest.mark.asyncio
async def test_set_crash_reporting_consent_old_python_key_ignored() -> None:
    """Sending 'python' (old key) must NOT enable Python consent (key mismatch)."""
    import echo_brain.rpc.server as server_mod

    original = server_mod._crash_reporting_python_consent
    try:
        server_mod._crash_reporting_python_consent = False
        _, client = await _make_server_and_client()
        result = await client.call(
            "set_crash_reporting_consent",
            {"python": True},  # old key - must be ignored
        )
        assert result["ok"] is True
        assert server_mod._crash_reporting_python_consent is False, (
            "Old 'python' key should not enable consent; use 'python_enabled'"
        )
    finally:
        server_mod._crash_reporting_python_consent = original


# ---------------------------------------------------------------------------
# __main__ reads env vars for Sentry
# ---------------------------------------------------------------------------


def test_maybe_init_sentry_reads_env_vars() -> None:
    """_maybe_init_sentry must pass ECHO_SENTRY_ENVIRONMENT and ECHO_APP_VERSION."""
    from echo_brain.__main__ import _maybe_init_sentry

    captured: dict[str, Any] = {}

    def fake_init_sentry(
        dsn: str | None,
        environment: str,
        version: str,
    ) -> None:
        captured["environment"] = environment
        captured["version"] = version

    env_patch = {
        "ECHO_CRASH_REPORTING_PYTHON": "1",
        "ECHO_SENTRY_DSN": "https://fake@sentry.io/1",
        "ECHO_SENTRY_ENVIRONMENT": "beta",
        "ECHO_APP_VERSION": "2.3.4",
    }
    with patch.dict(os.environ, env_patch, clear=False), \
         patch("echo_brain.util.crash_reporting.get_dsn_from_env", return_value="https://fake@sentry.io/1"), \
         patch("echo_brain.util.crash_reporting.init_sentry", side_effect=fake_init_sentry):
        _maybe_init_sentry()

    assert captured.get("environment") == "beta"
    assert captured.get("version") == "2.3.4"


def test_maybe_init_sentry_defaults_when_env_vars_absent() -> None:
    """_maybe_init_sentry must default to 'production' / '0.1.0' when env vars absent."""
    from echo_brain.__main__ import _maybe_init_sentry

    captured: dict[str, Any] = {}

    def fake_init_sentry(dsn: str | None, environment: str, version: str) -> None:
        captured["environment"] = environment
        captured["version"] = version

    # Remove the env vars if set
    env_clean = {k: "" for k in ("ECHO_SENTRY_ENVIRONMENT", "ECHO_APP_VERSION")}
    env_patch = {"ECHO_CRASH_REPORTING_PYTHON": "1", "ECHO_SENTRY_DSN": "https://fake@sentry.io/1"}
    with patch.dict(os.environ, {**env_patch}, clear=False):
        # Ensure our keys are absent
        os.environ.pop("ECHO_SENTRY_ENVIRONMENT", None)
        os.environ.pop("ECHO_APP_VERSION", None)
        with patch("echo_brain.util.crash_reporting.get_dsn_from_env", return_value="https://fake@sentry.io/1"), \
             patch("echo_brain.util.crash_reporting.init_sentry", side_effect=fake_init_sentry):
            _maybe_init_sentry()

    assert captured.get("environment") == "production"
    assert captured.get("version") == "0.1.0"
