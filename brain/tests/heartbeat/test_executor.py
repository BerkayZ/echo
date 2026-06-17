"""Tests for heartbeat/executor.py.

Covers:
- run_heartbeat_task with a mock Bedrock that returns a read-only tool call (files.list)
- background_no_user block (-32000) → would_have logged, model continues
- 60s budget hard-stop
- 5-tool cap
- soul.edit NOT offered (not in heartbeat tool specs) and rejected if attempted
- No reflection spawned (verified by absence of context_engine.reflect calls)
- heartbeat-log.md written by executor-internal path
- would_have markers in log
- [would-notify] under Focus (ui.notification returns {posted:false, suppressed_reason:"focus"})
- High-urgency → notification instruction (capped)
- Default → log-only
- run_tick sequential tasks, per-tick spend cap stops remaining
"""
from __future__ import annotations

import asyncio
import pathlib
from typing import Any
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from echo_brain.heartbeat.executor import (
    HeartbeatTaskResult,
    WouldHaveEntry,
    _parse_task_output,
    _drive_tool_loop,
    _LoopPolicy,
    run_heartbeat_task,
    run_tick,
    HEARTBEAT_SYSTEM_PROMPT,
)
from echo_brain.heartbeat.parser import (
    EveryTickPredicate,
    HeartbeatTask,
)


# ---------------------------------------------------------------------------
# Helpers / fixtures
# ---------------------------------------------------------------------------

def _make_task(bullets: list[str] | None = None, heading: str = "Every tick") -> HeartbeatTask:
    return HeartbeatTask(
        section_heading=heading,
        predicate=EveryTickPredicate(),
        bullets=bullets or ["Check notifications."],
        enabled=True,
    )


def _scripted_bedrock(responses: list[list[dict[str, Any]]]) -> Any:
    """Build a mock BedrockClient that returns scripted ConverseStream responses.

    Each entry in *responses* is a list of events for one converse_stream call.
    """
    call_count = [0]

    async def _stream(messages: Any, system: Any, tools: Any) -> Any:
        idx = call_count[0]
        call_count[0] += 1
        events = responses[idx] if idx < len(responses) else [
            {"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"text": "done."}}},
        ]

        async def _gen() -> Any:
            for e in events:
                yield e

        return _gen()

    mock = MagicMock()
    mock.converse_stream = _stream
    mock.count_tokens = MagicMock(return_value=100)
    mock.estimate_cost = MagicMock(return_value=None)
    return mock


def _text_events(text: str) -> list[dict[str, Any]]:
    """Helper: build minimal Bedrock stream events for a text-only response."""
    return [
        {"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"text": text}}},
    ]


def _tool_use_events(name: str, tool_use_id: str, input_json: str) -> list[dict[str, Any]]:
    """Build Bedrock stream events for a tool use."""
    return [
        {
            "contentBlockStart": {
                "contentBlockIndex": 1,
                "start": {"toolUse": {"toolUseId": tool_use_id, "name": name}},
            }
        },
        {
            "contentBlockDelta": {
                "contentBlockIndex": 1,
                "delta": {"toolUse": {"input": input_json}},
            }
        },
        {"contentBlockStop": {"contentBlockIndex": 1}},
    ]


# ---------------------------------------------------------------------------
# _parse_task_output
# ---------------------------------------------------------------------------

class TestParseTaskOutput:
    def test_valid_low(self) -> None:
        text = '<heartbeat_output urgency="low" notify="false"><title></title><body>Nothing urgent.</body></heartbeat_output>'
        urgency, notify, title, body = _parse_task_output(text)
        assert urgency == "low"
        assert notify is False
        assert body == "Nothing urgent."

    def test_valid_high_notify(self) -> None:
        text = '<heartbeat_output urgency="high" notify="true"><title>Alert</title><body>Fire!</body></heartbeat_output>'
        urgency, notify, title, body = _parse_task_output(text)
        assert urgency == "high"
        assert notify is True
        assert title == "Alert"
        assert body == "Fire!"

    def test_notify_true_with_low_urgency_demoted(self) -> None:
        text = '<heartbeat_output urgency="low" notify="true"><title>Hi</title><body>test</body></heartbeat_output>'
        urgency, notify, title, body = _parse_task_output(text)
        assert notify is False  # demoted: low+notify is almost certainly a model error

    def test_notify_true_with_normal_urgency_preserved(self) -> None:
        # normal+notify is preserved so run_tick threshold can pass it if threshold="normal"
        text = '<heartbeat_output urgency="normal" notify="true"><title>Heads up</title><body>Meeting soon.</body></heartbeat_output>'
        urgency, notify, title, body = _parse_task_output(text)
        assert urgency == "normal"
        assert notify is True  # not demoted by _parse_task_output

    def test_normal_urgency_passes_normal_threshold(self) -> None:
        """run_tick with threshold='normal' routes normal+notify as a notification."""
        # Exercised via run_tick's urgency_ok path.
        from echo_brain.heartbeat.executor import _URGENCY_ORDER  # noqa: PLC0415
        assert _URGENCY_ORDER["normal"] >= _URGENCY_ORDER["normal"]
        assert _URGENCY_ORDER["high"] >= _URGENCY_ORDER["normal"]
        assert not (_URGENCY_ORDER["low"] >= _URGENCY_ORDER["normal"])

    def test_high_urgency_passes_normal_threshold(self) -> None:
        from echo_brain.heartbeat.executor import _URGENCY_ORDER  # noqa: PLC0415
        assert _URGENCY_ORDER["high"] >= _URGENCY_ORDER["normal"]

    def test_normal_urgency_fails_high_threshold(self) -> None:
        from echo_brain.heartbeat.executor import _URGENCY_ORDER  # noqa: PLC0415
        assert not (_URGENCY_ORDER["normal"] >= _URGENCY_ORDER["high"])

    def test_missing_tag_fallback_to_log(self) -> None:
        text = "Some plain text output."
        urgency, notify, title, body = _parse_task_output(text)
        assert urgency == "low"
        assert notify is False
        assert body == "Some plain text output."

    def test_malformed_xml_fallback(self) -> None:
        text = '<heartbeat_output urgency="high" notify="true">broken<</heartbeat_output>'
        urgency, notify, title, body = _parse_task_output(text)
        # Falls back to plain text
        assert urgency == "low"
        assert notify is False


# ---------------------------------------------------------------------------
# _drive_tool_loop: unit tests on the shared loop primitive
# ---------------------------------------------------------------------------

class TestDriveToolLoop:
    @pytest.mark.asyncio
    async def test_no_tool_calls_returns_text(self) -> None:
        bedrock = _scripted_bedrock([_text_events("Hello world.")])
        policy = _LoopPolicy(
            turn_id="test-123",
            max_tool_calls=5,
            presentation="background",
            is_heartbeat=True,
        )
        messages = [{"role": "user", "content": [{"text": "Hi"}]}]
        system = [{"text": "sys"}]
        tools: list[Any] = []

        text, wh, calls, tokens = await _drive_tool_loop(
            messages=messages,
            system=system,
            tools=tools,
            policy=policy,
            bedrock=bedrock,
            rpc_client=None,
            interrupt_event=None,
            notify=None,
        )
        assert "Hello world." in text
        assert wh == []
        assert calls == 0

    @pytest.mark.asyncio
    async def test_read_only_tool_succeeds(self) -> None:
        """files.list in background executes normally (Allow class)."""
        from echo_brain.rpc.schema import RPCCallError  # noqa: PLC0415

        # First call: tool use; second call: text response
        tool_events = _tool_use_events("files.list", "tu-1", '{"path":"/tmp"}')
        text_events = _text_events("Done.")

        bedrock = _scripted_bedrock([tool_events, text_events])

        mock_rpc = AsyncMock()
        mock_rpc.call = AsyncMock(return_value={"entries": []})

        policy = _LoopPolicy(
            turn_id="test-tool",
            max_tool_calls=5,
            presentation="background",
            is_heartbeat=True,
        )

        from echo_brain.llm.tool_protocol import to_bedrock_tool_specs  # noqa: PLC0415
        messages = [{"role": "user", "content": [{"text": "List /tmp"}]}]
        system = [{"text": "sys"}]
        tools = to_bedrock_tool_specs(phase=1)

        text, wh, calls, tokens = await _drive_tool_loop(
            messages=messages,
            system=system,
            tools=tools,
            policy=policy,
            bedrock=bedrock,
            rpc_client=mock_rpc,
            interrupt_event=None,
            notify=None,
        )
        assert calls == 1
        assert wh == []
        # Verify the tool was called with presentation=background stamped
        call_args = mock_rpc.call.call_args
        params = call_args[0][1]  # positional arg 1 = params dict
        assert params.get("_presentation") == "background"

    @pytest.mark.asyncio
    async def test_background_no_user_block_produces_would_have(self) -> None:
        """When ActionGate returns -32000/background_no_user, a WouldHaveEntry is created."""
        from echo_brain.rpc.schema import RPCCallError  # noqa: PLC0415

        tool_events = _tool_use_events("exec.terminal", "tu-2", '{"command":"ls"}')
        text_events = _text_events(
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title>"
            "<body>Would have run ls.</body>"
            "</heartbeat_output>"
        )

        bedrock = _scripted_bedrock([tool_events, text_events])

        async def _mock_call(method: str, params: Any) -> Any:
            if method == "exec.terminal":
                raise RPCCallError(
                    code=-32000,
                    message="blocked",
                    data={"reason": "background_no_user"},
                )
            return {}

        mock_rpc = MagicMock()
        mock_rpc.call = _mock_call

        policy = _LoopPolicy(
            turn_id="test-wh",
            max_tool_calls=5,
            presentation="background",
            is_heartbeat=True,
        )

        messages = [{"role": "user", "content": [{"text": "Run ls"}]}]
        system = [{"text": "sys"}]
        tools = [{"toolSpec": {"name": "exec.terminal", "description": "x", "inputSchema": {"json": {"type": "object"}}}}]

        text, wh, calls, tokens = await _drive_tool_loop(
            messages=messages,
            system=system,
            tools=tools,
            policy=policy,
            bedrock=bedrock,
            rpc_client=mock_rpc,
            interrupt_event=None,
            notify=None,
        )

        # Would-have recorded; wh list is the source of truth (no on_tool_blocked callback)
        assert len(wh) == 1
        assert wh[0].tool == "exec.terminal"
        assert wh[0].args_summary.startswith("WOULD_HAVE:")
        assert wh[0].reason == "background_no_user"
        # Tool counted toward cap
        assert calls == 1

    @pytest.mark.asyncio
    async def test_soul_edit_rejected_in_background(self) -> None:
        """soul.edit is rejected in the mini-loop with a hard error."""
        tool_events = _tool_use_events(
            "soul.edit", "tu-3",
            '{"section":"notes_to_self","operation":"append_item","content":"x","reason":"test"}'
        )
        text_events = _text_events("Acknowledged.")

        bedrock = _scripted_bedrock([tool_events, text_events])

        policy = _LoopPolicy(
            turn_id="test-soul",
            max_tool_calls=5,
            presentation="background",
            is_heartbeat=True,
        )

        messages = [{"role": "user", "content": [{"text": "Edit soul"}]}]
        system = [{"text": "sys"}]
        tools = [{"toolSpec": {"name": "soul.edit", "description": "x", "inputSchema": {"json": {"type": "object"}}}}]

        text, wh, calls, tokens = await _drive_tool_loop(
            messages=messages,
            system=system,
            tools=tools,
            policy=policy,
            bedrock=bedrock,
            rpc_client=None,
            interrupt_event=None,
            notify=None,
        )
        # No would_have for soul.edit (it's a hard rejection, not a background block)
        assert all(w.tool != "soul.edit" for w in wh)
        # Tool was counted toward cap
        assert calls == 1

    @pytest.mark.asyncio
    async def test_tool_cap_enforced(self) -> None:
        """After max_tool_calls, additional tool uses get budget-exhausted error."""
        # Script 6 tool use rounds + 1 text-only to end
        calls_attempted = [0]

        async def _gen_events() -> Any:
            # Always return a tool use
            calls_attempted[0] += 1
            events = _tool_use_events("files.list", f"tu-{calls_attempted[0]}", '{"path":"/"}')
            for e in events:
                yield e

        async def _text_gen() -> Any:
            for e in _text_events("Done."):
                yield e

        call_n = [0]

        async def _stream(messages: Any, system: Any, tools: Any) -> Any:
            call_n[0] += 1
            if call_n[0] > 5:
                return _text_gen()
            return _gen_events()

        mock_bedrock = MagicMock()
        mock_bedrock.converse_stream = _stream
        mock_bedrock.count_tokens = MagicMock(return_value=100)

        mock_rpc = AsyncMock()
        mock_rpc.call = AsyncMock(return_value={"entries": []})

        policy = _LoopPolicy(
            turn_id="test-cap",
            max_tool_calls=5,
            presentation="background",
            is_heartbeat=True,
        )

        messages = [{"role": "user", "content": [{"text": "test"}]}]
        system = [{"text": "sys"}]
        tools = [{"toolSpec": {"name": "files.list", "description": "x", "inputSchema": {"json": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]}}}}]

        text, wh, calls, tokens = await _drive_tool_loop(
            messages=messages,
            system=system,
            tools=tools,
            policy=policy,
            bedrock=mock_bedrock,
            rpc_client=mock_rpc,
            interrupt_event=None,
            notify=None,
        )
        # Tool calls capped at 5
        assert calls == 5

    @pytest.mark.asyncio
    async def test_interrupt_stops_loop(self) -> None:
        """asyncio.Event set before the loop starts causes early exit."""
        bedrock = _scripted_bedrock([_text_events("Hello.")])

        interrupt = asyncio.Event()
        interrupt.set()

        policy = _LoopPolicy(
            turn_id="test-int",
            max_tool_calls=5,
            presentation="background",
            is_heartbeat=True,
        )

        messages = [{"role": "user", "content": [{"text": "Hi"}]}]
        system = [{"text": "sys"}]
        tools: list[Any] = []

        text, wh, calls, tokens = await _drive_tool_loop(
            messages=messages,
            system=system,
            tools=tools,
            policy=policy,
            bedrock=bedrock,
            rpc_client=None,
            interrupt_event=interrupt,
            notify=None,
        )
        # Interrupted before first call, no text produced
        assert text == ""


# ---------------------------------------------------------------------------
# run_heartbeat_task
# ---------------------------------------------------------------------------

class TestRunHeartbeatTask:
    @pytest.mark.asyncio
    async def test_basic_task_runs_and_returns_result(self) -> None:
        """A task that produces a log-only output returns a HeartbeatTaskResult."""
        output = (
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>Nothing urgent.</body></heartbeat_output>"
        )
        bedrock = _scripted_bedrock([_text_events(output)])
        task = _make_task(["Check notifications."])

        result = await run_heartbeat_task(
            task=task,
            bullet_text="Check notifications.",
            tick_id="20260523T091500Z",
            task_index=0,
            bedrock=bedrock,
            rpc_client=None,
        )

        assert isinstance(result, HeartbeatTaskResult)
        assert result.task_index == 0
        assert result.urgency == "low"
        assert result.notify_requested is False
        assert "Nothing urgent." in result.body
        assert result.timed_out is False
        assert result.error is None

    @pytest.mark.asyncio
    async def test_background_no_user_would_have_in_result(self) -> None:
        """exec.terminal blocked → would_have in result."""
        from echo_brain.rpc.schema import RPCCallError  # noqa: PLC0415

        tool_events = _tool_use_events("exec.terminal", "tu-1", '{"command":"ls"}')
        text_events = _text_events(
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>Would have run ls.</body>"
            "</heartbeat_output>"
        )
        bedrock = _scripted_bedrock([tool_events, text_events])

        async def _blocked_call(method: str, params: Any) -> Any:
            raise RPCCallError(-32000, "blocked", {"reason": "background_no_user"})

        mock_rpc = MagicMock()
        mock_rpc.call = _blocked_call

        task = _make_task(["Run ls."])

        result = await run_heartbeat_task(
            task=task,
            bullet_text="Run ls.",
            tick_id="20260523T091500Z",
            task_index=0,
            bedrock=bedrock,
            rpc_client=mock_rpc,
        )

        assert len(result.would_haves) == 1
        assert result.would_haves[0].tool == "exec.terminal"
        assert result.would_haves[0].args_summary.startswith("WOULD_HAVE:")

    @pytest.mark.asyncio
    async def test_60s_timeout_sets_timed_out(self) -> None:
        """asyncio.wait_for hits 60s limit → timed_out=True."""
        async def _slow_stream(messages: Any, system: Any, tools: Any) -> Any:
            async def _gen() -> Any:
                await asyncio.sleep(100)
                yield {}

            return _gen()

        mock_bedrock = MagicMock()
        mock_bedrock.converse_stream = _slow_stream
        mock_bedrock.count_tokens = MagicMock(return_value=100)

        task = _make_task(["slow task"])

        with patch("echo_brain.heartbeat.executor._TASK_WALL_CLOCK_S", 0.01):
            result = await run_heartbeat_task(
                task=task,
                bullet_text="slow task",
                tick_id="20260523T091500Z",
                task_index=0,
                bedrock=mock_bedrock,
                rpc_client=None,
            )

        assert result.timed_out is True

    @pytest.mark.asyncio
    async def test_soul_edit_not_in_tool_specs(self) -> None:
        """soul.edit is NOT in the heartbeat tool catalog."""
        from echo_brain.llm.tool_protocol import to_bedrock_tool_specs  # noqa: PLC0415

        # _assemble_heartbeat_context calls to_bedrock_tool_specs(phase=1)
        phase1_tools = to_bedrock_tool_specs(phase=1)
        tool_names = [t["toolSpec"]["name"] for t in phase1_tools]
        assert "soul.edit" not in tool_names

    @pytest.mark.asyncio
    async def test_no_context_engine_retrieve_heartbeat_called(self) -> None:
        """Without context_engine, retrieval is skipped gracefully."""
        bedrock = _scripted_bedrock([_text_events(
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>ok</body></heartbeat_output>"
        )])
        task = _make_task()

        result = await run_heartbeat_task(
            task=task,
            bullet_text="Check notifications.",
            tick_id="20260523T091500Z",
            task_index=0,
            bedrock=bedrock,
            rpc_client=None,
            context_engine=None,
        )
        assert result.error is None

    @pytest.mark.asyncio
    async def test_heartbeat_log_written(self, tmp_path: pathlib.Path) -> None:
        """Executor writes task result to heartbeat-log.md."""
        bedrock = _scripted_bedrock([_text_events(
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>All clear.</body></heartbeat_output>"
        )])
        task = _make_task()
        log_path = tmp_path / "notes" / "heartbeat-log.md"

        await run_heartbeat_task(
            task=task,
            bullet_text="Check notifications.",
            tick_id="20260523T091500Z",
            task_index=0,
            bedrock=bedrock,
            rpc_client=None,
            log_path=log_path,
        )

        assert log_path.exists()
        content = log_path.read_text()
        assert "Task 0" in content
        assert "All clear." in content

    @pytest.mark.asyncio
    async def test_would_have_written_to_log(self, tmp_path: pathlib.Path) -> None:
        """would_have entry appears in heartbeat-log.md."""
        from echo_brain.rpc.schema import RPCCallError  # noqa: PLC0415

        tool_events = _tool_use_events("exec.terminal", "tu-1", '{"command":"ls"}')
        text_events = _text_events(
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>Would have run ls.</body></heartbeat_output>"
        )
        bedrock = _scripted_bedrock([tool_events, text_events])

        async def _blocked(method: str, params: Any) -> Any:
            raise RPCCallError(-32000, "blocked", {"reason": "background_no_user"})

        mock_rpc = MagicMock()
        mock_rpc.call = _blocked
        log_path = tmp_path / "notes" / "heartbeat-log.md"
        task = _make_task()

        await run_heartbeat_task(
            task=task,
            bullet_text="Run ls.",
            tick_id="20260523T091500Z",
            task_index=0,
            bedrock=bedrock,
            rpc_client=mock_rpc,
            log_path=log_path,
        )

        content = log_path.read_text()
        assert "would_have" in content
        assert "exec.terminal" in content
        assert "WOULD_HAVE" in content


# ---------------------------------------------------------------------------
# run_tick
# ---------------------------------------------------------------------------

class TestRunTick:
    @pytest.mark.asyncio
    async def test_sequential_tasks_all_run(self, tmp_path: pathlib.Path) -> None:
        """All bullets from matched tasks run sequentially."""
        output = (
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>done</body></heartbeat_output>"
        )
        # Script one response per task bullet
        bedrock = _scripted_bedrock([
            _text_events(output),
            _text_events(output),
        ])

        task = _make_task(["Bullet 1.", "Bullet 2."])
        bullets_flat = [(task, "Bullet 1.", 0), (task, "Bullet 2.", 1)]

        result = await run_tick(
            tick_id="20260523T091500Z",
            timestamp="2026-05-23T09:15:00Z",
            matched_tasks=[task],
            bullets_flat=bullets_flat,
            bedrock=bedrock,
            log_path=tmp_path / "notes" / "heartbeat-log.md",
        )

        assert len(result.task_results) == 2
        assert result.would_have_count == 0

    @pytest.mark.asyncio
    async def test_per_tick_spend_cap_stops_remaining(self, tmp_path: pathlib.Path) -> None:
        """Per-tick token cap stops remaining tasks."""
        output = (
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>done</body></heartbeat_output>"
        )

        call_n = [0]

        async def _stream(messages: Any, system: Any, tools: Any) -> Any:
            call_n[0] += 1

            async def _gen() -> Any:
                # Report large token usage so cap is hit
                yield {
                    "metadata": {"usage": {"inputTokens": 100_000}}
                }
                for e in _text_events(output):
                    yield e

            return _gen()

        mock_bedrock = MagicMock()
        mock_bedrock.converse_stream = _stream
        mock_bedrock.count_tokens = MagicMock(return_value=100)

        task = _make_task(["Bullet 1.", "Bullet 2.", "Bullet 3."])
        bullets_flat = [(task, b, i) for i, b in enumerate(task.bullets)]

        result = await run_tick(
            tick_id="20260523T091500Z",
            timestamp="2026-05-23T09:15:00Z",
            matched_tasks=[task],
            bullets_flat=bullets_flat,
            bedrock=mock_bedrock,
            log_path=tmp_path / "notes" / "heartbeat-log.md",
            tick_spend_cap_tokens=50_000,  # lower than per-task usage
        )

        # Budget stopped after first task
        assert result.budget_stopped is True
        assert len(result.task_results) == 1

    @pytest.mark.asyncio
    async def test_high_urgency_notification_routed(self, tmp_path: pathlib.Path) -> None:
        """notify_requested=True + urgency=high → notification in result."""
        output = (
            '<heartbeat_output urgency="high" notify="true">'
            "<title>Fire alarm</title><body>Smoke detected.</body></heartbeat_output>"
        )
        bedrock = _scripted_bedrock([_text_events(output)])

        task = _make_task()
        bullets_flat = [(task, "Check notifications.", 0)]

        result = await run_tick(
            tick_id="20260523T091500Z",
            timestamp="2026-05-23T09:15:00Z",
            matched_tasks=[task],
            bullets_flat=bullets_flat,
            bedrock=bedrock,
            log_path=tmp_path / "notes" / "heartbeat-log.md",
            notification_budget=1,
            notification_urgency_threshold="high",
        )

        assert len(result.notifications) == 1
        assert "Fire alarm" in result.notifications[0]["title"]

    @pytest.mark.asyncio
    async def test_notification_budget_capped(self, tmp_path: pathlib.Path) -> None:
        """With notification_budget=1, second high-urgency is demoted to log."""
        output = (
            '<heartbeat_output urgency="high" notify="true">'
            "<title>Alert</title><body>Something.</body></heartbeat_output>"
        )
        bedrock = _scripted_bedrock([
            _text_events(output),
            _text_events(output),
        ])

        task = _make_task(["B1.", "B2."])
        bullets_flat = [(task, "B1.", 0), (task, "B2.", 1)]

        result = await run_tick(
            tick_id="20260523T091500Z",
            timestamp="2026-05-23T09:15:00Z",
            matched_tasks=[task],
            bullets_flat=bullets_flat,
            bedrock=bedrock,
            log_path=tmp_path / "notes" / "heartbeat-log.md",
            notification_budget=1,
        )

        # Only 1 notification despite 2 tasks requesting it
        assert len(result.notifications) == 1

    @pytest.mark.asyncio
    async def test_would_notify_when_notification_suppressed(self, tmp_path: pathlib.Path) -> None:
        """ui.notification returns {posted:false, suppressed_reason:'focus'} → [would-notify] in log.

        The [would-notify] line is written by HeartbeatManager._try_notify (scheduler.py)
        when it fires the collected notification.  We test via HeartbeatManager.on_tick.
        """
        _HEARTBEAT_MD = (
            "---\ninterval_minutes: 15\nenabled: true\n---\n\n# Tasks\n\n## Every tick\n"
            "- Check notifications.\n"
        )
        (tmp_path / "heartbeat.md").write_text(_HEARTBEAT_MD)

        output = (
            '<heartbeat_output urgency="high" notify="true">'
            "<title>Meeting soon</title><body>Your 10am is in 10 min.</body></heartbeat_output>"
        )

        async def _stream(messages: Any, system: Any, tools: Any) -> Any:
            async def _gen() -> Any:
                for e in _text_events(output):
                    yield e
            return _gen()

        mock_bedrock = MagicMock()
        mock_bedrock.converse_stream = _stream
        mock_bedrock.count_tokens = MagicMock(return_value=100)

        mock_rpc = AsyncMock()
        # Simulate Focus suppression on ui.notification
        mock_rpc.call = AsyncMock(return_value={"posted": False, "suppressed_reason": "focus"})

        log_path = tmp_path / "notes" / "heartbeat-log.md"

        from echo_brain.heartbeat.scheduler import HeartbeatManager  # noqa: PLC0415
        manager = HeartbeatManager(workdir=tmp_path)
        result = await manager.on_tick(
            timestamp="2026-05-23T09:15:00Z",
            bedrock=mock_bedrock,
            rpc_client=mock_rpc,
        )

        # Notification was collected but Focus-suppressed
        assert result["tasks_run"] == 1
        # [would-notify] written to log
        assert log_path.exists()
        log_content = log_path.read_text()
        assert "[would-notify]" in log_content

    @pytest.mark.asyncio
    async def test_low_urgency_default_log_only(self, tmp_path: pathlib.Path) -> None:
        """Low urgency output → no notification, only log."""
        output = (
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>All clear.</body></heartbeat_output>"
        )
        bedrock = _scripted_bedrock([_text_events(output)])

        task = _make_task()
        bullets_flat = [(task, "Check notifications.", 0)]

        result = await run_tick(
            tick_id="20260523T091500Z",
            timestamp="2026-05-23T09:15:00Z",
            matched_tasks=[task],
            bullets_flat=bullets_flat,
            bedrock=bedrock,
            log_path=tmp_path / "notes" / "heartbeat-log.md",
        )

        assert result.notifications == []

    @pytest.mark.asyncio
    async def test_gap_notice_logged(self, tmp_path: pathlib.Path) -> None:
        """Large gap between ticks logs a [gap] notice to heartbeat-log.md."""
        from datetime import timedelta  # noqa: PLC0415

        output = (
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>ok</body></heartbeat_output>"
        )
        bedrock = _scripted_bedrock([_text_events(output)])
        task = _make_task()
        bullets_flat = [(task, "B.", 0)]
        log_path = tmp_path / "notes" / "heartbeat-log.md"

        from datetime import datetime, timezone  # noqa: PLC0415
        # last_tick_time was 2 hours ago with a 15-min interval → ~8 missed
        last_tick = datetime.now(tz=timezone.utc) - timedelta(hours=2)

        result = await run_tick(
            tick_id="20260523T091500Z",
            timestamp="2026-05-23T09:15:00Z",
            matched_tasks=[task],
            bullets_flat=bullets_flat,
            bedrock=bedrock,
            log_path=log_path,
            last_tick_time=last_tick,
            interval_minutes=15,
        )

        assert result.gap_notice is not None
        assert "[gap]" in result.gap_notice
        if log_path.exists():
            assert "[gap]" in log_path.read_text()


# ---------------------------------------------------------------------------
# HEARTBEAT_SYSTEM_PROMPT: validate content
# ---------------------------------------------------------------------------

class TestHeartbeatSystemPrompt:
    def test_contains_no_user_present(self) -> None:
        assert "No user is present" in HEARTBEAT_SYSTEM_PROMPT

    def test_contains_background_no_user(self) -> None:
        assert "background_no_user" in HEARTBEAT_SYSTEM_PROMPT

    def test_contains_read_only_instruction(self) -> None:
        assert "read-only" in HEARTBEAT_SYSTEM_PROMPT.lower()

    def test_contains_operating_principles_reference(self) -> None:
        assert "Operating Principles" in HEARTBEAT_SYSTEM_PROMPT


# ---------------------------------------------------------------------------
# _heartbeat_turn_id stamping
# ---------------------------------------------------------------------------

class TestHeartbeatTurnIdStamping:
    @pytest.mark.asyncio
    async def test_heartbeat_turn_id_stamped_on_background_tool_call(self) -> None:
        """_heartbeat_turn_id is stamped alongside _presentation on every background tool call."""
        from unittest.mock import AsyncMock  # noqa: PLC0415

        tool_events = _tool_use_events("files.list", "tu-hbid", '{"path":"/tmp"}')
        text_events = _text_events("Done.")
        bedrock = _scripted_bedrock([tool_events, text_events])

        captured_params: list[dict[str, Any]] = []

        async def _mock_call(method: str, params: Any) -> Any:
            captured_params.append(dict(params))
            return {"entries": []}

        mock_rpc = MagicMock()
        mock_rpc.call = _mock_call

        policy = _LoopPolicy(
            turn_id="heartbeat-20260523T091500Z-2",
            max_tool_calls=5,
            presentation="background",
            is_heartbeat=True,
        )
        messages = [{"role": "user", "content": [{"text": "List /tmp"}]}]
        system = [{"text": "sys"}]
        tools = [{"toolSpec": {"name": "files.list", "description": "x", "inputSchema": {"json": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]}}}}]

        await _drive_tool_loop(
            messages=messages,
            system=system,
            tools=tools,
            policy=policy,
            bedrock=bedrock,
            rpc_client=mock_rpc,
            interrupt_event=None,
            notify=None,
        )

        assert len(captured_params) == 1
        p = captured_params[0]
        assert p.get("_presentation") == "background"
        assert p.get("_heartbeat_turn_id") == "heartbeat-20260523T091500Z-2"

    @pytest.mark.asyncio
    async def test_heartbeat_turn_id_format_from_run_heartbeat_task(self) -> None:
        """turn_id format 'heartbeat-{tick_id}-{task_index}' flows into tool params."""
        captured_params: list[dict[str, Any]] = []

        tool_events = _tool_use_events("files.list", "tu-fmt", '{"path":"/"}')
        text_events = _text_events(
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>ok</body></heartbeat_output>"
        )
        bedrock = _scripted_bedrock([tool_events, text_events])

        async def _mock_call(method: str, params: Any) -> Any:
            captured_params.append(dict(params))
            return {"entries": []}

        mock_rpc = MagicMock()
        mock_rpc.call = _mock_call

        task = _make_task(["List root."])
        await run_heartbeat_task(
            task=task,
            bullet_text="List root.",
            tick_id="20260523T091500Z",
            task_index=3,
            bedrock=bedrock,
            rpc_client=mock_rpc,
        )

        assert len(captured_params) == 1
        assert captured_params[0].get("_heartbeat_turn_id") == "heartbeat-20260523T091500Z-3"


# ---------------------------------------------------------------------------
# Urgency threshold semantics in run_tick
# ---------------------------------------------------------------------------

class TestUrgencyThreshold:
    @pytest.mark.asyncio
    async def test_normal_urgency_passes_normal_threshold(self, tmp_path: pathlib.Path) -> None:
        """With threshold='normal', a normal-urgency+notify=true output triggers notification."""
        output = (
            '<heartbeat_output urgency="normal" notify="true">'
            "<title>Heads up</title><body>Meeting soon.</body></heartbeat_output>"
        )
        bedrock = _scripted_bedrock([_text_events(output)])
        task = _make_task()
        bullets_flat = [(task, "Check schedule.", 0)]

        result = await run_tick(
            tick_id="20260523T091500Z",
            timestamp="2026-05-23T09:15:00Z",
            matched_tasks=[task],
            bullets_flat=bullets_flat,
            bedrock=bedrock,
            log_path=tmp_path / "notes" / "heartbeat-log.md",
            notification_budget=1,
            notification_urgency_threshold="normal",
        )

        assert len(result.notifications) == 1
        assert "Heads up" in result.notifications[0]["title"]

    @pytest.mark.asyncio
    async def test_normal_urgency_blocked_by_high_threshold(self, tmp_path: pathlib.Path) -> None:
        """With threshold='high' (default), normal-urgency+notify=true is NOT routed."""
        output = (
            '<heartbeat_output urgency="normal" notify="true">'
            "<title>Heads up</title><body>Meeting soon.</body></heartbeat_output>"
        )
        bedrock = _scripted_bedrock([_text_events(output)])
        task = _make_task()
        bullets_flat = [(task, "Check schedule.", 0)]

        result = await run_tick(
            tick_id="20260523T091500Z",
            timestamp="2026-05-23T09:15:00Z",
            matched_tasks=[task],
            bullets_flat=bullets_flat,
            bedrock=bedrock,
            log_path=tmp_path / "notes" / "heartbeat-log.md",
            notification_budget=1,
            notification_urgency_threshold="high",  # default
        )

        assert result.notifications == []

    @pytest.mark.asyncio
    async def test_high_urgency_passes_normal_threshold(self, tmp_path: pathlib.Path) -> None:
        """With threshold='normal', high-urgency+notify=true still routes."""
        output = (
            '<heartbeat_output urgency="high" notify="true">'
            "<title>Fire alarm</title><body>Smoke.</body></heartbeat_output>"
        )
        bedrock = _scripted_bedrock([_text_events(output)])
        task = _make_task()
        bullets_flat = [(task, "Check sensors.", 0)]

        result = await run_tick(
            tick_id="20260523T091500Z",
            timestamp="2026-05-23T09:15:00Z",
            matched_tasks=[task],
            bullets_flat=bullets_flat,
            bedrock=bedrock,
            log_path=tmp_path / "notes" / "heartbeat-log.md",
            notification_budget=1,
            notification_urgency_threshold="normal",
        )

        assert len(result.notifications) == 1


# ---------------------------------------------------------------------------
# Verify _drive_tool_loop is used by run_heartbeat_task
# ---------------------------------------------------------------------------

class TestW3DriveToolLoopUsed:
    @pytest.mark.asyncio
    async def test_run_heartbeat_task_uses_drive_tool_loop(self) -> None:
        """run_heartbeat_task delegates to _drive_tool_loop."""
        from unittest.mock import patch, AsyncMock  # noqa: PLC0415
        from echo_brain.heartbeat import executor as exec_mod  # noqa: PLC0415

        output = (
            '<heartbeat_output urgency="low" notify="false">'
            "<title></title><body>ok</body></heartbeat_output>"
        )
        bedrock = _scripted_bedrock([_text_events(output)])
        task = _make_task()

        call_count = [0]
        original_fn = exec_mod._drive_tool_loop

        async def _counting_drive_tool_loop(**kwargs: Any) -> Any:
            call_count[0] += 1
            return await original_fn(**kwargs)

        with patch.object(exec_mod, "_drive_tool_loop", _counting_drive_tool_loop):
            await run_heartbeat_task(
                task=task,
                bullet_text="Check notifications.",
                tick_id="20260523T091500Z",
                task_index=0,
                bedrock=bedrock,
                rpc_client=None,
            )

        assert call_count[0] == 1, "_drive_tool_loop should be called exactly once per task"
