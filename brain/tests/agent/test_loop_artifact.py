"""Tests for the ui.show_artifact tool dispatch in agent/loop.py.

The model emits artifacts by calling the ui.show_artifact tool. The brain
intercepts Python-side:
  1. Validates UIShowArtifactParams (title, html, icon).
  2. Generates a UUIDv4 artifact_id.
  3. Emits a stream.artifact notification with the full payload.
  4. Returns {ok: true, artifact_id: <uuid>} to the model as the tool result.
  5. NEVER dispatches over Swift RPC for this tool.
"""
from __future__ import annotations

import json
import uuid as _uuid
from pathlib import Path
from typing import Any
from unittest.mock import MagicMock

import pytest

from echo_brain.agent.loop import run_turn
from echo_brain.context.episodic import EpisodicStore
from echo_brain.llm.bedrock import BedrockClient


# ---------------------------------------------------------------------------
# Helpers (copied minimal forms from test_loop.py)
# ---------------------------------------------------------------------------


class _NotifyCollector:
    def __init__(self) -> None:
        self.calls: list[tuple[str, dict[str, Any]]] = []

    async def __call__(self, method: str, params: dict[str, Any]) -> None:
        self.calls.append((method, params))

    def methods(self) -> list[str]:
        return [c[0] for c in self.calls]

    def params_for(self, method: str) -> list[dict[str, Any]]:
        return [c[1] for c in self.calls if c[0] == method]

    def count(self, method: str) -> int:
        return sum(1 for m, _ in self.calls if m == method)


def _make_store(tmp_path: Path) -> EpisodicStore:
    return EpisodicStore(path=tmp_path / "episodic.db")


def _text_events(*texts: str) -> list[dict[str, Any]]:
    return [
        {
            "contentBlockDelta": {
                "contentBlockIndex": 0,
                "delta": {"text": t},
            }
        }
        for t in texts
    ] + [{"messageStop": {"stopReason": "end_turn"}}]


def _tool_use_events(
    tool_name: str,
    tool_input: dict[str, Any],
    tool_use_id: str = "tu_artifact",
) -> list[dict[str, Any]]:
    return [
        {
            "contentBlockStart": {
                "contentBlockIndex": 1,
                "start": {
                    "toolUse": {
                        "toolUseId": tool_use_id,
                        "name": tool_name,
                    }
                },
            }
        },
        {
            "contentBlockDelta": {
                "contentBlockIndex": 1,
                "delta": {"toolUse": {"input": json.dumps(tool_input)}},
            }
        },
        {"contentBlockStop": {"contentBlockIndex": 1}},
        {"messageStop": {"stopReason": "tool_use"}},
    ]


def _scripted_bedrock(events_per_call: list[list[dict[str, Any]]]) -> BedrockClient:
    """Return a BedrockClient whose successive converse_stream calls yield each
    list in *events_per_call*.
    """
    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100

    call_idx = {"n": 0}

    async def _stream(*args: Any, **kwargs: Any) -> Any:
        async def _gen() -> Any:
            idx = call_idx["n"]
            call_idx["n"] += 1
            seq = events_per_call[idx] if idx < len(events_per_call) else _text_events("done")
            for evt in seq:
                yield evt

        return _gen()

    client.converse_stream = _stream
    return client  # type: ignore[return-value]


# ---------------------------------------------------------------------------
# Happy path: ui.show_artifact emits stream.artifact and returns {ok, id}
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_ui_show_artifact_emits_stream_artifact(tmp_path: Path) -> None:
    """A model toolUse for ui.show_artifact emits a stream.artifact notification."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    artifact_input = {
        "title": "KPI Dashboard",
        "html": (
            "<!doctype html><html><body>"
            "<h1>Daily KPIs</h1><p>Revenue: $123</p>"
            "</body></html>"
        ),
        "icon": "chart.bar",
    }

    bedrock = _scripted_bedrock(
        events_per_call=[
            _tool_use_events("ui.show_artifact", artifact_input),
            _text_events("Here is your dashboard."),
        ]
    )

    await run_turn(
        text="show me a dashboard",
        request_id="req-artifact-1",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=None,  # no Swift; the artifact path is Python-internal
    )

    # Exactly one stream.artifact emitted
    assert notify.count("stream.artifact") == 1
    payload = notify.params_for("stream.artifact")[0]
    assert payload["request_id"] == "req-artifact-1"
    assert payload["title"] == "KPI Dashboard"
    assert payload["icon"] == "chart.bar"
    assert payload["mime"] == "text/html"
    assert payload["schema_version"] == 1
    assert "<h1>Daily KPIs</h1>" in payload["html"]

    # artifact_id is a valid UUIDv4
    artifact_id = payload["artifact_id"]
    parsed = _uuid.UUID(artifact_id)
    assert parsed.version == 4

    # stream.tool_call and stream.tool_result were emitted
    assert "stream.tool_call" in notify.methods()
    assert "stream.tool_result" in notify.methods()

    # Exactly one stream.done
    assert notify.count("stream.done") == 1


@pytest.mark.asyncio
async def test_ui_show_artifact_tool_result_contains_ok_and_artifact_id(
    tmp_path: Path,
) -> None:
    """The model receives {ok: true, artifact_id: <uuid>} as the tool result."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    bedrock = _scripted_bedrock(
        events_per_call=[
            _tool_use_events(
                "ui.show_artifact",
                {"title": "Chart", "html": "<html></html>"},
            ),
            _text_events("done"),
        ]
    )

    await run_turn(
        text="show chart",
        request_id="req-artifact-2",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=None,
    )

    # The result was persisted to episodic as a tool turn whose content is the
    # JSON {ok, artifact_id} blob.
    turns = await store.last_n_turns(n=20)
    tool_turns = [t for t in turns if t.role == "tool"]
    assert tool_turns, "expected a tool turn in episodic memory"
    artifact_turns = [
        t for t in tool_turns if t.metadata and t.metadata.get("tool_name") == "ui.show_artifact"
    ]
    assert artifact_turns, "expected a ui.show_artifact tool turn"
    parsed = json.loads(artifact_turns[0].content)
    assert parsed["ok"] is True
    assert _uuid.UUID(parsed["artifact_id"]).version == 4
    assert artifact_turns[0].metadata.get("is_error") is False


@pytest.mark.asyncio
async def test_ui_show_artifact_does_not_dispatch_to_swift(tmp_path: Path) -> None:
    """The ui.show_artifact tool must NEVER call rpc_client.call(); it is a
    Python-internal intercept.
    """
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    rpc_call_counter = {"n": 0}

    class _FailingRPC:
        async def call(self, method: str, params: Any) -> Any:
            rpc_call_counter["n"] += 1
            raise AssertionError(
                f"ui.show_artifact must not dispatch over RPC; got call to {method!r}"
            )

    bedrock = _scripted_bedrock(
        events_per_call=[
            _tool_use_events(
                "ui.show_artifact",
                {"title": "T", "html": "<html></html>"},
            ),
            _text_events("ok"),
        ]
    )

    await run_turn(
        text="x",
        request_id="req-artifact-3",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=_FailingRPC(),
    )

    assert rpc_call_counter["n"] == 0
    assert notify.count("stream.artifact") == 1


# ---------------------------------------------------------------------------
# Validation: invalid params produce a model-facing error, no notification
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_ui_show_artifact_invalid_params_no_notification(tmp_path: Path) -> None:
    """Empty title (Pydantic min_length=1) → no stream.artifact emitted; the
    model sees an isError tool result with a 'invalid params' message.
    """
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    bedrock = _scripted_bedrock(
        events_per_call=[
            _tool_use_events(
                "ui.show_artifact",
                {"title": "", "html": "<html></html>"},  # invalid title
            ),
            _text_events("retry"),
        ]
    )

    await run_turn(
        text="x",
        request_id="req-artifact-bad",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=None,
    )

    # No stream.artifact emitted on invalid params
    assert notify.count("stream.artifact") == 0
    # stream.tool_call/result still emitted (the model gets feedback)
    assert "stream.tool_call" in notify.methods()
    assert "stream.tool_result" in notify.methods()
    # The persisted tool turn is marked is_error
    turns = await store.last_n_turns(n=20)
    artifact_turns = [
        t for t in turns
        if t.role == "tool" and t.metadata and t.metadata.get("tool_name") == "ui.show_artifact"
    ]
    assert artifact_turns
    assert artifact_turns[0].metadata.get("is_error") is True
    assert "invalid params" in artifact_turns[0].content.lower()


@pytest.mark.asyncio
async def test_ui_show_artifact_oversize_html_rejected(tmp_path: Path) -> None:
    """HTML over 262144 UTF-8 bytes → rejected at Pydantic validation."""
    store = _make_store(tmp_path)
    notify = _NotifyCollector()

    big_html = "<html>" + ("A" * 263_000) + "</html>"
    bedrock = _scripted_bedrock(
        events_per_call=[
            _tool_use_events(
                "ui.show_artifact",
                {"title": "Too big", "html": big_html},
            ),
            _text_events("oops"),
        ]
    )

    await run_turn(
        text="x",
        request_id="req-artifact-oversize",
        attachments=None,
        notify=notify,
        episodic=store,
        bedrock=bedrock,
        rpc_client=None,
    )

    assert notify.count("stream.artifact") == 0
