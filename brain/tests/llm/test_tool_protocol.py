"""Tests for echo_brain.llm.tool_protocol.

Coverage:
- to_bedrock_tool_specs returns all 3 tools with correct shape (phase=1).
- phase=2 returns 10 tools (3 read-only + 7 action).
- additionalProperties: false present on each schema.
- ToolStreamAccumulator: accumulates fragmented tool input correctly.
- ToolStreamAccumulator: text deltas emitted correctly.
- ToolStreamAccumulator: malformed JSON yields empty input dict.
- make_tool_result_block shape and status field.
- to_bedrock_tool_result round-trip.
- truncate_for_model: files.read head+tail+sentinel when > 36KB.
- truncate_for_model: files.read passthrough when <= 36KB.
- truncate_for_model: files.list truncation + omitted count.
- truncate_for_model: screen.capture strips to path+dimensions only.
- truncate_for_model: screen.get_ax_tree capped at 100KB.
- truncate_for_model: screen.analyze strips to screenshot_path + ax_tree.
- truncate_for_model: exec.terminal/exec.js stdout+stderr capped at 32KB.
- truncate_for_model: input.execute_macro passthrough.
- truncate_for_model: files.edit/files.write passthrough.
- truncate_for_ui produces ≤512 char summary.
- parse_tool_use detects contentBlock toolUse event.
"""
from __future__ import annotations

import json
from typing import Any

import pytest

from echo_brain.llm.tool_protocol import (
    TextDelta,
    ToolResult,
    ToolStreamAccumulator,
    ToolUse,
    make_tool_result_block,
    parse_tool_use,
    to_bedrock_tool_result,
    to_bedrock_tool_specs,
    truncate_for_model,
    truncate_for_ui,
)


# ---------------------------------------------------------------------------
# to_bedrock_tool_specs
# ---------------------------------------------------------------------------


def test_phase1_returns_three_tools() -> None:
    specs = to_bedrock_tool_specs(phase=1)
    assert len(specs) == 3


def test_accumulator_canonicalizes_wire_tool_name() -> None:
    """When Bedrock streams a toolUse with the wire (underscored) name, the
    accumulator yields a ToolUse with the canonical dotted name so the
    internal dispatcher keeps working.

    Regression: before the fix the wire name leaked through and the dispatcher
    (which dispatches by canonical name) could not match the tool.
    """
    from echo_brain.llm.tool_protocol import ToolStreamAccumulator, ToolUse

    acc = ToolStreamAccumulator()
    events = [
        {
            "contentBlockStart": {
                "contentBlockIndex": 0,
                "start": {
                    "toolUse": {
                        # Bedrock echoes the wire form (no dot).
                        "toolUseId": "tu_test",
                        "name": "screen_get_ax_tree",
                    }
                },
            }
        },
        {
            "contentBlockDelta": {
                "contentBlockIndex": 0,
                "delta": {"toolUse": {"input": "{}"}},
            }
        },
        {"contentBlockStop": {"contentBlockIndex": 0}},
    ]
    results: list[Any] = []
    for e in events:
        results.extend(acc.feed(e))
    tool_uses = [r for r in results if isinstance(r, ToolUse)]
    assert len(tool_uses) == 1
    # Round-tripped to the canonical dotted form for internal dispatch.
    assert tool_uses[0].name == "screen.get_ax_tree"


def test_to_bedrock_tool_use_block_uses_wire_name() -> None:
    """The history echo helper must emit the wire (underscored) name so that
    Bedrock can match the prior assistant turn against the tool spec list on
    the next ConverseStream call.
    """
    from echo_brain.llm.tool_protocol import ToolUse, to_bedrock_tool_use_block

    tu = ToolUse(tool_use_id="tu_1", name="files.read", input={"path": "/x"})
    block = to_bedrock_tool_use_block(tu)
    assert block == {
        "toolUseId": "tu_1",
        "name": "files_read",
        "input": {"path": "/x"},
    }


def test_tool_names_correct() -> None:
    # Bedrock's Converse API rejects toolSpec.name containing "." (must match
    # [a-zA-Z0-9_-]+), so tool names go on the wire with "." rewritten to "_".
    # The canonical dotted form is restored on the inbound side.
    specs = to_bedrock_tool_specs()
    names = [s["toolSpec"]["name"] for s in specs]
    assert "screen_capture" in names
    assert "files_read" in names
    assert "files_list" in names
    # Hard contract: no dot ever crosses the wire.
    for n in names:
        assert "." not in n, f"tool name {n!r} contains a dot; Bedrock will reject"


def test_each_spec_has_tool_spec_key() -> None:
    for spec in to_bedrock_tool_specs():
        assert "toolSpec" in spec
        ts = spec["toolSpec"]
        assert "name" in ts
        assert "description" in ts
        assert "inputSchema" in ts
        assert "json" in ts["inputSchema"]


def test_additional_properties_false_on_all_tools() -> None:
    """additionalProperties: false must be on every top-level inputSchema.json."""
    for spec in to_bedrock_tool_specs():
        schema = spec["toolSpec"]["inputSchema"]["json"]
        assert schema.get("additionalProperties") is False, (
            f"Tool {spec['toolSpec']['name']} missing additionalProperties:false"
        )


def test_files_read_required_path() -> None:
    spec = next(
        s for s in to_bedrock_tool_specs() if s["toolSpec"]["name"] == "files_read"
    )
    schema = spec["toolSpec"]["inputSchema"]["json"]
    assert "path" in schema.get("required", [])


def test_files_list_required_path() -> None:
    spec = next(
        s for s in to_bedrock_tool_specs() if s["toolSpec"]["name"] == "files_list"
    )
    schema = spec["toolSpec"]["inputSchema"]["json"]
    assert "path" in schema.get("required", [])


def test_phase0_returns_empty() -> None:
    assert to_bedrock_tool_specs(phase=0) == []


# ---------------------------------------------------------------------------
# ToolStreamAccumulator: text delta
# ---------------------------------------------------------------------------


def test_accumulator_text_delta() -> None:
    acc = ToolStreamAccumulator()

    events = [
        {"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"text": "Hello"}}},
        {"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"text": " world"}}},
    ]
    results: list[Any] = []
    for e in events:
        results.extend(acc.feed(e))

    text_deltas = [r for r in results if isinstance(r, TextDelta)]
    assert len(text_deltas) == 2
    assert text_deltas[0].text == "Hello"
    assert text_deltas[1].text == " world"


# ---------------------------------------------------------------------------
# ToolStreamAccumulator: tool use accumulation
# ---------------------------------------------------------------------------


def test_accumulator_tool_use_complete() -> None:
    acc = ToolStreamAccumulator()

    events = [
        {
            "contentBlockStart": {
                "contentBlockIndex": 1,
                "start": {
                    "toolUse": {
                        "toolUseId": "tu_abc",
                        "name": "files.read",
                    }
                },
            }
        },
        {
            "contentBlockDelta": {
                "contentBlockIndex": 1,
                "delta": {"toolUse": {"input": '{"path": "/tmp/'}},
            }
        },
        {
            "contentBlockDelta": {
                "contentBlockIndex": 1,
                "delta": {"toolUse": {"input": 'foo.txt"}'}},
            }
        },
        {"contentBlockStop": {"contentBlockIndex": 1}},
    ]

    results: list[Any] = []
    for e in events:
        results.extend(acc.feed(e))

    tool_uses = [r for r in results if isinstance(r, ToolUse)]
    assert len(tool_uses) == 1
    tu = tool_uses[0]
    assert tu.tool_use_id == "tu_abc"
    assert tu.name == "files.read"
    assert tu.input == {"path": "/tmp/foo.txt"}


def test_accumulator_malformed_json_yields_empty_input() -> None:
    acc = ToolStreamAccumulator()

    events = [
        {
            "contentBlockStart": {
                "contentBlockIndex": 0,
                "start": {"toolUse": {"toolUseId": "tu_bad", "name": "files.list"}},
            }
        },
        {
            "contentBlockDelta": {
                "contentBlockIndex": 0,
                "delta": {"toolUse": {"input": "NOT_VALID_JSON"}},
            }
        },
        {"contentBlockStop": {"contentBlockIndex": 0}},
    ]

    results: list[Any] = []
    for e in events:
        results.extend(acc.feed(e))

    tool_uses = [r for r in results if isinstance(r, ToolUse)]
    assert len(tool_uses) == 1
    assert tool_uses[0].input == {}


def test_accumulator_multiple_content_blocks() -> None:
    """Text block and tool block can coexist in one stream."""
    acc = ToolStreamAccumulator()

    events = [
        # Text block at index 0
        {"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"text": "I'll read that file."}}},
        # Tool block at index 1
        {
            "contentBlockStart": {
                "contentBlockIndex": 1,
                "start": {"toolUse": {"toolUseId": "tu_1", "name": "files.read"}},
            }
        },
        {
            "contentBlockDelta": {
                "contentBlockIndex": 1,
                "delta": {"toolUse": {"input": '{"path":"/etc/hosts"}'}},
            }
        },
        {"contentBlockStop": {"contentBlockIndex": 1}},
        {"contentBlockStop": {"contentBlockIndex": 0}},
    ]

    results: list[Any] = []
    for e in events:
        results.extend(acc.feed(e))

    text_deltas = [r for r in results if isinstance(r, TextDelta)]
    tool_uses = [r for r in results if isinstance(r, ToolUse)]

    assert len(text_deltas) == 1
    assert text_deltas[0].text == "I'll read that file."
    assert len(tool_uses) == 1
    assert tool_uses[0].input == {"path": "/etc/hosts"}


# ---------------------------------------------------------------------------
# make_tool_result_block + to_bedrock_tool_result
# ---------------------------------------------------------------------------


def test_make_tool_result_block_success_shape() -> None:
    block = make_tool_result_block("tu_123", "file contents", is_error=False)
    assert block == {
        "toolResult": {
            "toolUseId": "tu_123",
            "content": [{"text": "file contents"}],
            "status": "success",
        }
    }


def test_make_tool_result_block_error_shape() -> None:
    block = make_tool_result_block("tu_456", "error: timeout", is_error=True)
    assert block["toolResult"]["status"] == "error"
    assert block["toolResult"]["content"][0]["text"] == "error: timeout"


def test_to_bedrock_tool_result_roundtrip() -> None:
    tr = ToolResult(tool_use_id="tu_789", content="some result", is_error=False)
    block = to_bedrock_tool_result(tr)
    assert block["toolResult"]["toolUseId"] == "tu_789"
    assert block["toolResult"]["content"][0]["text"] == "some result"
    assert block["toolResult"]["status"] == "success"


# ---------------------------------------------------------------------------
# parse_tool_use
# ---------------------------------------------------------------------------


def test_parse_tool_use_content_block_event() -> None:
    event = {
        "contentBlock": {
            "toolUse": {
                "toolUseId": "tu_x",
                "name": "screen.capture",
                "input": {"format": "png"},
            }
        }
    }
    tu = parse_tool_use(event)
    assert tu is not None
    assert tu.name == "screen.capture"
    assert tu.input == {"format": "png"}


def test_parse_tool_use_returns_none_for_non_tool_event() -> None:
    event = {"contentBlockDelta": {"delta": {"text": "hello"}}}
    assert parse_tool_use(event) is None


# ---------------------------------------------------------------------------
# truncate_for_model: files.read
# ---------------------------------------------------------------------------


def test_files_read_passthrough_when_small() -> None:
    content = "hello world"
    result = truncate_for_model("files.read", {"content": content})
    assert result["text"] == content


def test_files_read_truncates_at_36kb() -> None:
    """Content > 36KB gets head 32KB + sentinel + tail 4KB."""
    # 40KB of 'a'
    content = "a" * (40 * 1024)
    result = truncate_for_model("files.read", {"content": content})
    text = result["text"]

    assert "---[truncated," in text
    assert "more bytes]---" in text
    # Head is first 32KB worth (32768 chars of 'a')
    assert text.startswith("a" * 32768)
    # Tail is last 4KB worth
    assert text.endswith("a" * 4096)


def test_files_read_sentinel_contains_byte_count() -> None:
    content = "x" * (40 * 1024)
    result = truncate_for_model("files.read", {"content": content})
    # 40KB - 32KB head - 4KB tail = 4KB omitted
    assert "4096 more bytes" in result["text"]


def test_files_read_exact_36kb_no_truncation() -> None:
    content = "b" * (36 * 1024)
    result = truncate_for_model("files.read", {"content": content})
    assert "truncated" not in result["text"]
    assert result["text"] == content


# ---------------------------------------------------------------------------
# truncate_for_model: files.list
# ---------------------------------------------------------------------------


def _make_entries(n: int) -> list[dict[str, Any]]:
    return [{"name": f"file_{i:04d}.txt", "type": "file", "size": 1234} for i in range(n)]


def test_files_list_passthrough_when_small() -> None:
    entries = _make_entries(5)
    result = truncate_for_model("files.list", {"entries": entries})
    parsed = json.loads(result["text"])
    assert parsed == entries


def test_files_list_truncates_at_16kb() -> None:
    # Each entry is ~50 chars serialised; 16KB / 50 = ~320 entries
    # Use 1000 entries to ensure truncation
    entries = _make_entries(1000)
    result = truncate_for_model("files.list", {"entries": entries})
    parsed = json.loads(result["text"])

    assert isinstance(parsed, dict)
    assert parsed["truncated"] is True
    assert parsed["omitted"] > 0
    assert len(parsed["entries"]) < 1000


def test_files_list_omitted_count_correct() -> None:
    entries = _make_entries(1000)
    result = truncate_for_model("files.list", {"entries": entries})
    parsed = json.loads(result["text"])
    total = len(parsed["entries"]) + parsed["omitted"]
    assert total == 1000


# ---------------------------------------------------------------------------
# truncate_for_model: screen.capture
# ---------------------------------------------------------------------------


def test_screen_capture_only_path_dims() -> None:
    rpc_result = {
        "path": "/tmp/screenshot_123.png",
        "width": 2560,
        "height": 1600,
        "raw_bytes": "AABBCC",  # should be stripped
        "extra_field": True,
    }
    result = truncate_for_model("screen.capture", rpc_result)
    parsed = json.loads(result["text"])
    assert "path" in parsed
    assert "width" in parsed
    assert "height" in parsed
    assert "raw_bytes" not in parsed
    assert "extra_field" not in parsed


def test_screen_capture_result_shape() -> None:
    result = truncate_for_model(
        "screen.capture",
        {"path": "/cache/sc.png", "width": 1920, "height": 1080},
    )
    parsed = json.loads(result["text"])
    assert parsed == {"path": "/cache/sc.png", "width": 1920, "height": 1080}


# ---------------------------------------------------------------------------
# truncate_for_ui
# ---------------------------------------------------------------------------


def test_truncate_for_ui_max_512_chars() -> None:
    # Even with a huge path, UI summary must be ≤ 512 chars
    huge_path = "/very/long/path/" + "x" * 1000
    summary = truncate_for_ui("files.read", {"path": huge_path, "content": "hi"})
    assert len(summary) <= 512


def test_truncate_for_ui_screen_capture_format() -> None:
    summary = truncate_for_ui(
        "screen.capture",
        {"path": "/tmp/sc.png", "width": 1920, "height": 1080},
    )
    assert "screen.capture" in summary
    assert "1920" in summary
    assert "1080" in summary


def test_truncate_for_ui_files_list_count() -> None:
    entries = _make_entries(17)
    summary = truncate_for_ui("files.list", {"entries": entries})
    assert "17" in summary
    assert "files.list" in summary


# ---------------------------------------------------------------------------
# phase=2: to_bedrock_tool_specs(phase=2) returns 10 tools
# ---------------------------------------------------------------------------


_ACTION_TOOL_NAMES = {
    # Wire names (Bedrock-safe form: dots → underscores).
    "screen_capture",
    "files_read",
    "files_list",
    "screen_get_ax_tree",
    "screen_analyze",
    "input_execute_macro",
    "exec_terminal",
    "exec_js",
    "files_edit",
    "files_write",
}


def test_phase2_returns_ten_tools() -> None:
    specs = to_bedrock_tool_specs(phase=2)
    assert len(specs) == 10


def test_phase2_includes_all_phase1_tools() -> None:
    specs = to_bedrock_tool_specs(phase=2)
    names = {s["toolSpec"]["name"] for s in specs}
    assert {"screen_capture", "files_read", "files_list"}.issubset(names)


def test_phase2_tool_names_correct() -> None:
    specs = to_bedrock_tool_specs(phase=2)
    names = {s["toolSpec"]["name"] for s in specs}
    assert names == _ACTION_TOOL_NAMES


def test_phase2_additional_properties_false_on_all() -> None:
    """additionalProperties: false must be on every phase=2 schema."""
    for spec in to_bedrock_tool_specs(phase=2):
        schema = spec["toolSpec"]["inputSchema"]["json"]
        assert schema.get("additionalProperties") is False, (
            f"Tool {spec['toolSpec']['name']} missing additionalProperties:false"
        )


def test_exec_terminal_required_command() -> None:
    spec = next(
        s for s in to_bedrock_tool_specs(phase=2)
        if s["toolSpec"]["name"] == "exec_terminal"
    )
    schema = spec["toolSpec"]["inputSchema"]["json"]
    assert "command" in schema.get("required", [])


def test_exec_js_required_code() -> None:
    spec = next(
        s for s in to_bedrock_tool_specs(phase=2)
        if s["toolSpec"]["name"] == "exec_js"
    )
    schema = spec["toolSpec"]["inputSchema"]["json"]
    assert "code" in schema.get("required", [])


def test_files_edit_required_fields() -> None:
    spec = next(
        s for s in to_bedrock_tool_specs(phase=2)
        if s["toolSpec"]["name"] == "files_edit"
    )
    schema = spec["toolSpec"]["inputSchema"]["json"]
    assert "path" in schema.get("required", [])
    assert "edits" in schema.get("required", [])


def test_files_write_required_fields() -> None:
    spec = next(
        s for s in to_bedrock_tool_specs(phase=2)
        if s["toolSpec"]["name"] == "files_write"
    )
    schema = spec["toolSpec"]["inputSchema"]["json"]
    required = schema.get("required", [])
    assert "path" in required
    assert "content" in required
    assert "mode" in required


def test_files_write_mode_enum() -> None:
    spec = next(
        s for s in to_bedrock_tool_specs(phase=2)
        if s["toolSpec"]["name"] == "files_write"
    )
    schema = spec["toolSpec"]["inputSchema"]["json"]
    mode_enum = schema["properties"]["mode"].get("enum", [])
    assert set(mode_enum) == {"create", "overwrite", "append"}


def test_input_execute_macro_steps_max_items() -> None:
    spec = next(
        s for s in to_bedrock_tool_specs(phase=2)
        if s["toolSpec"]["name"] == "input_execute_macro"
    )
    schema = spec["toolSpec"]["inputSchema"]["json"]
    assert schema["properties"]["steps"].get("maxItems") == 50


def test_phase1_unchanged_by_phase2() -> None:
    """Read-only specs must not be mutated when phase=2 is called."""
    phase1 = to_bedrock_tool_specs(phase=1)
    _phase2 = to_bedrock_tool_specs(phase=2)
    assert len(phase1) == 3  # still 3 after phase=2 call


# ---------------------------------------------------------------------------
# UI tools: ui.show_artifact, ui.ask_user, ui.notification
# ---------------------------------------------------------------------------


_UI_WIRE_NAMES = {
    "ui_show_artifact",
    "ui_ask_user",
    "ui_notification",
}


def test_phase7_includes_three_ui_tools() -> None:
    specs = to_bedrock_tool_specs(phase=7)
    names = {s["toolSpec"]["name"] for s in specs}
    assert _UI_WIRE_NAMES.issubset(names), (
        f"phase=7 is missing one or more UI tools; got {sorted(names)}"
    )


def test_phase7_supersets_phase4() -> None:
    phase4 = {s["toolSpec"]["name"] for s in to_bedrock_tool_specs(phase=4)}
    phase7 = {s["toolSpec"]["name"] for s in to_bedrock_tool_specs(phase=7)}
    assert phase4.issubset(phase7)
    # phase=7 = phase=4 set + 3 UI tools
    assert len(phase7) == len(phase4) + 3


def test_phase7_ui_tools_additional_properties_false() -> None:
    """Each new UI tool must declare additionalProperties: false."""
    specs = to_bedrock_tool_specs(phase=7)
    for spec in specs:
        if spec["toolSpec"]["name"] in _UI_WIRE_NAMES:
            schema = spec["toolSpec"]["inputSchema"]["json"]
            assert schema.get("additionalProperties") is False, (
                f"{spec['toolSpec']['name']} missing additionalProperties:false"
            )


def test_phase7_ui_show_artifact_required_fields() -> None:
    spec = next(
        s for s in to_bedrock_tool_specs(phase=7)
        if s["toolSpec"]["name"] == "ui_show_artifact"
    )
    schema = spec["toolSpec"]["inputSchema"]["json"]
    required = schema.get("required", [])
    assert "title" in required
    assert "html" in required
    # icon is optional
    assert "icon" not in required
    # Field bounds
    assert schema["properties"]["title"].get("minLength") == 1
    assert schema["properties"]["title"].get("maxLength") == 80


def test_phase7_ui_ask_user_required_fields_and_enum() -> None:
    spec = next(
        s for s in to_bedrock_tool_specs(phase=7)
        if s["toolSpec"]["name"] == "ui_ask_user"
    )
    schema = spec["toolSpec"]["inputSchema"]["json"]
    required = schema.get("required", [])
    assert "prompt" in required
    assert "kind" in required
    kind_enum = schema["properties"]["kind"].get("enum", [])
    assert set(kind_enum) == {"text", "multiline", "choice"}


def test_phase7_ui_notification_required_fields_and_enum() -> None:
    spec = next(
        s for s in to_bedrock_tool_specs(phase=7)
        if s["toolSpec"]["name"] == "ui_notification"
    )
    schema = spec["toolSpec"]["inputSchema"]["json"]
    required = schema.get("required", [])
    assert "title" in required
    assert "body" in required
    urgency_enum = schema["properties"]["urgency"].get("enum", [])
    assert set(urgency_enum) == {"low", "normal", "high"}


def test_phase7_canonical_names_include_ui_tools() -> None:
    """_canonical_tool_names_for(phase=7) must include the dotted UI tool names
    so the inbound canonicaliser can round-trip wire → dotted.
    """
    from echo_brain.llm.tool_protocol import _canonical_tool_names_for

    names = set(_canonical_tool_names_for(phase=7))
    assert "ui.show_artifact" in names
    assert "ui.ask_user" in names
    assert "ui.notification" in names


def test_phase7_wire_name_canonicalises_back() -> None:
    """A wire (underscored) UI tool name must canonicalise to the dotted form."""
    from echo_brain.llm.tool_protocol import _canonicalize_tool_name

    assert _canonicalize_tool_name("ui_show_artifact") == "ui.show_artifact"
    assert _canonicalize_tool_name("ui_ask_user") == "ui.ask_user"
    assert _canonicalize_tool_name("ui_notification") == "ui.notification"


def test_phase7_tool_descriptions_non_empty() -> None:
    """Every new UI tool must have a non-trivial description for the model."""
    specs = to_bedrock_tool_specs(phase=7)
    for spec in specs:
        name = spec["toolSpec"]["name"]
        if name in _UI_WIRE_NAMES:
            desc = spec["toolSpec"].get("description", "")
            assert len(desc) > 60, (
                f"{name} description is suspiciously short ({len(desc)} chars)"
            )


def test_phase7_input_schemas_are_well_formed_json_schema() -> None:
    """Each phase-7 UI tool inputSchema must be a JSON-Schema object node."""
    specs = to_bedrock_tool_specs(phase=7)
    for spec in specs:
        if spec["toolSpec"]["name"] not in _UI_WIRE_NAMES:
            continue
        schema = spec["toolSpec"]["inputSchema"]["json"]
        assert schema.get("type") == "object"
        assert isinstance(schema.get("properties"), dict)
        assert isinstance(schema.get("required"), list)


def test_phase4_unchanged_by_phase7() -> None:
    """phase=4 catalog must not be mutated when phase=7 is requested."""
    p4 = to_bedrock_tool_specs(phase=4)
    _p7 = to_bedrock_tool_specs(phase=7)
    # phase=4 is still 11 tools (3 + 7 + 1 soul.edit)
    assert len(p4) == 11


# ---------------------------------------------------------------------------
# Truncation: screen.get_ax_tree
# ---------------------------------------------------------------------------


def test_ax_tree_passthrough_when_small() -> None:
    tree = {"role": "AXWindow", "children": [{"role": "AXButton"}]}
    result = truncate_for_model("screen.get_ax_tree", {"tree": tree})
    parsed = json.loads(result["text"])
    assert "tree" in parsed
    assert "_truncated" not in parsed


def test_ax_tree_truncated_when_over_100kb() -> None:
    # Build a tree whose serialisation exceeds 100 KB
    big_tree = {"role": "AXRoot", "children": [{"label": "x" * 200}] * 600}
    result = truncate_for_model("screen.get_ax_tree", {"tree": big_tree})
    parsed = json.loads(result["text"])
    assert parsed.get("_truncated") is True
    assert "_full_size_kb" in parsed


def test_ax_tree_missing_tree_key() -> None:
    result = truncate_for_model("screen.get_ax_tree", {"other": "data"})
    parsed = json.loads(result["text"])
    assert "other" in parsed


# ---------------------------------------------------------------------------
# Truncation: screen.analyze
# ---------------------------------------------------------------------------


def test_screen_analyze_passthrough_small() -> None:
    result = truncate_for_model(
        "screen.analyze",
        {"screenshot_path": "/tmp/sc.png", "ax_tree": {"role": "AXWindow"}},
    )
    parsed = json.loads(result["text"])
    assert parsed["screenshot_path"] == "/tmp/sc.png"
    assert "ax_tree" in parsed
    assert "_ax_truncated" not in parsed


def test_screen_analyze_screenshot_only() -> None:
    """ax_tree absent → only screenshot_path in output."""
    result = truncate_for_model(
        "screen.analyze", {"screenshot_path": "/tmp/sc2.png"}
    )
    parsed = json.loads(result["text"])
    assert parsed["screenshot_path"] == "/tmp/sc2.png"
    assert "ax_tree" not in parsed


def test_screen_analyze_ax_tree_truncated() -> None:
    big_tree = {"role": "AXRoot", "data": "z" * (110 * 1024)}
    result = truncate_for_model(
        "screen.analyze",
        {"screenshot_path": "/tmp/sc3.png", "ax_tree": big_tree},
    )
    parsed = json.loads(result["text"])
    assert parsed.get("_ax_truncated") is True


# ---------------------------------------------------------------------------
# Truncation: exec.terminal / exec.js
# ---------------------------------------------------------------------------


def test_exec_terminal_passthrough_small() -> None:
    result = truncate_for_model(
        "exec.terminal",
        {"exit_code": 0, "stdout": "hello\n", "stderr": ""},
    )
    parsed = json.loads(result["text"])
    assert parsed["stdout"] == "hello\n"
    assert parsed["exit_code"] == 0


def test_exec_terminal_stdout_capped_at_32kb() -> None:
    # Produce stdout > 32 KB (the cap is head 16K + tail 12K = 28K, so anything
    # > 28K triggers truncation)
    long_stdout = "A" * (30 * 1024)
    result = truncate_for_model(
        "exec.terminal",
        {"exit_code": 0, "stdout": long_stdout, "stderr": ""},
    )
    parsed = json.loads(result["text"])
    assert "truncated" in parsed["stdout"]


def test_exec_terminal_stderr_capped_at_32kb() -> None:
    long_stderr = "E" * (30 * 1024)
    result = truncate_for_model(
        "exec.terminal",
        {"exit_code": 1, "stdout": "", "stderr": long_stderr},
    )
    parsed = json.loads(result["text"])
    assert "truncated" in parsed["stderr"]


def test_exec_js_same_truncation_as_terminal() -> None:
    """exec.js uses the same truncation policy as exec.terminal."""
    long_out = "B" * (30 * 1024)
    result = truncate_for_model(
        "exec.js",
        {"exit_code": 0, "stdout": long_out, "stderr": ""},
    )
    parsed = json.loads(result["text"])
    assert "truncated" in parsed["stdout"]


def test_exec_terminal_error_passthrough() -> None:
    result = truncate_for_model(
        "exec.terminal",
        {"exit_code": 127, "stdout": "", "stderr": "command not found",
         "error": {"name": "ProcessError", "message": "not found"}},
    )
    parsed = json.loads(result["text"])
    assert parsed["error"]["name"] == "ProcessError"


# ---------------------------------------------------------------------------
# Truncation: input.execute_macro passthrough
# ---------------------------------------------------------------------------


def test_macro_passthrough_completed_steps() -> None:
    result = truncate_for_model(
        "input.execute_macro",
        {"completed_steps": 3, "error": None},
    )
    parsed = json.loads(result["text"])
    assert parsed["completed_steps"] == 3


def test_macro_passthrough_with_error() -> None:
    result = truncate_for_model(
        "input.execute_macro",
        {"completed_steps": 1, "error": {"kind": "ax_no_match", "step_index": 1}},
    )
    parsed = json.loads(result["text"])
    assert parsed["error"]["kind"] == "ax_no_match"


# ---------------------------------------------------------------------------
# Truncation: files.edit / files.write passthrough
# ---------------------------------------------------------------------------


def test_files_edit_passthrough() -> None:
    result = truncate_for_model("files.edit", {"applied": 3})
    parsed = json.loads(result["text"])
    assert parsed["applied"] == 3


def test_files_write_passthrough_empty() -> None:
    result = truncate_for_model("files.write", {})
    parsed = json.loads(result["text"])
    assert parsed == {}


# ---------------------------------------------------------------------------
# rollback_soul / reload_soul must NOT appear in any tool catalog
# ---------------------------------------------------------------------------

_FORBIDDEN_TOOL_NAMES = {"rollback_soul", "soul.rollback", "reload_soul"}


def test_rollback_soul_absent_from_all_phases() -> None:
    """rollback_soul and soul.rollback must never appear in any phase's tool catalog.

    rollback_soul is an RPC method called by Swift from the UI, not by the model.
    Exposing it to the model would allow arbitrary rollbacks bypassing the user-trust chain.
    """
    for phase in range(0, 6):
        specs = to_bedrock_tool_specs(phase=phase)
        names = {s["toolSpec"]["name"] for s in specs}
        for forbidden in _FORBIDDEN_TOOL_NAMES:
            assert forbidden not in names, (
                f"SECURITY VIOLATION: {forbidden!r} found in phase={phase} tool catalog. "
                "rollback_soul and reload_soul are Swift-RPC methods, not model tools."
            )


def test_reload_soul_absent_from_all_phases() -> None:
    """reload_soul must never appear in any phase's tool catalog."""
    for phase in range(0, 6):
        specs = to_bedrock_tool_specs(phase=phase)
        names = {s["toolSpec"]["name"] for s in specs}
        assert "reload_soul" not in names, (
            f"reload_soul found in phase={phase} tool catalog. "
            "It is a Swift-RPC method triggered by FSEvents, not a model tool."
        )
