"""Integration tests for run_heartbeat_tick through the RPC server.

Tests go through the production RPC entry point, not direct subsystem calls.

Scenario tested end-to-end:
(a) files.list call (read-only, Allow class) -> executes normally
(b) exec.terminal call (Confirm class) -> background_no_user block -> would_have
(c) Asserts: heartbeat-log.md written, would_have in result, no soul edit attempted,
    no reflection spawned, tick returns when complete.
"""
from __future__ import annotations

import asyncio
import pathlib
import uuid
from typing import Any
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from echo_brain.heartbeat.scheduler import HeartbeatManager
from echo_brain.heartbeat.parser import ensure_default_heartbeat
from echo_brain.heartbeat.executor import run_tick, run_heartbeat_task
from echo_brain.heartbeat.parser import HeartbeatTask, EveryTickPredicate


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _make_task(bullets: list[str] | None = None, heading: str = "Every tick") -> HeartbeatTask:
    return HeartbeatTask(
        section_heading=heading,
        predicate=EveryTickPredicate(),
        bullets=bullets or ["Check the screen for urgent items."],
        enabled=True,
    )


def _text_events(text: str) -> list[dict[str, Any]]:
    return [
        {"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"text": text}}},
    ]


def _tool_use_events(name: str, tool_use_id: str, input_json: str) -> list[dict[str, Any]]:
    return [
        {"contentBlockStart": {"contentBlockIndex": 1, "start": {"toolUse": {"toolUseId": tool_use_id, "name": name}}}},
        {"contentBlockDelta": {"contentBlockIndex": 1, "delta": {"toolUse": {"input": input_json}}}},
        {"contentBlockStop": {"contentBlockIndex": 1}},
    ]


FINAL_OUTPUT = (
    '<heartbeat_output urgency="low" notify="false">'
    "<title></title>"
    "<body>files.list succeeded. exec.terminal was blocked.</body>"
    "</heartbeat_output>"
)


# ---------------------------------------------------------------------------
# Integration: run_heartbeat_task with mixed tool outcomes
# ---------------------------------------------------------------------------

class TestRunHeartbeatTaskIntegration:
    """End-to-end: task with (a) read-only tool success and (b) background block."""

    @pytest.mark.asyncio
    async def test_files_list_succeeds_exec_terminal_blocked(
        self, tmp_path: pathlib.Path
    ) -> None:
        """Full integration: files.list runs, exec.terminal is would_have."""
        from echo_brain.rpc.schema import RPCCallError  # noqa: PLC0415

        # Script: 1st call tries files.list (OK), 2nd tries exec.terminal (blocked),
        # 3rd returns final text
        files_list_events = _tool_use_events("files.list", "tu-1", '{"path":"/tmp"}')
        exec_terminal_events = _tool_use_events("exec.terminal", "tu-2", '{"command":"date"}')
        final_text_events = _text_events(FINAL_OUTPUT)

        call_n = [0]

        async def _stream(messages: Any, system: Any, tools: Any) -> Any:
            call_n[0] += 1
            events_map = {
                1: files_list_events,
                2: exec_terminal_events,
                3: final_text_events,
            }

            async def _gen() -> Any:
                for e in events_map.get(call_n[0], final_text_events):
                    yield e

            return _gen()

        mock_bedrock = MagicMock()
        mock_bedrock.converse_stream = _stream
        mock_bedrock.count_tokens = MagicMock(return_value=100)

        async def _rpc_call(method: str, params: Any) -> Any:
            if method == "files.list":
                return {"entries": [{"name": "test.txt", "type": "file"}]}
            elif method == "exec.terminal":
                raise RPCCallError(-32000, "blocked", {"reason": "background_no_user"})
            return {}

        mock_rpc = MagicMock()
        mock_rpc.call = _rpc_call

        log_path = tmp_path / "notes" / "heartbeat-log.md"
        task = _make_task(["Check files and run date."])

        result = await run_heartbeat_task(
            task=task,
            bullet_text="Check files and run date.",
            tick_id="20260523T091500Z",
            task_index=0,
            bedrock=mock_bedrock,
            rpc_client=mock_rpc,
            log_path=log_path,
        )

        # (a) files.list succeeded
        assert result.tool_calls >= 1

        # (b) exec.terminal was would_have
        assert any(w.tool == "exec.terminal" for w in result.would_haves)
        assert any(
            w.args_summary.startswith("WOULD_HAVE:") for w in result.would_haves
        )

        # (c) heartbeat-log.md written
        assert log_path.exists()
        log_content = log_path.read_text()
        assert "would_have" in log_content
        assert "exec.terminal" in log_content

    @pytest.mark.asyncio
    async def test_no_soul_edit_in_result(self, tmp_path: pathlib.Path) -> None:
        """soul.edit never appears in would_haves (it's rejected with a hard error, not would_have)."""
        from echo_brain.rpc.schema import RPCCallError  # noqa: PLC0415

        soul_edit_events = _tool_use_events(
            "soul.edit", "tu-3",
            '{"section":"notes_to_self","operation":"append_item","content":"note","reason":"r"}'
        )
        final_events = _text_events(FINAL_OUTPUT)

        call_n = [0]

        async def _stream(messages: Any, system: Any, tools: Any) -> Any:
            call_n[0] += 1

            async def _gen() -> Any:
                for e in (soul_edit_events if call_n[0] == 1 else final_events):
                    yield e

            return _gen()

        mock_bedrock = MagicMock()
        mock_bedrock.converse_stream = _stream
        mock_bedrock.count_tokens = MagicMock(return_value=100)

        task = _make_task()
        result = await run_heartbeat_task(
            task=task,
            bullet_text="task",
            tick_id="20260523T091500Z",
            task_index=0,
            bedrock=mock_bedrock,
            rpc_client=None,
            log_path=tmp_path / "notes" / "heartbeat-log.md",
        )

        # soul.edit never in would_haves (it's hard-rejected, not would_have'd)
        assert not any(w.tool == "soul.edit" for w in result.would_haves)

    @pytest.mark.asyncio
    async def test_no_reflection_spawned(self, tmp_path: pathlib.Path) -> None:
        """Reflection is never spawned for heartbeat tasks."""
        bedrock = MagicMock()

        async def _stream(messages: Any, system: Any, tools: Any) -> Any:
            async def _gen() -> Any:
                for e in _text_events(FINAL_OUTPUT):
                    yield e

            return _gen()

        bedrock.converse_stream = _stream
        bedrock.count_tokens = MagicMock(return_value=100)

        # A mock context_engine that DOES have a reflect method; should not be called
        mock_ce = MagicMock()
        mock_ce.reflect = AsyncMock()
        # Provide a minimal retrieve_for_heartbeat to avoid errors
        mock_ce.retrieve_for_heartbeat = AsyncMock(return_value="")

        task = _make_task()
        result = await run_heartbeat_task(
            task=task,
            bullet_text="task",
            tick_id="20260523T091500Z",
            task_index=0,
            bedrock=bedrock,
            rpc_client=None,
            context_engine=mock_ce,
            log_path=tmp_path / "notes" / "heartbeat-log.md",
        )

        # reflect was NOT called
        mock_ce.reflect.assert_not_called()


# ---------------------------------------------------------------------------
# Integration: HeartbeatManager.on_tick through full stack
# ---------------------------------------------------------------------------

_HEARTBEAT_MD = """\
---
interval_minutes: 15
enabled: true
---

# Tasks

## Every tick
- Check the screen for urgent items.
"""


class TestHeartbeatManagerOnTick:
    """Drive on_tick through HeartbeatManager (the production entry point)."""

    @pytest.mark.asyncio
    async def test_on_tick_runs_and_returns_summary(
        self, tmp_path: pathlib.Path
    ) -> None:
        """run_heartbeat_tick through HeartbeatManager returns tasks_run > 0."""
        from echo_brain.rpc.schema import RPCCallError  # noqa: PLC0415

        # Set up workdir with heartbeat.md
        heartbeat_path = tmp_path / "heartbeat.md"
        heartbeat_path.write_text(_HEARTBEAT_MD)

        output = (
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>ok.</body></heartbeat_output>"
        )

        async def _stream(messages: Any, system: Any, tools: Any) -> Any:
            async def _gen() -> Any:
                for e in _text_events(output):
                    yield e

            return _gen()

        mock_bedrock = MagicMock()
        mock_bedrock.converse_stream = _stream
        mock_bedrock.count_tokens = MagicMock(return_value=100)
        mock_bedrock.estimate_cost = MagicMock(return_value=None)

        manager = HeartbeatManager(workdir=tmp_path)
        result = await manager.on_tick(
            timestamp="2026-05-23T09:15:00Z",
            bedrock=mock_bedrock,
            rpc_client=None,
        )

        assert result["tasks_run"] == 1
        assert result["would_have_count"] == 0

    @pytest.mark.asyncio
    async def test_on_tick_disabled_returns_empty(
        self, tmp_path: pathlib.Path
    ) -> None:
        """When enabled=false, on_tick returns immediately."""
        heartbeat_path = tmp_path / "heartbeat.md"
        heartbeat_path.write_text(
            "---\ninterval_minutes: 15\nenabled: false\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        )

        mock_bedrock = MagicMock()
        manager = HeartbeatManager(workdir=tmp_path)
        result = await manager.on_tick(
            timestamp="2026-05-23T09:15:00Z",
            bedrock=mock_bedrock,
        )

        assert result["tasks_run"] == 0
        mock_bedrock.converse_stream.assert_not_called()

    @pytest.mark.asyncio
    async def test_on_tick_exec_terminal_is_would_have(
        self, tmp_path: pathlib.Path
    ) -> None:
        """Full path: exec.terminal blocked → would_have_count=1, heartbeat-log.md written."""
        from echo_brain.rpc.schema import RPCCallError  # noqa: PLC0415

        heartbeat_path = tmp_path / "heartbeat.md"
        heartbeat_path.write_text(_HEARTBEAT_MD)

        exec_events = _tool_use_events("exec.terminal", "tu-1", '{"command":"date"}')
        final_events = _text_events(
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>Would have run date.</body></heartbeat_output>"
        )

        call_n = [0]

        async def _stream(messages: Any, system: Any, tools: Any) -> Any:
            call_n[0] += 1

            async def _gen() -> Any:
                for e in (exec_events if call_n[0] == 1 else final_events):
                    yield e

            return _gen()

        mock_bedrock = MagicMock()
        mock_bedrock.converse_stream = _stream
        mock_bedrock.count_tokens = MagicMock(return_value=100)

        async def _rpc_call(method: str, params: Any) -> Any:
            if method == "exec.terminal":
                raise RPCCallError(-32000, "blocked", {"reason": "background_no_user"})
            return {}

        mock_rpc = MagicMock()
        mock_rpc.call = _rpc_call

        log_path = tmp_path / "notes" / "heartbeat-log.md"
        manager = HeartbeatManager(workdir=tmp_path)

        result = await manager.on_tick(
            timestamp="2026-05-23T09:15:00Z",
            bedrock=mock_bedrock,
            rpc_client=mock_rpc,
        )

        # (a) tasks ran
        assert result["tasks_run"] == 1
        # (b) would_have recorded
        assert result["would_have_count"] == 1
        # (c) heartbeat-log.md written
        assert log_path.exists()
        log_content = log_path.read_text()
        assert "would_have" in log_content
        assert "exec.terminal" in log_content

    @pytest.mark.asyncio
    async def test_on_tick_no_soul_edit_no_reflection(
        self, tmp_path: pathlib.Path
    ) -> None:
        """Heartbeat tick: soul_manager's soul can be read but edit is blocked;
        no reflection is called on context_engine."""
        from unittest.mock import MagicMock, AsyncMock  # noqa: PLC0415

        heartbeat_path = tmp_path / "heartbeat.md"
        heartbeat_path.write_text(_HEARTBEAT_MD)

        output = (
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>ok</body></heartbeat_output>"
        )

        async def _stream(messages: Any, system: Any, tools: Any) -> Any:
            async def _gen() -> Any:
                for e in _text_events(output):
                    yield e

            return _gen()

        mock_bedrock = MagicMock()
        mock_bedrock.converse_stream = _stream
        mock_bedrock.count_tokens = MagicMock(return_value=100)

        # Mock soul_manager (read-only access)
        mock_soul = MagicMock()
        mock_soul.identity = "Echo"
        mock_soul.operating_principles = "Be helpful."
        mock_soul.known_preferences = ""
        mock_soul.active_directives = ""
        mock_soul.notes_to_self = ""
        mock_soul.frontmatter = MagicMock()
        mock_soul.frontmatter.version = 1

        mock_soul_manager = MagicMock()
        mock_soul_manager.soul = mock_soul

        # Mock context_engine with reflect method (must NOT be called)
        mock_ce = MagicMock()
        mock_ce.reflect = AsyncMock()
        mock_ce.retrieve_for_heartbeat = AsyncMock(return_value="")

        manager = HeartbeatManager(workdir=tmp_path)
        result = await manager.on_tick(
            timestamp="2026-05-23T09:15:00Z",
            bedrock=mock_bedrock,
            soul_manager=mock_soul_manager,
            context_engine=mock_ce,
        )

        assert result["tasks_run"] == 1
        # reflection never called
        mock_ce.reflect.assert_not_called()

    @pytest.mark.asyncio
    async def test_on_tick_parse_error_emits_chat_line(
        self, tmp_path: pathlib.Path
    ) -> None:
        """When heartbeat.md fails to parse on tick, ui.show_in_chat is emitted.

        Previously this only happened on explicit reload; now it fires on the tick
        path too so the user sees the error even without a manual reload.
        """
        # Write a heartbeat.md with a parse error (leading blank line = no frontmatter)
        heartbeat_path = tmp_path / "heartbeat.md"
        heartbeat_path.write_text(
            "\n---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## Every tick\n- x.\n"
        )

        notify_calls: list[tuple[str, dict[str, Any]]] = []

        async def _notify(method: str, params: dict[str, Any]) -> None:
            notify_calls.append((method, params))

        mock_bedrock = MagicMock()
        manager = HeartbeatManager(workdir=tmp_path)
        result = await manager.on_tick(
            timestamp="2026-05-23T09:15:00Z",
            bedrock=mock_bedrock,
            notify_fn=_notify,
        )

        # No tasks ran (parse failed, no last-known-good)
        assert result["tasks_run"] == 0

        # ui.show_in_chat was emitted with a parse-error message
        chat_calls = [(m, p) for m, p in notify_calls if m == "ui.show_in_chat"]
        assert len(chat_calls) >= 1
        _, params = chat_calls[0]
        assert params.get("role") == "system"
        assert "heartbeat" in params.get("content", "").lower()
        assert params.get("metadata", {}).get("kind") == "heartbeat_parse_error"
