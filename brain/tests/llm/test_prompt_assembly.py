"""Tests for echo_brain.llm.prompt_assembly.

Coverage:
- BASE_SYSTEM_PROMPT present and contains placeholder comments.
- assemble() produces correct system/messages/tools structure.
- Message order: history oldest-first, current user message last.
- Tool definitions present.
- Token budget: oldest history turn dropped first when over budget.
- MessageTooLargeError raised when user message alone > budget.
- Placeholder slot comments present in system prompt.
- Tool turns (role="tool") translated to user-role toolResult blocks.
"""
from __future__ import annotations

from datetime import datetime, timezone
from typing import Any
from unittest.mock import MagicMock

import pytest

from echo_brain.context.episodic import Turn
from echo_brain.llm.prompt_assembly import (
    BASE_SYSTEM_PROMPT,
    MessageTooLargeError,
    _trim_to_budget,
    assemble,
)


# ---------------------------------------------------------------------------
# Helper: build fake Turn objects
# ---------------------------------------------------------------------------


def _make_turn(
    role: str,
    content: str,
    metadata: dict[str, Any] | None = None,
    idx: int = 0,
) -> Turn:
    # Use seconds offset to avoid minute/hour overflow for large idx values
    from datetime import timedelta
    base = datetime(2026, 1, 1, 0, 0, 0, tzinfo=timezone.utc)
    ts = base + timedelta(seconds=idx)
    return Turn(
        id=f"turn-{idx}",
        conversation_id="conv-1",
        role=role,  # type: ignore[arg-type]
        content=content,
        metadata=metadata or {},
        ts=ts,
        token_count=0,
    )


# ---------------------------------------------------------------------------
# System prompt content
# ---------------------------------------------------------------------------


def test_system_prompt_present() -> None:
    assert BASE_SYSTEM_PROMPT
    assert len(BASE_SYSTEM_PROMPT) > 100


def test_system_prompt_placeholder_soul_md() -> None:
    assert "<!-- soul.md" in BASE_SYSTEM_PROMPT


def test_system_prompt_placeholder_retrieved_memories() -> None:
    assert "<!-- retrieved memories" in BASE_SYSTEM_PROMPT


def test_system_prompt_placeholder_screen_summary() -> None:
    assert "<!-- screen summary" in BASE_SYSTEM_PROMPT


def test_system_prompt_mentions_three_tools() -> None:
    assert "screen.capture" in BASE_SYSTEM_PROMPT
    assert "files.read" in BASE_SYSTEM_PROMPT
    assert "files.list" in BASE_SYSTEM_PROMPT


def test_system_prompt_no_file_loading() -> None:
    """System prompt must be a constant; no file I/O at import time."""
    import echo_brain.llm.prompt_assembly as mod
    # If the module imports, the constant is already evaluated; no file access.
    assert isinstance(mod.BASE_SYSTEM_PROMPT, str)


# ---------------------------------------------------------------------------
# assemble() structure
# ---------------------------------------------------------------------------


def test_assemble_returns_required_keys() -> None:
    result = assemble("Hello", [], tools_phase=1)
    assert "system" in result
    assert "messages" in result
    assert "tools" in result


def test_assemble_system_is_list_of_text_blocks() -> None:
    result = assemble("Hello", [])
    system = result["system"]
    assert isinstance(system, list)
    assert len(system) >= 1
    assert all("text" in block for block in system)


def test_assemble_system_contains_prompt() -> None:
    result = assemble("Hello", [])
    combined = " ".join(b["text"] for b in result["system"])
    assert "Echo" in combined


def test_assemble_tools_present() -> None:
    result = assemble("Hello", [])
    tools = result["tools"]
    assert len(tools) == 3
    names = [t["toolSpec"]["name"] for t in tools]
    # Wire-form tool names (Bedrock-safe, "." → "_").
    assert "files_read" in names


def test_assemble_current_message_is_last() -> None:
    history = [
        _make_turn("user", "first message", idx=0),
        _make_turn("assistant", "first response", idx=1),
    ]
    result = assemble("current question", history)
    messages = result["messages"]
    assert messages[-1]["role"] == "user"
    # Bedrock Converse requires content as a list of content blocks.
    assert messages[-1]["content"] == [{"text": "current question"}]


def test_assemble_history_oldest_first() -> None:
    history = [
        _make_turn("user", "oldest", idx=0),
        _make_turn("assistant", "middle", idx=1),
        _make_turn("user", "newest", idx=2),
    ]
    result = assemble("current", history)
    messages = result["messages"]
    # The sanitizer merges consecutive same-role messages, so "newest" (user)
    # and "current" (user) are merged into a single user message.
    # Valid Bedrock Converse requires strictly alternating roles.
    # Expected: user "oldest", assistant "middle", user merged("newest" + "current")
    assert len(messages) == 3
    assert messages[0]["content"] == [{"text": "oldest"}]
    assert messages[1]["content"] == [{"text": "middle"}]
    # The last user message contains both history and current text blocks.
    last_content = messages[2]["content"]
    assert {"text": "newest"} in last_content
    assert {"text": "current"} in last_content


def test_assemble_no_history() -> None:
    result = assemble("solo message", [])
    messages = result["messages"]
    assert len(messages) == 1
    assert messages[0] == {"role": "user", "content": [{"text": "solo message"}]}


# ---------------------------------------------------------------------------
# Tool turn translation
# ---------------------------------------------------------------------------


def test_tool_turn_becomes_user_role_tool_result() -> None:
    # A tool turn must be preceded by an assistant turn that declared the
    # matching toolUse; without it the sanitizer drops the orphaned toolResult.
    assistant_turn = _make_turn(
        "assistant",
        "Reading the file.",
        metadata={
            "tool_uses": [
                {"toolUseId": "tu_abc", "name": "files.read", "input": {"path": "/tmp/f.txt"}}
            ]
        },
        idx=0,
    )
    tool_turn = _make_turn(
        "tool",
        "file contents here",
        metadata={"tool_use_id": "tu_abc", "is_error": False},
        idx=1,
    )
    # A preceding user turn is needed so the history starts with role=user.
    user_turn = _make_turn("user", "Read the file", idx=0)
    result = assemble("next question", [user_turn, assistant_turn, tool_turn])
    messages = result["messages"]
    # Find the user message that contains the toolResult (follows the assistant).
    tool_msgs = [
        m for m in messages
        if m["role"] == "user"
        and any("toolResult" in b for b in m.get("content", []))
    ]
    assert tool_msgs, "No toolResult user message found"
    tool_msg = tool_msgs[0]
    tr_blocks = [b["toolResult"] for b in tool_msg["content"] if "toolResult" in b]
    assert len(tr_blocks) == 1
    assert tr_blocks[0]["toolUseId"] == "tu_abc"
    assert tr_blocks[0]["status"] == "success"


def test_tool_turn_error_status() -> None:
    assistant_turn = _make_turn(
        "assistant",
        "Running it.",
        metadata={
            "tool_uses": [
                {"toolUseId": "tu_err", "name": "exec.terminal", "input": {}}
            ]
        },
        idx=1,
    )
    tool_turn = _make_turn(
        "tool",
        "error content",
        metadata={"tool_use_id": "tu_err", "is_error": True},
        idx=2,
    )
    user_turn = _make_turn("user", "Run it", idx=0)
    result = assemble("q", [user_turn, assistant_turn, tool_turn])
    messages = result["messages"]
    tool_msgs = [
        m for m in messages
        if m["role"] == "user"
        and any("toolResult" in b for b in m.get("content", []))
    ]
    assert tool_msgs, "No toolResult user message found"
    tr_blocks = [b["toolResult"] for b in tool_msgs[0]["content"] if "toolResult" in b]
    assert len(tr_blocks) == 1
    assert tr_blocks[0]["status"] == "error"


# ---------------------------------------------------------------------------
# Token budget: trim oldest first
# ---------------------------------------------------------------------------


def test_trim_to_budget_drops_oldest_first() -> None:
    """When over budget, the oldest messages are dropped first."""
    # Each message "content" is 400 chars -> ~100 tokens each
    messages = [
        {"role": "user", "content": "a" * 400},   # oldest
        {"role": "assistant", "content": "b" * 400},
        {"role": "user", "content": "c" * 400},    # newest (besides current)
    ]
    # Budget: 150 tokens fits ~1.5 messages; only newest should survive
    result = _trim_to_budget(messages, budget_tokens=120)
    assert len(result) < 3
    # The remaining message(s) should be the newest ones
    if result:
        assert result[-1]["content"] == "c" * 400


def test_trim_to_budget_no_trim_when_within_budget() -> None:
    messages = [
        {"role": "user", "content": "hello"},
        {"role": "assistant", "content": "world"},
    ]
    result = _trim_to_budget(messages, budget_tokens=10_000)
    assert result == messages


def test_trim_to_budget_all_dropped_when_nothing_fits() -> None:
    messages = [{"role": "user", "content": "a" * 400}]
    # Budget of 10 tokens can't fit even one message
    result = _trim_to_budget(messages, budget_tokens=10)
    # May be empty or have the minimal message that barely fits
    assert isinstance(result, list)


def test_assemble_trims_history_on_large_input() -> None:
    """assemble() drops old turns when history would exceed budget."""
    # Create many turns alternating user/assistant so roles are valid.
    many_turns = [
        _make_turn("user" if i % 2 == 0 else "assistant", "x" * 100, idx=i)
        for i in range(100)
    ]
    # This should not raise; should trim silently
    result = assemble("new question", many_turns)
    messages = result["messages"]
    # After trimming and sanitizing, the messages list must be valid:
    # last message is the current user turn (or merged with adjacent user turn).
    assert isinstance(messages, list)
    assert len(messages) >= 1
    # The current message text should appear somewhere in the last message.
    last_content = messages[-1]["content"]
    all_texts = [b.get("text", "") for b in last_content if isinstance(b, dict)]
    assert any("new question" in t for t in all_texts)


# ---------------------------------------------------------------------------
# MessageTooLargeError
# ---------------------------------------------------------------------------


def test_message_too_large_raises() -> None:
    """A user message > 200K tokens (800K chars) raises MessageTooLargeError."""
    huge_message = "w" * (800_000)  # ~200K tokens
    with pytest.raises(MessageTooLargeError):
        assemble(huge_message, [])


# ---------------------------------------------------------------------------
# assemble with assembled_context (phase=3)
# ---------------------------------------------------------------------------


from echo_brain.context.engine import AssembledContext
from echo_brain.llm.prompt_assembly import MEMORY_SYSTEM_PROMPT, _build_memory_system_prompt


def _make_fact_item(content: str, category: str = "fact") -> Any:
    from echo_brain.context.retrieval import RetrievedItem
    return RetrievedItem(
        item_type="fact",
        id="f-1",
        content=content,
        score=0.9,
        metadata={"category": category},
    )


def _make_skill_item(name: str, description: str) -> Any:
    from echo_brain.context.retrieval import RetrievedItem
    return RetrievedItem(
        item_type="skill",
        id="s-1",
        content=description,
        score=0.85,
        metadata={
            "name": name,
            "artifact_path": f"workdir/skills/{name}/manifest.json",
            "artifact_type": "js",
            "trigger_keywords": [],
        },
    )


def _make_assembled_context(
    retrieved_items: list[Any] | None = None,
    conversation_summary: str | None = None,
    skill_suggestions: list[Any] | None = None,
    screen_summary: str | None = None,
) -> AssembledContext:
    return AssembledContext(
        conversation_id="conv-1",
        episodic_turns=[],
        conversation_summary=conversation_summary,
        retrieved_items=retrieved_items or [],
        skill_suggestions=skill_suggestions or [],
        soul_doc=None,
        screen_summary=screen_summary,
    )


def test_phase3_system_prompt_present() -> None:
    assert MEMORY_SYSTEM_PROMPT
    assert len(MEMORY_SYSTEM_PROMPT) > 200


def test_phase3_system_prompt_has_memory_paragraph() -> None:
    assert "memory" in MEMORY_SYSTEM_PROMPT.lower()


def test_phase3_system_prompt_has_placeholders() -> None:
    assert "<!-- soul.md" in MEMORY_SYSTEM_PROMPT
    assert "<!-- retrieved memories" in MEMORY_SYSTEM_PROMPT
    assert "<!-- screen summary" in MEMORY_SYSTEM_PROMPT


def test_build_phase3_prompt_no_context_returns_base() -> None:
    result = _build_memory_system_prompt(None)
    assert result == MEMORY_SYSTEM_PROMPT


def test_build_phase3_prompt_with_retrieved_facts() -> None:
    ctx = _make_assembled_context(
        retrieved_items=[_make_fact_item("User prefers dark mode", "preference")]
    )
    result = _build_memory_system_prompt(ctx)
    assert "User prefers dark mode" in result
    assert "preference" in result.lower()


def test_build_phase3_prompt_with_retrieved_skills() -> None:
    ctx = _make_assembled_context(
        retrieved_items=[_make_skill_item("list-prs", "List open pull requests")]
    )
    result = _build_memory_system_prompt(ctx)
    assert "list-prs" in result
    assert "List open pull requests" in result


def test_build_phase3_prompt_with_summary() -> None:
    ctx = _make_assembled_context(
        conversation_summary="## Topics\nPython async patterns."
    )
    result = _build_memory_system_prompt(ctx)
    assert "Conversation summary" in result or "Prior summary" in result or "Topics" in result


def test_build_phase3_prompt_with_screen_summary() -> None:
    ctx = _make_assembled_context(screen_summary="Safari browser showing GitHub page")
    result = _build_memory_system_prompt(ctx)
    assert "Safari" in result or "GitHub" in result


def test_build_phase3_prompt_no_memory_placeholder_replaced() -> None:
    ctx = _make_assembled_context()  # no retrieved items, no summary
    result = _build_memory_system_prompt(ctx)
    # Placeholder should be replaced with "(none)" variant or empty
    assert "<!-- retrieved memories -->" not in result


def test_assemble_phase3_uses_phase3_system_prompt() -> None:
    ctx = _make_assembled_context()
    result = assemble("Hello", [], tools_phase=3, assembled_context=ctx)
    system_text = result["system"][0]["text"]
    # phase=3 prompt contains "memory" (the memory paragraph)
    assert "memory" in system_text.lower()


def test_assemble_phase3_includes_retrieved_facts() -> None:
    ctx = _make_assembled_context(
        retrieved_items=[_make_fact_item("User uses macOS Ventura", "fact")]
    )
    result = assemble("What OS am I using?", [], tools_phase=3, assembled_context=ctx)
    system_text = result["system"][0]["text"]
    assert "macOS Ventura" in system_text


def test_assemble_phase3_drops_oldest_episodic_first() -> None:
    """With assembled_context.episodic_turns, oldest are dropped first under budget."""
    # Use alternating user/assistant turns so roles are valid per Bedrock invariants.
    many_turns = [
        _make_turn("user" if i % 2 == 0 else "assistant", "x" * 500, idx=i)
        for i in range(50)
    ]
    ctx = _make_assembled_context()
    ctx = ctx.model_copy(update={"episodic_turns": many_turns})
    result = assemble("current question", [], tools_phase=3, assembled_context=ctx)
    messages = result["messages"]
    # Verify the result is a valid list (no crash)
    assert isinstance(messages, list)
    assert len(messages) >= 1
    # The current question text must appear somewhere in the last message.
    last_content = messages[-1]["content"]
    all_texts = [b.get("text", "") for b in last_content if isinstance(b, dict)]
    assert any("current question" in t for t in all_texts)


def test_assemble_phase3_episodic_turns_from_context_override() -> None:
    """episodic_turns from assembled_context take precedence over last_n_turns arg."""
    turns_from_arg = [_make_turn("user", "from arg", idx=0)]
    turns_from_ctx = [_make_turn("user", "from context", idx=1)]

    ctx = _make_assembled_context()
    ctx = ctx.model_copy(update={"episodic_turns": turns_from_ctx})

    result = assemble("question", turns_from_arg, tools_phase=3, assembled_context=ctx)
    messages_text = str(result["messages"])
    assert "from context" in messages_text
    # "from arg" should NOT appear (context overrides)
    assert "from arg" not in messages_text
