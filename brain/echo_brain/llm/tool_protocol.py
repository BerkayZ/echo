"""Bedrock Converse tool-use <-> internal tool protocol mapping.

This module is the boundary between the LLM wire format (Bedrock Converse API)
and the Swift RPC call path. It owns:

- Canonical tool specs for each capability level (``to_bedrock_tool_specs``).
- Stream parsing for fragmented ``toolUse`` blocks (``ToolStreamAccumulator``).
- Truncation policy per tool (``truncate_for_model``).
- Conversion helpers: ``make_tool_result_block``, ``parse_tool_use``.

Round-trip invariant: ``from_bedrock(to_bedrock(x)) == x`` for any normalised
internal ``ToolUse`` / ``ToolResult``.

SECURITY INVARIANT:
  ``rollback_soul``, ``soul.rollback``, and ``reload_soul`` MUST NEVER appear
  in any capability level's tool catalog returned by ``to_bedrock_tool_specs()``.
  - ``rollback_soul`` is an RPC method called by Swift from the UI, not by the model.
  - ``reload_soul`` is an RPC method called by Swift on FSEvents, not by the model.
  - Exposing either to the model would allow the model to trigger arbitrary
    rollbacks or force-reloads, bypassing the user-trust chain.
  The contract test in tests/llm/test_tool_protocol.py asserts this invariant
  for all capability levels.
"""
from __future__ import annotations

import dataclasses
import json
import logging
from typing import Any, cast

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Domain types
# ---------------------------------------------------------------------------


@dataclasses.dataclass(frozen=True)
class ToolUse:
    """A completed tool-use request from the model.

    ``tool_use_id`` is Bedrock's toolUseId; carried verbatim.
    ``name`` matches the Swift RPC method (dot-separated, e.g. "files.read").
    ``input`` is the parsed JSON object from the model.
    """

    tool_use_id: str
    name: str
    input: dict[str, Any]


@dataclasses.dataclass(frozen=True)
class ToolResult:
    """A tool result ready to feed back into the next Converse call."""

    tool_use_id: str
    content: str  # model-facing string (post-truncation)
    is_error: bool


@dataclasses.dataclass
class TextDelta:
    """A streaming text delta from the model."""

    text: str


# ---------------------------------------------------------------------------
# Core tool specs (screen.capture, files.read/list)
# ---------------------------------------------------------------------------

_SCREEN_CAPTURE_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "screen.capture",
        "description": (
            "Take a screenshot of the user's display. "
            "Returns a file path and dimensions; the image is not inlined into context. "
            "Use sparingly; prefer asking the user when the screen is irrelevant."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "display_id": {
                        "type": "integer",
                        "description": "Optional CGDirectDisplayID. Omit for main display.",
                    },
                    "region": {
                        "type": "object",
                        "properties": {
                            "x": {"type": "integer"},
                            "y": {"type": "integer"},
                            "width": {"type": "integer"},
                            "height": {"type": "integer"},
                        },
                        "required": ["x", "y", "width", "height"],
                        "additionalProperties": False,
                    },
                    "format": {
                        "type": "string",
                        "enum": ["png", "jpg"],
                        "default": "png",
                    },
                },
                "additionalProperties": False,
            }
        },
    }
}

_FILES_READ_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "files.read",
        "description": (
            "Read a UTF-8 text file from disk. "
            "Path must be absolute. "
            "Symlinks pointing outside ~ or workdir are rejected by Swift."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "path": {
                        "type": "string",
                        "description": "Absolute filesystem path.",
                    },
                    "encoding": {
                        "type": "string",
                        "enum": ["utf-8"],
                        "default": "utf-8",
                    },
                },
                "required": ["path"],
                "additionalProperties": False,
            }
        },
    }
}

_FILES_LIST_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "files.list",
        "description": (
            "List the contents of a directory. "
            "Returns entries with name, type (file/dir/symlink), and size."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "path": {
                        "type": "string",
                        "description": "Absolute directory path.",
                    },
                    "pattern": {
                        "type": "string",
                        "description": "Optional glob (e.g., '*.md').",
                    },
                    "recursive": {"type": "boolean", "default": False},
                    "max_results": {
                        "type": "integer",
                        "default": 200,
                        "maximum": 1000,
                    },
                },
                "required": ["path"],
                "additionalProperties": False,
            }
        },
    }
}

_READONLY_TOOL_SPECS: list[dict[str, Any]] = [
    _SCREEN_CAPTURE_SPEC,
    _FILES_READ_SPEC,
    _FILES_LIST_SPEC,
]

# ---------------------------------------------------------------------------
# Extended tool specs (screen, input, exec, files.edit/write)
# ---------------------------------------------------------------------------

_SCREEN_GET_AX_TREE_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "screen.get_ax_tree",
        "description": (
            "Get the accessibility tree of an app's UI. "
            "Useful for understanding what's on screen structurally."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "bundle_id": {
                        "type": "string",
                        "description": "App bundle identifier (e.g. 'com.apple.Safari'). "
                        "Omit to use the frontmost app.",
                    },
                    "pid": {
                        "type": "integer",
                        "description": "Process ID. Takes priority over bundle_id if both given.",
                    },
                    "max_depth": {
                        "type": "integer",
                        "description": "Maximum tree depth to return. Default: unlimited.",
                    },
                    "max_nodes": {
                        "type": "integer",
                        "description": "Maximum total nodes to return.",
                    },
                },
                "additionalProperties": False,
            }
        },
    }
}

_SCREEN_ANALYZE_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "screen.analyze",
        "description": (
            "Take a screenshot and optionally include the frontmost app's AX tree. "
            "Use this when you need to act on what's on screen."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "include_ax_tree": {
                        "type": "boolean",
                        "description": "If true, also return the accessibility tree.",
                    },
                },
                "required": ["include_ax_tree"],
                "additionalProperties": False,
            }
        },
    }
}

# AXSelector sub-schema (inlined per Bedrock Converse no-$ref rule)
_AX_SELECTOR_SCHEMA: dict[str, Any] = {
    "type": "object",
    "description": "Accessibility selector for targeting a UI element.",
    "properties": {
        "bundle_id": {
            "type": "string",
            "description": "App bundle identifier (required).",
        },
        "role": {
            "type": "string",
            "description": "AX role (e.g. AXButton, AXTextField) (required).",
        },
        "identifier": {
            "type": "string",
            "description": "AXIdentifier, if set by the app.",
        },
        "label": {
            "type": "string",
            "description": "AXLabel / AXTitle (display text).",
        },
        "ancestor_path": {
            "type": "array",
            "description": "Optional disambiguation: ordered list of (role, label) ancestors.",
            "items": {
                "type": "object",
                "properties": {
                    "role": {"type": "string"},
                    "label": {"type": "string"},
                    "identifier": {"type": "string"},
                },
                "required": ["role"],
                "additionalProperties": False,
            },
        },
    },
    "required": ["bundle_id", "role"],
    "additionalProperties": False,
}

_INPUT_EXECUTE_MACRO_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "input.execute_macro",
        "description": (
            "Execute a macro of clicks, typing, and key presses. "
            "REQUIRES USER CONFIRMATION. "
            "Each step is validated against the live UI before running."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "steps": {
                        "type": "array",
                        "description": "Ordered list of macro steps (max 50).",
                        "maxItems": 50,
                        "items": {
                            "type": "object",
                            "description": "One macro step.",
                            "properties": {
                                "kind": {
                                    "type": "string",
                                    "enum": [
                                        "click",
                                        "type_text",
                                        "key_press",
                                        "wait",
                                        "scroll",
                                    ],
                                },
                                # Selector (for click / type_text / scroll)
                                "selector": _AX_SELECTOR_SCHEMA,
                                # click
                                "button": {
                                    "type": "string",
                                    "enum": ["left", "right"],
                                },
                                "modifiers": {
                                    "type": "array",
                                    "items": {"type": "string"},
                                    "description": "Modifier keys (e.g. ['command', 'shift']).",
                                },
                                # type_text
                                "text": {
                                    "type": "string",
                                    "description": "Text to type.",
                                },
                                "clear_first": {
                                    "type": "boolean",
                                    "description": "Clear the field before typing.",
                                },
                                # key_press
                                "key": {
                                    "type": "string",
                                    "description": "Key name (e.g. 'return', 'escape', 'tab').",
                                },
                                # wait
                                "ms": {
                                    "type": "integer",
                                    "description": "Milliseconds to wait.",
                                },
                                # scroll
                                "dx": {"type": "number"},
                                "dy": {"type": "number"},
                            },
                            "required": ["kind"],
                            "additionalProperties": False,
                        },
                    },
                },
                "required": ["steps"],
                "additionalProperties": False,
            }
        },
    }
}

_EXEC_TERMINAL_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "exec.terminal",
        "description": (
            "Run a shell command. REQUIRES USER CONFIRMATION. "
            "Returns stdout, stderr, exit_code. "
            "Destructive operations are blocked; some interpreters "
            "(python3 -c, node -e) always require confirmation."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "command": {
                        "type": "string",
                        "description": "Shell command to execute.",
                    },
                    "cwd": {
                        "type": "string",
                        "description": "Working directory. Defaults to Echo's workdir.",
                    },
                    "env": {
                        "type": "object",
                        "description": "Additional environment variables (merged with safe defaults).",
                        "additionalProperties": {"type": "string"},
                    },
                    "timeout_ms": {
                        "type": "integer",
                        "description": "Timeout in milliseconds. Default: 30000.",
                    },
                    "requires_confirmation": {
                        "type": "boolean",
                        "description": "Hint to ActionGate; always treated as true for destructive commands.",
                    },
                },
                "required": ["command"],
                "additionalProperties": False,
            }
        },
    }
}

_EXEC_JS_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "exec.js",
        "description": (
            "Run JavaScript in a sandboxed Node process. "
            "No FS access outside the run directory. "
            "Network access opt-in per call. "
            "REQUIRES USER CONFIRMATION."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "code": {
                        "type": "string",
                        "description": "JavaScript source to execute.",
                    },
                    "timeout_ms": {
                        "type": "integer",
                        "description": "Timeout in milliseconds. Default: 30000.",
                    },
                    "allow_network": {
                        "type": "boolean",
                        "description": "Allow outbound network access. Always requires confirmation.",
                    },
                },
                "required": ["code"],
                "additionalProperties": False,
            }
        },
    }
}

# files.edit Edit variant sub-schemas (inlined; Bedrock Converse has no $ref)
_EDIT_REPLACE_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "type": {"type": "string", "enum": ["replace"]},
        "old_str": {"type": "string"},
        "new_str": {"type": "string"},
        "expect_unique": {
            "type": "boolean",
            "description": "Require exactly one match (default: true, safer).",
        },
    },
    "required": ["type", "old_str", "new_str"],
    "additionalProperties": False,
}

_EDIT_INSERT_AFTER_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "type": {"type": "string", "enum": ["insert_after"]},
        "anchor": {"type": "string"},
        "content": {"type": "string"},
    },
    "required": ["type", "anchor", "content"],
    "additionalProperties": False,
}

_EDIT_INSERT_AT_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "type": {"type": "string", "enum": ["insert_at"]},
        "line": {
            "type": "integer",
            "description": "1-indexed line number. line=1 inserts before line 1.",
        },
        "content": {"type": "string"},
    },
    "required": ["type", "line", "content"],
    "additionalProperties": False,
}

_EDIT_DELETE_RANGE_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "type": {"type": "string", "enum": ["delete_range"]},
        "start_line": {"type": "integer"},
        "end_line": {"type": "integer"},
    },
    "required": ["type", "start_line", "end_line"],
    "additionalProperties": False,
}

_EDIT_CREATE_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "type": {"type": "string", "enum": ["create"]},
        "content": {"type": "string"},
    },
    "required": ["type", "content"],
    "additionalProperties": False,
}

_FILES_EDIT_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "files.edit",
        "description": (
            "Apply structured edits to a file atomically. "
            "Refuses binary files. "
            "Reserved files (soul.md, heartbeat.md) cannot be edited. "
            "Edits apply sequentially; each edit's line numbers refer to the "
            "post-previous-edit state. "
            "Prefer expect_unique=true (default) for replace edits."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "path": {
                        "type": "string",
                        "description": "Absolute path to the file to edit.",
                    },
                    "edits": {
                        "type": "array",
                        "description": "Ordered list of edit operations.",
                        "items": {
                            "oneOf": [
                                _EDIT_REPLACE_SCHEMA,
                                _EDIT_INSERT_AFTER_SCHEMA,
                                _EDIT_INSERT_AT_SCHEMA,
                                _EDIT_DELETE_RANGE_SCHEMA,
                                _EDIT_CREATE_SCHEMA,
                            ]
                        },
                    },
                },
                "required": ["path", "edits"],
                "additionalProperties": False,
            }
        },
    }
}

_FILES_WRITE_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "files.write",
        "description": (
            "Write or append to a file. "
            "Inside Echo's workdir - no confirmation. "
            "Outside workdir - requires confirmation."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "path": {
                        "type": "string",
                        "description": "Absolute path to write.",
                    },
                    "content": {
                        "type": "string",
                        "description": "Content to write.",
                    },
                    "mode": {
                        "type": "string",
                        "enum": ["create", "overwrite", "append"],
                        "description": "Write mode: create (fail if exists), overwrite, or append.",
                    },
                },
                "required": ["path", "content", "mode"],
                "additionalProperties": False,
            }
        },
    }
}

_ACTION_TOOL_SPECS: list[dict[str, Any]] = [
    _SCREEN_GET_AX_TREE_SPEC,
    _SCREEN_ANALYZE_SPEC,
    _INPUT_EXECUTE_MACRO_SPEC,
    _EXEC_TERMINAL_SPEC,
    _EXEC_JS_SPEC,
    _FILES_EDIT_SPEC,
    _FILES_WRITE_SPEC,
]


# ---------------------------------------------------------------------------
# soul.edit tool spec
# soul.edit is intercepted in agent/loop.py before Swift RPC dispatch.
# It is Python-internal and never reaches Swift. The model sees it as a
# normal tool; the loop routes it to soul/editor.py instead of rpc_client.
# ---------------------------------------------------------------------------

_SOUL_EDIT_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "soul.edit",
        "description": (
            "Update your soul.md. "
            "You may edit Known Preferences, Active Directives, Notes to Self, "
            "or Identity (Identity requires user confirmation). "
            "You CANNOT target Operating Principles or schema_version - those are "
            "immutable. Maximum one committed edit per user turn. "
            "section: 'known_preferences' | 'active_directives' | 'notes_to_self' | 'identity'. "
            "operation: 'append_item' (add a bullet) | 'replace_section' (replace all) | "
            "'remove_item' (remove a bullet). "
            "reason: short rationale (logged + shown in change summary)."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "section": {
                        "type": "string",
                        "enum": [
                            "known_preferences",
                            "active_directives",
                            "notes_to_self",
                            "identity",
                        ],
                        "description": "Which soul.md section to edit.",
                    },
                    "operation": {
                        "type": "string",
                        "enum": ["replace_section", "append_item", "remove_item"],
                        "description": "Edit operation.",
                    },
                    "content": {
                        "type": "string",
                        "description": "Content for replace_section or append_item.",
                    },
                    "match": {
                        "type": "string",
                        "description": "For remove_item: the exact bullet text to remove.",
                    },
                    "reason": {
                        "type": "string",
                        "description": "Short rationale, logged and shown in soul.changed summary.",
                    },
                },
                "required": ["section", "operation", "reason"],
                "additionalProperties": False,
            }
        },
    }
}

_SOUL_TOOL_SPECS: list[dict[str, Any]] = [
    _SOUL_EDIT_SPEC,
]


# ---------------------------------------------------------------------------
# UI tool specs (highest capability level): user-facing turn tools
#
# Excluded from the heartbeat catalog (heartbeat is read-only).
# Dispatch in the user-turn loop:
#   ui.show_artifact - intercepted Python-side; generates artifact_id,
#                      emits stream.artifact, returns {ok, artifact_id}.
#   ui.ask_user      - Python-side intercept: blocks turn with budget clock
#                      paused; routes through Swift "ui.ask_user" RPC.
#   ui.notification  - falls through to the standard Swift RPC dispatch path.
# ---------------------------------------------------------------------------

_UI_SHOW_ARTIFACT_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "ui.show_artifact",
        "description": (
            "Render a self-contained interactive HTML/CSS/JS artifact inline in the chat. "
            "Use this for dashboards, KPI grids, visual reports, charts, tables, "
            "interactive demos, or any output where layout and structure add value "
            "beyond plain markdown. "
            "The HTML runs in a sandboxed WKWebView with NO network access - embed all "
            "assets as data: URIs and use inline CSS. JavaScript is allowed but cannot "
            "fetch, navigate, open windows, or access clipboard. "
            "Max 256 KB total HTML (262144 UTF-8 bytes). "
            "The artifact appears between assistant message segments at the position "
            "you call the tool. After calling, you may continue your prose response - "
            "the artifact and your text combine naturally. "
            "Returns {ok: true, artifact_id: <uuid>} on success."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "title": {
                        "type": "string",
                        "description": "Short label shown in the artifact header (1-80 chars).",
                        "minLength": 1,
                        "maxLength": 80,
                    },
                    "html": {
                        "type": "string",
                        "description": (
                            "Full HTML document or fragment; "
                            "max 262144 UTF-8 bytes (256 KB). "
                            "No external network references - embed assets as data: URIs."
                        ),
                        "minLength": 1,
                    },
                    "icon": {
                        "type": "string",
                        "description": (
                            "Optional SF Symbol name for the header "
                            "(e.g. 'chart.bar', 'cloud.sun', 'doc.richtext'). "
                            "Defaults to 'doc.richtext' if omitted."
                        ),
                    },
                },
                "required": ["title", "html"],
                "additionalProperties": False,
            }
        },
    }
}

_UI_ASK_USER_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "ui.ask_user",
        "description": (
            "Pause and ask the user a question when you need information you cannot "
            "infer from context. A slide-up modal appears anchored to the chat input; "
            "the user types or selects an answer; control returns to you with their "
            "reply. The turn budget is paused while waiting - you can take as long "
            "as needed. "
            "Use sparingly: prefer to act on the best interpretation when uncertainty "
            "is low. Always ask a focused question (one fact at a time) with `kind` "
            "set to the appropriate input style. "
            "NEVER ask for sensitive information (passwords, API keys, financial data) "
            "- those belong outside this channel."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "prompt": {
                        "type": "string",
                        "description": "The question to display; plain text; ≤ 2000 chars.",
                        "maxLength": 2000,
                    },
                    "kind": {
                        "type": "string",
                        "enum": ["text", "multiline", "choice"],
                        "description": (
                            "Input modality: 'text' (single-line), 'multiline' "
                            "(text area), or 'choice' (radio/button group)."
                        ),
                    },
                    "choices": {
                        "type": "array",
                        "description": (
                            "Required iff kind == 'choice'; 2-6 entries, "
                            "each ≤ 120 chars, no duplicates."
                        ),
                        "items": {
                            "type": "string",
                            "maxLength": 120,
                        },
                        "minItems": 2,
                        "maxItems": 6,
                    },
                    "placeholder": {
                        "type": "string",
                        "description": (
                            "Optional hint text shown inside text/multiline fields; "
                            "≤ 120 chars."
                        ),
                        "maxLength": 120,
                    },
                    "default": {
                        "type": "string",
                        "description": (
                            "Optional pre-filled value. For 'choice' kind, must be "
                            "one of the entries in 'choices'."
                        ),
                        "maxLength": 2000,
                    },
                },
                "required": ["prompt", "kind"],
                "additionalProperties": False,
            }
        },
    }
}

_UI_NOTIFICATION_SPEC: dict[str, Any] = {
    "toolSpec": {
        "name": "ui.notification",
        "description": (
            "Post a macOS-native notification banner to the user. "
            "Use for heartbeat-completed events, long-running task results when the "
            "user is in another app, or important time-sensitive surfacing. "
            "Respects the user's Focus mode (won't deliver during Do-Not-Disturb). "
            "Do NOT use for routine acknowledgements - chat is sufficient for those. "
            "ActionGate rate-limits notifications to prevent spam."
        ),
        "inputSchema": {
            "json": {
                "type": "object",
                "properties": {
                    "title": {
                        "type": "string",
                        "description": "Notification title (≤ 120 chars).",
                        "maxLength": 120,
                    },
                    "body": {
                        "type": "string",
                        "description": "Notification body text (≤ 400 chars).",
                        "maxLength": 400,
                    },
                    "urgency": {
                        "type": "string",
                        "enum": ["low", "normal", "high"],
                        "description": "Notification urgency (default: 'normal').",
                        "default": "normal",
                    },
                },
                "required": ["title", "body"],
                "additionalProperties": False,
            }
        },
    }
}

_UI_TOOL_SPECS: list[dict[str, Any]] = [
    _UI_SHOW_ARTIFACT_SPEC,
    _UI_ASK_USER_SPEC,
    _UI_NOTIFICATION_SPEC,
]


def to_bedrock_tool_specs(phase: int = 1) -> list[dict[str, Any]]:
    """Return Bedrock Converse ``toolSpec`` list for the given capability level.

    phase=1 exposes: screen.capture, files.read, files.list.
    phase=2 adds:    screen.get_ax_tree, screen.analyze, input.execute_macro,
                     exec.terminal, exec.js, files.edit, files.write.
    phase=4 adds:    soul.edit (Python-internal, intercepted before Swift dispatch).
    phase=7 adds:    ui.show_artifact (Python-internal, intercepted),
                     ui.ask_user (Python-internal, budget-pause intercept),
                     ui.notification (standard Swift RPC dispatch).

    Tool names on the wire use the Bedrock-safe form (dots replaced with underscores).
    Bedrock's Converse API enforces ``[a-zA-Z0-9_-]+`` on toolSpec.name and
    rejects dotted names with a ValidationException. The canonical dotted names
    are restored on the inbound side by ``_canonicalize_tool_name``.

    Args:
        phase: Capability level. Only phase >= 1 is supported.

    Returns:
        A list of dicts in Bedrock ``{toolSpec: {...}}`` shape, with
        Bedrock-safe names (no dots).
    """
    raw: list[dict[str, Any]]
    if phase >= 7:
        raw = (
            list(_READONLY_TOOL_SPECS)
            + list(_ACTION_TOOL_SPECS)
            + list(_SOUL_TOOL_SPECS)
            + list(_UI_TOOL_SPECS)
        )
    elif phase >= 4:
        raw = (
            list(_READONLY_TOOL_SPECS)
            + list(_ACTION_TOOL_SPECS)
            + list(_SOUL_TOOL_SPECS)
        )
    elif phase >= 2:
        raw = list(_READONLY_TOOL_SPECS) + list(_ACTION_TOOL_SPECS)
    elif phase >= 1:
        raw = list(_READONLY_TOOL_SPECS)
    else:
        return []
    return [_with_bedrock_safe_name(s) for s in raw]


# ---------------------------------------------------------------------------
# Bedrock tool-name boundary (canonical dotted form <-> wire underscored form)
# ---------------------------------------------------------------------------
#
# Bedrock's Converse API constrains toolSpec.name to ``[a-zA-Z0-9_-]+``.
# Canonical tool names use dotted namespaces (e.g. ``screen.capture``).
# At the wire boundary we replace ``.`` with ``_`` going out and reverse
# the mapping coming in.
#
# Two canonical names already contain underscores (``screen.get_ax_tree``,
# ``input.execute_macro``), so a naive ``replace('_', '.')`` would corrupt
# them. The canonical-name registry below preserves the bijection by
# enumerating every known dotted name and matching its wire form exactly.


def _bedrock_safe_name(canonical: str) -> str:
    """Replace dots with underscores so Bedrock accepts the name."""
    return canonical.replace(".", "_")


def _with_bedrock_safe_name(spec: dict[str, Any]) -> dict[str, Any]:
    """Return a shallow copy of a toolSpec wrapper with the inner name rewritten.

    The input is the full ``{"toolSpec": {...}}`` envelope; the wrapper
    structure is preserved so the rest of the code in this module and the
    Bedrock client continues to treat it as opaque.
    """
    inner = spec.get("toolSpec", {})
    if "name" not in inner:
        return spec
    new_inner = dict(inner)
    new_inner["name"] = _bedrock_safe_name(str(inner["name"]))
    return {"toolSpec": new_inner}


def _canonical_tool_names_for(phase: int) -> list[str]:
    """Return every canonical (dotted) tool name available at *phase* (capability level).

    Includes ``soul.edit`` which is Python-only (intercepted before Swift
    dispatch); it's still in the list so the wire-name reverse map covers all
    inbound directions.
    """
    raw: list[dict[str, Any]]
    if phase >= 7:
        raw = (
            list(_READONLY_TOOL_SPECS)
            + list(_ACTION_TOOL_SPECS)
            + list(_SOUL_TOOL_SPECS)
            + list(_UI_TOOL_SPECS)
        )
    elif phase >= 4:
        raw = (
            list(_READONLY_TOOL_SPECS)
            + list(_ACTION_TOOL_SPECS)
            + list(_SOUL_TOOL_SPECS)
        )
    elif phase >= 2:
        raw = list(_READONLY_TOOL_SPECS) + list(_ACTION_TOOL_SPECS)
    else:
        raw = list(_READONLY_TOOL_SPECS)
    return [str(s["toolSpec"]["name"]) for s in raw if "toolSpec" in s]


def _canonicalize_tool_name(wire_name: str) -> str:
    """Return the canonical (dotted) form of a tool name from Bedrock.

    Bedrock echoes back the wire (underscored) name in ``toolUse.name``.
    We translate to the canonical dotted form by looking up which known
    canonical name yields ``wire_name`` after ``_bedrock_safe_name``. If
    no known tool matches, return ``wire_name`` unchanged.
    """
    if not wire_name:
        return wire_name
    for canonical in _ALL_CANONICAL_NAMES:
        if _bedrock_safe_name(canonical) == wire_name:
            return canonical
    return wire_name


# Pre-computed list of every canonical name across all capability levels.
# Computed only once at module load; order doesn't matter for the lookup.
_ALL_CANONICAL_NAMES: list[str] = _canonical_tool_names_for(phase=7)


def to_bedrock_tool_use_block(tu: "ToolUse") -> dict[str, Any]:
    """Render a canonical ToolUse as the wire-format ``toolUse`` block.

    Used by ``run_turn`` when echoing the assistant's previous toolUse back
    into the history list. The name on the wire must be the underscored
    form, otherwise Bedrock rejects the next ConverseStream because the
    history references a tool whose spec doesn't exist.
    """
    return {
        "toolUseId": tu.tool_use_id,
        "name": _bedrock_safe_name(tu.name),
        "input": tu.input,
    }


# ---------------------------------------------------------------------------
# Stream accumulator for fragmented toolUse blocks
# ---------------------------------------------------------------------------


class ToolStreamAccumulator:
    """Accumulates fragmented Bedrock ConverseStream events into ToolUse objects.

    Bedrock streams toolUse input as fragmented JSON across multiple
    ``contentBlockDelta`` events. This class buffers fragments per
    contentBlockIndex and emits a complete ``ToolUse`` on ``contentBlockStop``.

    Usage::

        acc = ToolStreamAccumulator()
        for event in stream:
            results = acc.feed(event)
            for item in results:
                if isinstance(item, ToolUse): ...
                elif isinstance(item, TextDelta): ...
    """

    def __init__(self) -> None:
        # contentBlockIndex -> {"tool_use_id": str, "name": str, "input_buf": str}
        self._tool_blocks: dict[int, dict[str, Any]] = {}
        # contentBlockIndex -> text buffer for text blocks
        self._text_blocks: dict[int, str] = {}

    def feed(self, event: dict[str, Any]) -> list[ToolUse | TextDelta]:
        """Process one event from the Bedrock ConverseStream.

        Returns a (possibly empty) list of completed ToolUse or TextDelta items.
        """
        results: list[ToolUse | TextDelta] = []

        if "contentBlockStart" in event:
            cbs = event["contentBlockStart"]
            idx: int = cbs.get("contentBlockIndex", 0)
            start = cbs.get("start", {})
            if "toolUse" in start:
                tu = start["toolUse"]
                # Bedrock echoes the wire (underscored) tool name; convert to
                # the canonical dotted form so dispatch by name keeps working.
                self._tool_blocks[idx] = {
                    "tool_use_id": tu.get("toolUseId", ""),
                    "name": _canonicalize_tool_name(tu.get("name", "")),
                    "input_buf": "",
                }
            elif "text" in start or not start:
                # Text block started
                self._text_blocks[idx] = ""

        elif "contentBlockDelta" in event:
            cbd = event["contentBlockDelta"]
            idx = cbd.get("contentBlockIndex", 0)
            delta = cbd.get("delta", {})

            if "toolUse" in delta:
                fragment: str = delta["toolUse"].get("input", "")
                if idx in self._tool_blocks:
                    self._tool_blocks[idx]["input_buf"] += fragment

            elif "text" in delta:
                text_fragment: str = delta["text"]
                if idx in self._text_blocks:
                    self._text_blocks[idx] += text_fragment
                else:
                    self._text_blocks[idx] = text_fragment
                if text_fragment:
                    results.append(TextDelta(text=text_fragment))

        elif "contentBlockStop" in event:
            idx = event["contentBlockStop"].get("contentBlockIndex", 0)
            if idx in self._tool_blocks:
                block = self._tool_blocks.pop(idx)
                raw_input = block["input_buf"]
                try:
                    parsed_input: dict[str, Any] = json.loads(raw_input) if raw_input else {}
                except json.JSONDecodeError:
                    logger.warning(
                        "toolUse input JSON parse failure for tool %r; "
                        "input_buf=%r",
                        block["name"],
                        raw_input[:200],
                    )
                    parsed_input = {}
                results.append(
                    ToolUse(
                        tool_use_id=block["tool_use_id"],
                        name=block["name"],
                        input=parsed_input,
                    )
                )
            if idx in self._text_blocks:
                del self._text_blocks[idx]

        return results


# ---------------------------------------------------------------------------
# Simple event parser (for single-event toolUse detection, non-streaming)
# ---------------------------------------------------------------------------


def parse_tool_use(event: dict[str, Any]) -> ToolUse | None:
    """Detect a completed ``toolUse`` block in a non-streaming Converse response event.

    For streaming, use ``ToolStreamAccumulator.feed()`` instead.

    Args:
        event: A single event dict from a Bedrock ConverseStream or response.

    Returns:
        A ``ToolUse`` if the event contains a complete ``toolUse`` block, else None.
    """
    if "contentBlock" in event:
        block = event["contentBlock"]
        if "toolUse" in block:
            tu = block["toolUse"]
            raw = tu.get("input", {})
            parsed: dict[str, Any] = raw if isinstance(raw, dict) else {}  # type: ignore[assignment]
            return ToolUse(
                tool_use_id=tu.get("toolUseId", ""),
                # Convert wire (underscored) name to canonical dotted form.
                name=_canonicalize_tool_name(tu.get("name", "")),
                input=parsed,
            )
    return None


# ---------------------------------------------------------------------------
# Tool result block construction
# ---------------------------------------------------------------------------


def make_tool_result_block(
    tool_use_id: str,
    result_for_model: str,
    is_error: bool = False,
) -> dict[str, Any]:
    """Build a Bedrock Converse ``toolResult`` content block.

    Returns a dict suitable for inclusion in the ``content`` list of a
    user-role message in the next Converse call.

    Shape::

        {
          "toolResult": {
            "toolUseId": "tu_abc",
            "content": [{"text": "<result>"}],
            "status": "success"  # or "error"
          }
        }
    """
    return {
        "toolResult": {
            "toolUseId": tool_use_id,
            "content": [{"text": result_for_model}],
            "status": "error" if is_error else "success",
        }
    }


def to_bedrock_tool_result(tr: ToolResult) -> dict[str, Any]:
    """Convert an internal ``ToolResult`` to a Bedrock ``toolResult`` block."""
    return make_tool_result_block(tr.tool_use_id, tr.content, tr.is_error)


# ---------------------------------------------------------------------------
# Truncation policy
# ---------------------------------------------------------------------------

# files.read limits
_FILES_READ_HEAD_BYTES = 32 * 1024  # 32 KB
_FILES_READ_TAIL_BYTES = 4 * 1024   # 4 KB
_FILES_READ_TOTAL_BYTES = _FILES_READ_HEAD_BYTES + _FILES_READ_TAIL_BYTES  # 36 KB

# files.list limit
_FILES_LIST_MAX_BYTES = 16 * 1024  # 16 KB

# screen.get_ax_tree / screen.analyze: ax tree capped at 100 KB serialised
_AX_TREE_MAX_BYTES = 100 * 1024  # 100 KB
# exec.terminal + exec.js: stdout/stderr each capped at 28 KB combined
# truncated form: head 16 KB + sentinel + tail 12 KB = 28 KB total
_EXEC_STREAM_HEAD_BYTES = 16 * 1024   # 16 KB
_EXEC_STREAM_TAIL_BYTES = 12 * 1024   # 12 KB
_EXEC_STREAM_MAX_BYTES = _EXEC_STREAM_HEAD_BYTES + _EXEC_STREAM_TAIL_BYTES  # 28 KB combined cap


def truncate_for_model(tool_name: str, result: dict[str, Any]) -> dict[str, Any]:
    """Apply per-tool truncation policy before sending to the model.

    The full RPC result is passed in; this function returns the model-facing
    version. Truncation happens here, not at the RPC layer.

    Policy:
    - ``files.read``:        head 32 KB + sentinel + tail 4 KB if > 36 KB.
    - ``files.list``:        cap JSON at 16 KB; append truncation metadata.
    - ``screen.capture``:    only emit ``path``, ``width``, ``height``.
    - ``screen.get_ax_tree``: cap tree at 100 KB; emit _truncated marker if larger.
    - ``screen.analyze``:    emit ``screenshot_path`` + optionally truncated ax_tree.
    - ``input.execute_macro``: pass through ``{completed_steps, error?}``.
    - ``exec.terminal``:     stdout + stderr capped at 28 KB combined (head 16 KB + tail 12 KB).
    - ``exec.js``:           same as exec.terminal for stdout/stderr.
    - ``files.edit``:        pass through ``{applied: N}``.
    - ``files.write``:       pass through ``{}``.

    Returns:
        A dict with a ``"text"`` key containing the model-facing string,
        compatible with a Bedrock ``content`` block text element.
    """
    if tool_name == "screen.capture":
        return _truncate_screen_capture(result)
    elif tool_name == "files.read":
        return _truncate_files_read(result)
    elif tool_name == "files.list":
        return _truncate_files_list(result)
    elif tool_name == "screen.get_ax_tree":
        return _truncate_ax_tree(result)
    elif tool_name == "screen.analyze":
        return _truncate_screen_analyze(result)
    elif tool_name in ("exec.terminal", "exec.js"):
        return _truncate_exec_streams(result)
    elif tool_name == "input.execute_macro":
        # Pass through completed_steps and error.
        safe: dict[str, Any] = {}
        if "completed_steps" in result:
            safe["completed_steps"] = result["completed_steps"]
        if "error" in result:
            safe["error"] = result["error"]
        return {"text": json.dumps(safe, ensure_ascii=False)}
    elif tool_name in ("files.edit", "files.write"):
        return {"text": json.dumps(result, ensure_ascii=False)}
    else:
        # Unknown tool: JSON-encode the result verbatim
        return {"text": json.dumps(result, ensure_ascii=False)}


def truncate_for_ui(tool_name: str, result: dict[str, Any]) -> str:
    """Produce a 512-char UI-facing summary for ``stream.tool_result``.

    This is what the chat UI shows, not what the model sees.
    """
    try:
        if tool_name == "screen.capture":
            path = result.get("path", "")
            w = result.get("width", "?")
            h = result.get("height", "?")
            summary = f"screen.capture: {path} ({w}x{h})"
        elif tool_name == "files.read":
            content = result.get("content", "")
            byte_count = len(content.encode("utf-8")) if isinstance(content, str) else 0
            path = result.get("path", result.get("encoding", ""))
            summary = f"files.read: {byte_count} bytes"
        elif tool_name == "files.list":
            entries_raw = result.get("entries", [])
            n: int | str = len(cast(list[Any], entries_raw)) if isinstance(entries_raw, list) else "?"
            summary = f"files.list: {n} entries"
        else:
            summary = f"{tool_name}: result received"
    except Exception:
        summary = f"{tool_name}: result received"

    return summary[:512]


def _truncate_screen_capture(result: dict[str, Any]) -> dict[str, Any]:
    """screen.capture: only emit path + dimensions; no inline bytes."""
    safe: dict[str, Any] = {}
    for key in ("path", "width", "height"):
        if key in result:
            safe[key] = result[key]
    return {"text": json.dumps(safe, ensure_ascii=False)}


def _truncate_files_read(result: dict[str, Any]) -> dict[str, Any]:
    """files.read: head 32 KB + sentinel + tail 4 KB if content > 36 KB."""
    content = result.get("content", "")
    if not isinstance(content, str):
        content = str(content)

    encoded = content.encode("utf-8")
    total = len(encoded)

    if total <= _FILES_READ_TOTAL_BYTES:
        return {"text": content}

    head = encoded[:_FILES_READ_HEAD_BYTES].decode("utf-8", errors="replace")
    tail = encoded[-_FILES_READ_TAIL_BYTES:].decode("utf-8", errors="replace")
    omitted = total - _FILES_READ_HEAD_BYTES - _FILES_READ_TAIL_BYTES
    sentinel = f"\n---[truncated, {omitted} more bytes]---\n"
    return {"text": head + sentinel + tail}


def _truncate_files_list(result: dict[str, Any]) -> dict[str, Any]:
    """files.list: cap JSON-serialised entries at 16 KB."""
    raw_entries = result.get("entries", [])
    entries: list[Any] = cast(list[Any], raw_entries) if isinstance(raw_entries, list) else []

    serialised = json.dumps(entries, ensure_ascii=False)
    if len(serialised.encode("utf-8")) <= _FILES_LIST_MAX_BYTES:
        return {"text": serialised}

    # Binary-search for how many entries fit
    kept: list[Any] = []
    for entry in entries:
        tentative = kept + [entry]
        candidate = json.dumps(tentative, ensure_ascii=False)
        if len(candidate.encode("utf-8")) > _FILES_LIST_MAX_BYTES:
            break
        kept = tentative

    omitted = len(entries) - len(kept)
    truncated_result: dict[str, Any] = {
        "entries": kept,
        "truncated": True,
        "omitted": omitted,
    }
    return {"text": json.dumps(truncated_result, ensure_ascii=False)}


# ---------------------------------------------------------------------------
# Truncation helpers
# ---------------------------------------------------------------------------


def _truncate_ax_tree_value(tree: Any) -> tuple[Any, bool, int]:
    """Truncate an AX tree to _AX_TREE_MAX_BYTES.

    Returns (possibly_truncated_tree, was_truncated, original_byte_size).
    """
    serialised = json.dumps(tree, ensure_ascii=False)
    encoded = serialised.encode("utf-8")
    original_size = len(encoded)
    if original_size <= _AX_TREE_MAX_BYTES:
        return tree, False, original_size

    # Truncate the serialised JSON string to the byte limit and use a string
    # sentinel so the model sees a clear truncation marker.
    truncated_str = encoded[:_AX_TREE_MAX_BYTES].decode("utf-8", errors="replace")
    return truncated_str + "…[TRUNCATED]", True, original_size


def _truncate_ax_tree(result: dict[str, Any]) -> dict[str, Any]:
    """screen.get_ax_tree: cap tree at 100 KB serialised."""
    tree = result.get("tree")
    if tree is None:
        return {"text": json.dumps(result, ensure_ascii=False)}

    maybe_tree, was_truncated, original_size = _truncate_ax_tree_value(tree)
    output: dict[str, Any] = {"tree": maybe_tree}
    if was_truncated:
        output["_truncated"] = True
        output["_full_size_kb"] = round(original_size / 1024, 1)
    return {"text": json.dumps(output, ensure_ascii=False)}


def _truncate_screen_analyze(result: dict[str, Any]) -> dict[str, Any]:
    """screen.analyze: emit screenshot_path + truncated ax_tree (if present)."""
    output: dict[str, Any] = {}
    if "screenshot_path" in result:
        output["screenshot_path"] = result["screenshot_path"]

    ax_tree = result.get("ax_tree")
    if ax_tree is not None:
        maybe_tree, was_truncated, original_size = _truncate_ax_tree_value(ax_tree)
        output["ax_tree"] = maybe_tree
        if was_truncated:
            output["_ax_truncated"] = True
            output["_ax_full_size_kb"] = round(original_size / 1024, 1)

    return {"text": json.dumps(output, ensure_ascii=False)}


def _truncate_exec_stream_field(value: Any) -> str:
    """Truncate a single stdout/stderr field to _EXEC_STREAM_MAX_BYTES.

    Uses head 16 KB + sentinel + tail 12 KB pattern, mirroring files.read.
    Swift's SecretScanner has already redacted secrets, so we don't re-redact here.
    """
    if not isinstance(value, str):
        return str(value)

    encoded = value.encode("utf-8")
    total = len(encoded)
    if total <= _EXEC_STREAM_MAX_BYTES:
        return value

    head = encoded[:_EXEC_STREAM_HEAD_BYTES].decode("utf-8", errors="replace")
    tail = encoded[-_EXEC_STREAM_TAIL_BYTES:].decode("utf-8", errors="replace")
    omitted = total - _EXEC_STREAM_HEAD_BYTES - _EXEC_STREAM_TAIL_BYTES
    sentinel = f"\n---[stdout/stderr truncated, {omitted} more bytes]---\n"
    return head + sentinel + tail


def _truncate_exec_streams(result: dict[str, Any]) -> dict[str, Any]:
    """exec.terminal / exec.js: cap stdout + stderr each at 28 KB combined."""
    output: dict[str, Any] = {}
    for key in ("exit_code", "result", "error"):
        if key in result:
            output[key] = result[key]
    if "stdout" in result:
        output["stdout"] = _truncate_exec_stream_field(result["stdout"])
    if "stderr" in result:
        output["stderr"] = _truncate_exec_stream_field(result["stderr"])
    return {"text": json.dumps(output, ensure_ascii=False)}
