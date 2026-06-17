"""Tests for soul-specific RPC handlers: get_soul_version, list_soul_versions,
clear_soul_history.

Covers:
- get_soul_version returns raw content for an existing version.
- get_soul_version returns -32602 (INVALID_PARAMS) for a missing version.
- get_soul_version does NOT mutate soul.md.
- list_soul_versions returns newest-first entries with version/timestamp/last_editor.
- list_soul_versions returns [] when history dir is empty.
- clear_soul_history removes all history files but keeps current soul.md.
- clear_soul_history on an empty / non-existent history returns ok=True, deleted=0.
- All four soul RPCs are registered (rollback_soul included).
"""
from __future__ import annotations

import asyncio
import pathlib
from typing import Any
from unittest.mock import patch

import pytest

from echo_brain.rpc.schema import INVALID_PARAMS

# ---------------------------------------------------------------------------
# Shared soul fixture text
# ---------------------------------------------------------------------------

_SOUL_V3 = """\
---
version: 3
last_edited: 2026-05-23T00:00:00Z
last_editor: user
schema_version: 1
---

# Identity
I am Echo.

# Operating Principles
- Tell the truth.
- Ask before destructive actions.

# Known Preferences
- Prefers dark mode.

# Active Directives
- Working on the parser refactor.

# Notes to Self
- User gets frustrated with too many questions.
"""

_SOUL_V1 = """\
---
version: 1
last_edited: 2026-05-01T10:00:00Z
last_editor: user
schema_version: 1
---

# Identity
Original identity.

# Operating Principles
- Tell the truth.
- Ask before destructive actions.

# Known Preferences

# Active Directives

# Notes to Self
"""

_SOUL_V2 = """\
---
version: 2
last_edited: 2026-05-10T12:00:00Z
last_editor: agent
schema_version: 1
---

# Identity
Updated identity.

# Operating Principles
- Tell the truth.
- Ask before destructive actions.

# Known Preferences
- Prefers dark mode.

# Active Directives

# Notes to Self
"""


# ---------------------------------------------------------------------------
# Helper: build an RPCServer with a live SoulManager for a tmp_path
# ---------------------------------------------------------------------------


def _make_soul_manager_in_module(
    tmp_path: pathlib.Path,
    soul_text: str = _SOUL_V3,
) -> Any:
    """Create a SoulManager, install it in the rpc.server module, and return it."""
    import echo_brain.rpc.server as server_mod
    from echo_brain.soul.editor import SoulManager
    from echo_brain.soul.loader import parse_soul

    soul_path = tmp_path / "soul.md"
    soul_path.write_text(soul_text, encoding="utf-8")
    history_dir = tmp_path / "soul.history"

    soul = parse_soul(soul_text)
    sm = SoulManager(
        soul=soul,
        last_known_good=soul,
        soul_path=soul_path,
        history_dir=history_dir,
    )
    server_mod._soul_manager = sm
    return sm


@pytest.fixture(autouse=True)
def _reset_soul_manager() -> Any:
    """Reset _soul_manager to None between tests."""
    import echo_brain.rpc.server as server_mod
    original = server_mod._soul_manager
    yield
    server_mod._soul_manager = original


# ---------------------------------------------------------------------------
# Helper: build a server+client pair (reuses test_handlers pattern)
# ---------------------------------------------------------------------------


async def _make_server_and_client() -> tuple[Any, Any]:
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
    asyncio.create_task(server.serve(server_r, server_w), name="test-soul-rpc-server")
    await asyncio.sleep(0)

    class _SimpleClient:
        def __init__(self) -> None:
            self._r = client_r
            self._w = client_w
            self._next_id = 1
            self._pending: dict[int, asyncio.Future[Any]] = {}
            self._error_codes: dict[int, int] = {}
            self._task = asyncio.create_task(self._reader_loop())

        async def _reader_loop(self) -> None:
            while True:
                try:
                    msg = await read_message(self._r)
                    if "id" in msg and ("result" in msg or "error" in msg):
                        fut = self._pending.pop(msg["id"], None)
                        if fut and not fut.done():
                            if "error" in msg:
                                code = msg["error"].get("code", 0)
                                self._error_codes[msg["id"]] = code
                                fut.set_exception(
                                    Exception(
                                        f"{code}:{msg['error']['message']}"
                                    )
                                )
                            else:
                                fut.set_result(msg.get("result"))
                except Exception:
                    break

        async def call(self, method: str, params: Any = None) -> Any:
            req_id = self._next_id
            self._next_id += 1
            loop = asyncio.get_running_loop()
            fut: asyncio.Future[Any] = loop.create_future()
            self._pending[req_id] = fut
            msg: dict[str, Any] = {
                "jsonrpc": "2.0",
                "id": req_id,
                "method": method,
            }
            if params is not None:
                msg["params"] = params
            self._w.write(encode_message(msg))
            await self._w.drain()
            return await asyncio.wait_for(fut, timeout=5.0)

        def stop(self) -> None:
            self._task.cancel()

    return server, _SimpleClient()


# ---------------------------------------------------------------------------
# get_soul_version
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_get_soul_version_returns_content(tmp_path: pathlib.Path) -> None:
    """get_soul_version returns raw text for an existing history file."""
    sm = _make_soul_manager_in_module(tmp_path)
    # Write a history file manually
    sm.history_dir.mkdir(parents=True, exist_ok=True)
    (sm.history_dir / "v1.md").write_text(_SOUL_V1, encoding="utf-8")

    _, client = await _make_server_and_client()
    result = await client.call("get_soul_version", {"version": 1})

    assert result["version"] == 1
    assert result["content"] == _SOUL_V1


@pytest.mark.asyncio
async def test_get_soul_version_missing_returns_invalid_params(tmp_path: pathlib.Path) -> None:
    """get_soul_version returns -32602 INVALID_PARAMS for a version that doesn't exist."""
    _make_soul_manager_in_module(tmp_path)

    _, client = await _make_server_and_client()
    try:
        await client.call("get_soul_version", {"version": 99})
        raise AssertionError("Expected an error")
    except Exception as exc:
        error_str = str(exc)
        assert str(INVALID_PARAMS) in error_str, (
            f"Expected INVALID_PARAMS ({INVALID_PARAMS}) but got: {error_str}"
        )
        assert "version_not_found" in error_str.lower() or "not found" in error_str.lower() or "not exist" in error_str.lower()


@pytest.mark.asyncio
async def test_get_soul_version_does_not_mutate_soul(tmp_path: pathlib.Path) -> None:
    """get_soul_version is read-only; soul.md is unchanged after the call."""
    import echo_brain.rpc.server as server_mod

    sm = _make_soul_manager_in_module(tmp_path)
    sm.history_dir.mkdir(parents=True, exist_ok=True)
    (sm.history_dir / "v1.md").write_text(_SOUL_V1, encoding="utf-8")

    soul_before = sm.soul_path.read_text(encoding="utf-8")
    version_before = sm.soul.frontmatter.version

    _, client = await _make_server_and_client()
    await client.call("get_soul_version", {"version": 1})

    # soul.md must be unchanged
    soul_after = sm.soul_path.read_text(encoding="utf-8")
    assert soul_after == soul_before

    # In-memory version must be unchanged
    assert server_mod._soul_manager is not None
    assert server_mod._soul_manager.soul.frontmatter.version == version_before


@pytest.mark.asyncio
async def test_get_soul_version_no_soul_manager_returns_error() -> None:
    """get_soul_version returns an error if soul_manager is not initialized."""
    import echo_brain.rpc.server as server_mod
    server_mod._soul_manager = None

    _, client = await _make_server_and_client()
    try:
        await client.call("get_soul_version", {"version": 1})
        raise AssertionError("Expected an error")
    except Exception as exc:
        # Should return some error (INVALID_PARAMS or INTERNAL_ERROR)
        assert "-32" in str(exc)


# ---------------------------------------------------------------------------
# list_soul_versions
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_list_soul_versions_newest_first(tmp_path: pathlib.Path) -> None:
    """list_soul_versions returns entries sorted newest-first."""
    sm = _make_soul_manager_in_module(tmp_path)
    sm.history_dir.mkdir(parents=True, exist_ok=True)
    (sm.history_dir / "v1.md").write_text(_SOUL_V1, encoding="utf-8")
    (sm.history_dir / "v2.md").write_text(_SOUL_V2, encoding="utf-8")

    _, client = await _make_server_and_client()
    result = await client.call("list_soul_versions")

    versions = result["versions"]
    assert len(versions) == 2
    # newest first
    assert versions[0]["version"] == 2
    assert versions[1]["version"] == 1


@pytest.mark.asyncio
async def test_list_soul_versions_parses_frontmatter(tmp_path: pathlib.Path) -> None:
    """list_soul_versions extracts timestamp and last_editor from frontmatter."""
    sm = _make_soul_manager_in_module(tmp_path)
    sm.history_dir.mkdir(parents=True, exist_ok=True)
    (sm.history_dir / "v2.md").write_text(_SOUL_V2, encoding="utf-8")

    _, client = await _make_server_and_client()
    result = await client.call("list_soul_versions")

    versions = result["versions"]
    assert len(versions) == 1
    entry = versions[0]
    assert entry["version"] == 2
    assert "2026-05-10" in entry["timestamp"]
    assert entry["last_editor"] == "agent"
    assert entry["summary"] is None


@pytest.mark.asyncio
async def test_list_soul_versions_empty_history(tmp_path: pathlib.Path) -> None:
    """list_soul_versions returns empty list when no history files exist."""
    _make_soul_manager_in_module(tmp_path)
    # Don't create history dir at all

    _, client = await _make_server_and_client()
    result = await client.call("list_soul_versions")

    assert result["versions"] == []


@pytest.mark.asyncio
async def test_list_soul_versions_ignores_non_version_files(tmp_path: pathlib.Path) -> None:
    """list_soul_versions ignores files not matching v<N>.md pattern."""
    sm = _make_soul_manager_in_module(tmp_path)
    sm.history_dir.mkdir(parents=True, exist_ok=True)
    (sm.history_dir / "v1.md").write_text(_SOUL_V1, encoding="utf-8")
    (sm.history_dir / "README.txt").write_text("ignore me", encoding="utf-8")
    (sm.history_dir / "v2.md.bak").write_text("also ignore", encoding="utf-8")

    _, client = await _make_server_and_client()
    result = await client.call("list_soul_versions")

    versions = result["versions"]
    assert len(versions) == 1
    assert versions[0]["version"] == 1


# ---------------------------------------------------------------------------
# clear_soul_history
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_clear_soul_history_removes_history_keeps_soul(tmp_path: pathlib.Path) -> None:
    """clear_soul_history deletes history files but preserves soul.md."""
    sm = _make_soul_manager_in_module(tmp_path)
    sm.history_dir.mkdir(parents=True, exist_ok=True)
    (sm.history_dir / "v1.md").write_text(_SOUL_V1, encoding="utf-8")
    (sm.history_dir / "v2.md").write_text(_SOUL_V2, encoding="utf-8")

    soul_before = sm.soul_path.read_text(encoding="utf-8")

    _, client = await _make_server_and_client()
    result = await client.call("clear_soul_history")

    assert result["ok"] is True
    assert result["deleted"] == 2

    # History files gone
    assert not (sm.history_dir / "v1.md").exists()
    assert not (sm.history_dir / "v2.md").exists()

    # soul.md untouched
    assert sm.soul_path.read_text(encoding="utf-8") == soul_before


@pytest.mark.asyncio
async def test_clear_soul_history_empty_dir_returns_zero(tmp_path: pathlib.Path) -> None:
    """clear_soul_history on empty history returns ok=True, deleted=0."""
    _make_soul_manager_in_module(tmp_path)
    # history dir does not exist

    _, client = await _make_server_and_client()
    result = await client.call("clear_soul_history")

    assert result["ok"] is True
    assert result["deleted"] == 0


@pytest.mark.asyncio
async def test_clear_soul_history_no_soul_manager_returns_error() -> None:
    """clear_soul_history returns an error if soul_manager is not initialized."""
    import echo_brain.rpc.server as server_mod
    server_mod._soul_manager = None

    _, client = await _make_server_and_client()
    try:
        await client.call("clear_soul_history")
        raise AssertionError("Expected an error")
    except Exception as exc:
        assert "-32" in str(exc)


# ---------------------------------------------------------------------------
# Registration smoke-tests: all four soul RPCs must be wired
# ---------------------------------------------------------------------------


def test_all_four_soul_rpcs_registered() -> None:
    """All four soul RPCs must be registered in _register_default_handlers."""
    import asyncio
    from echo_brain.rpc.server import RPCServer, _register_default_handlers

    server = RPCServer()
    _register_default_handlers(server)

    required = {
        "get_soul_version",
        "list_soul_versions",
        "rollback_soul",
        "clear_soul_history",
    }
    registered = set(server._handlers.keys())
    missing = required - registered
    assert not missing, f"Soul RPC handlers not registered: {missing}"
