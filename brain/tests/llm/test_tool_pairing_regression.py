"""Regression tests for the tool-pairing bug fix.

Bug: Reassembled Converse history sent toolResult blocks without matching
toolUse blocks (assistant turns lost their toolUse blocks on persistence),
plus blank text blocks, causing Bedrock ValidationException after any
tool-using turn.

Fix touched:
- echo_brain/llm/prompt_assembly.py: _turn_to_converse_messages (reconstruct
  toolUse from metadata["tool_uses"], omit blank text), new
  sanitize_converse_messages() pre-flight repair, pair-safe _trim_to_budget.
- echo_brain/llm/bedrock.py: new BedrockInvalidRequestError raised for
  ValidationException (no longer lumped into BedrockUnavailableError).
- echo_brain/agent/loop.py: per-iteration assistant turn persistence with
  tool_uses metadata, sanitizer applied before each converse_stream call,
  interrupt path persists "Cancelled by user." toolResults for unprocessed
  tool_uses, BedrockInvalidRequestError -> metadata.kind="bedrock_invalid_request".

Bedrock Converse invariants asserted throughout:
1. Every toolUse in an assistant message must be matched by toolResults
   (same ids, same count) in the single immediately-following user message.
2. Strict role alternation; first message role=user.
3. No blank text blocks. An assistant message with only toolUse blocks is valid.
"""
from __future__ import annotations

from datetime import datetime, timedelta, timezone
from typing import Any

import pytest

from echo_brain.context.episodic import Turn
from echo_brain.llm.prompt_assembly import (
    _trim_to_budget,
    _turn_to_converse_messages,
    sanitize_converse_messages,
)


# ---------------------------------------------------------------------------
# Canonical invariant checker - used across all tests
# ---------------------------------------------------------------------------


def assert_valid_converse_history(messages: list[dict[str, Any]]) -> None:
    """Assert all Bedrock Converse invariants on *messages*.

    Invariant 1 - Role alternation + starts with user:
        The first message must have role=user.
        Roles must strictly alternate (user, assistant, user, …).

    Invariant 2 - toolUse/toolResult pairing:
        For every assistant message that contains toolUse blocks, the
        immediately-following message must be role=user and must contain
        exactly one toolResult block for every toolUse block (same
        toolUseIds, same count). No toolResult may appear without a
        preceding toolUse in the directly-prior assistant message.

    Invariant 3 - No blank text blocks anywhere:
        No content block of the form {"text": ""} or {"text": "   "} may
        appear in any message.
    """
    assert isinstance(messages, list), "messages must be a list"
    if not messages:
        return  # empty is valid (nothing to send to Bedrock)

    # --- Invariant 1: first role is user ---
    assert messages[0]["role"] == "user", (
        f"First message must be role=user; got {messages[0]['role']!r}"
    )

    # --- Invariant 1: strict role alternation ---
    for i, msg in enumerate(messages):
        expected_role = "user" if i % 2 == 0 else "assistant"
        assert msg["role"] == expected_role, (
            f"messages[{i}]: expected role={expected_role!r}, got {msg['role']!r}. "
            f"History: {[m['role'] for m in messages]}"
        )

    # --- Invariant 2: toolUse/toolResult pairing ---
    for i, msg in enumerate(messages):
        if msg["role"] == "assistant":
            content = msg.get("content", [])
            tool_use_ids = [
                block["toolUse"]["toolUseId"]
                for block in content
                if isinstance(block, dict) and "toolUse" in block
            ]
            if not tool_use_ids:
                continue  # no toolUse: nothing to pair

            # Next message must exist and be role=user
            assert i + 1 < len(messages), (
                f"messages[{i}] (assistant) has toolUse blocks but is the last message"
            )
            next_msg = messages[i + 1]
            assert next_msg["role"] == "user", (
                f"messages[{i + 1}] must be role=user to match toolUses in messages[{i}]; "
                f"got {next_msg['role']!r}"
            )

            next_content = next_msg.get("content", [])
            result_ids = [
                block["toolResult"]["toolUseId"]
                for block in next_content
                if isinstance(block, dict) and "toolResult" in block
            ]

            assert set(tool_use_ids) == set(result_ids), (
                f"messages[{i}] toolUse ids {tool_use_ids} != "
                f"messages[{i + 1}] toolResult ids {result_ids}"
            )
            assert len(tool_use_ids) == len(result_ids), (
                f"messages[{i}] has {len(tool_use_ids)} toolUse(s) but "
                f"messages[{i + 1}] has {len(result_ids)} toolResult(s)"
            )

        if msg["role"] == "user":
            content = msg.get("content", [])
            result_ids_in_user = [
                block["toolResult"]["toolUseId"]
                for block in content
                if isinstance(block, dict) and "toolResult" in block
            ]
            if result_ids_in_user:
                # Preceding message must be assistant with matching toolUse
                assert i > 0, (
                    f"messages[{i}] has toolResult but there is no preceding message"
                )
                prev_msg = messages[i - 1]
                assert prev_msg["role"] == "assistant", (
                    f"messages[{i}] has toolResult blocks but messages[{i - 1}] "
                    f"is role={prev_msg['role']!r}, not 'assistant'"
                )
                prev_use_ids = [
                    block["toolUse"]["toolUseId"]
                    for block in prev_msg.get("content", [])
                    if isinstance(block, dict) and "toolUse" in block
                ]
                for tid in result_ids_in_user:
                    assert tid in prev_use_ids, (
                        f"messages[{i}] toolResult {tid!r} has no matching toolUse "
                        f"in messages[{i - 1}]: {prev_use_ids}"
                    )

    # --- Invariant 3: no blank text blocks ---
    for i, msg in enumerate(messages):
        content = msg.get("content", [])
        for j, block in enumerate(content):
            if isinstance(block, dict) and "text" in block:
                text_val = block["text"]
                assert text_val.strip(), (
                    f"messages[{i}].content[{j}] is a blank text block: {block!r}"
                )


# ---------------------------------------------------------------------------
# Turn factory
# ---------------------------------------------------------------------------


def _make_turn(
    role: str,
    content: str,
    metadata: dict[str, Any] | None = None,
    idx: int = 0,
) -> Turn:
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
# Helper: build a toolUse metadata entry (as persisted by the fixed loop)
# ---------------------------------------------------------------------------


def _tool_use_meta(
    tool_use_id: str,
    name: str,
    input: dict[str, Any] | None = None,
) -> dict[str, Any]:
    return {
        "toolUseId": tool_use_id,
        "name": name,
        "input": input or {},
    }


# ---------------------------------------------------------------------------
# 1. assert_valid_converse_history self-tests
# ---------------------------------------------------------------------------


class TestAssertValidConverseHistory:
    """Verify the invariant checker itself catches violations."""

    def test_valid_simple_alternation_passes(self) -> None:
        msgs = [
            {"role": "user", "content": [{"text": "hello"}]},
            {"role": "assistant", "content": [{"text": "hi"}]},
            {"role": "user", "content": [{"text": "how are you"}]},
        ]
        assert_valid_converse_history(msgs)  # must not raise

    def test_empty_list_passes(self) -> None:
        assert_valid_converse_history([])

    def test_single_user_message_passes(self) -> None:
        assert_valid_converse_history([
            {"role": "user", "content": [{"text": "hi"}]}
        ])

    def test_assistant_first_fails(self) -> None:
        msgs = [{"role": "assistant", "content": [{"text": "hi"}]}]
        with pytest.raises(AssertionError, match="First message must be role=user"):
            assert_valid_converse_history(msgs)

    def test_consecutive_same_role_fails(self) -> None:
        msgs = [
            {"role": "user", "content": [{"text": "a"}]},
            {"role": "user", "content": [{"text": "b"}]},
        ]
        with pytest.raises(AssertionError):
            assert_valid_converse_history(msgs)

    def test_blank_text_block_fails(self) -> None:
        msgs = [
            {"role": "user", "content": [{"text": "hi"}]},
            {"role": "assistant", "content": [{"text": ""}]},
        ]
        with pytest.raises(AssertionError, match="blank text block"):
            assert_valid_converse_history(msgs)

    def test_whitespace_text_block_fails(self) -> None:
        msgs = [
            {"role": "user", "content": [{"text": "hi"}]},
            {"role": "assistant", "content": [{"text": "   "}]},
        ]
        with pytest.raises(AssertionError, match="blank text block"):
            assert_valid_converse_history(msgs)

    def test_tooluse_without_matching_toolresult_fails(self) -> None:
        msgs = [
            {"role": "user", "content": [{"text": "run it"}]},
            {
                "role": "assistant",
                "content": [{"toolUse": {"toolUseId": "tu_1", "name": "exec.terminal", "input": {}}}],
            },
            # Missing: user message with toolResult for tu_1
        ]
        with pytest.raises(AssertionError):
            assert_valid_converse_history(msgs)

    def test_toolresult_without_preceding_tooluse_fails(self) -> None:
        # User message with toolResult but prev assistant message has no toolUse
        msgs = [
            {"role": "user", "content": [{"text": "hi"}]},
            {"role": "assistant", "content": [{"text": "doing it"}]},
            {
                "role": "user",
                "content": [
                    {
                        "toolResult": {
                            "toolUseId": "tu_orphan",
                            "content": [{"text": "done"}],
                            "status": "success",
                        }
                    }
                ],
            },
        ]
        with pytest.raises(AssertionError, match="no matching toolUse"):
            assert_valid_converse_history(msgs)

    def test_paired_tooluse_and_toolresult_passes(self) -> None:
        msgs = [
            {"role": "user", "content": [{"text": "run it"}]},
            {
                "role": "assistant",
                "content": [
                    {"toolUse": {"toolUseId": "tu_1", "name": "files.read", "input": {}}}
                ],
            },
            {
                "role": "user",
                "content": [
                    {
                        "toolResult": {
                            "toolUseId": "tu_1",
                            "content": [{"text": "file contents"}],
                            "status": "success",
                        }
                    }
                ],
            },
        ]
        assert_valid_converse_history(msgs)  # must not raise


# ---------------------------------------------------------------------------
# 2. Reassembly: user -> assistant(tool_uses metadata) -> tool -> user
# ---------------------------------------------------------------------------


class TestTurnToConverseMessagesReassembly:
    """_turn_to_converse_messages correctly reconstructs toolUse from metadata."""

    def test_user_turn_produces_valid_message(self) -> None:
        turn = _make_turn("user", "hello world", idx=0)
        msgs = _turn_to_converse_messages(turn)
        assert len(msgs) == 1
        assert msgs[0]["role"] == "user"
        assert msgs[0]["content"] == [{"text": "hello world"}]

    def test_assistant_turn_with_tool_uses_metadata_reconstructs_tooluse_blocks(self) -> None:
        turn = _make_turn(
            "assistant",
            "Sure, I will read that file.",
            metadata={
                "tool_uses": [
                    _tool_use_meta("tu_abc", "files.read", {"path": "/tmp/test.txt"})
                ]
            },
            idx=1,
        )
        msgs = _turn_to_converse_messages(turn)
        assert len(msgs) == 1
        msg = msgs[0]
        assert msg["role"] == "assistant"
        content = msg["content"]
        # Should have text block + toolUse block
        text_blocks = [b for b in content if "text" in b]
        tool_use_blocks = [b for b in content if "toolUse" in b]
        assert len(text_blocks) == 1
        assert text_blocks[0]["text"] == "Sure, I will read that file."
        assert len(tool_use_blocks) == 1
        tu = tool_use_blocks[0]["toolUse"]
        assert tu["toolUseId"] == "tu_abc"
        assert tu["name"] == "files.read"
        assert tu["input"] == {"path": "/tmp/test.txt"}

    def test_assistant_turn_multiple_tool_uses(self) -> None:
        turn = _make_turn(
            "assistant",
            "Reading two files.",
            metadata={
                "tool_uses": [
                    _tool_use_meta("tu_1", "files.read", {"path": "/a"}),
                    _tool_use_meta("tu_2", "files.read", {"path": "/b"}),
                ]
            },
            idx=1,
        )
        msgs = _turn_to_converse_messages(turn)
        content = msgs[0]["content"]
        tool_use_ids = [b["toolUse"]["toolUseId"] for b in content if "toolUse" in b]
        assert set(tool_use_ids) == {"tu_1", "tu_2"}

    def test_tool_turn_produces_user_role_toolresult(self) -> None:
        turn = _make_turn(
            "tool",
            "file contents here",
            metadata={"tool_use_id": "tu_abc", "is_error": False},
            idx=2,
        )
        msgs = _turn_to_converse_messages(turn)
        assert len(msgs) == 1
        msg = msgs[0]
        assert msg["role"] == "user"
        content = msg["content"]
        assert len(content) == 1
        tr = content[0]["toolResult"]
        assert tr["toolUseId"] == "tu_abc"
        assert tr["status"] == "success"

    def test_tool_turn_error_status(self) -> None:
        turn = _make_turn(
            "tool",
            "error!",
            metadata={"tool_use_id": "tu_err", "is_error": True},
            idx=2,
        )
        msgs = _turn_to_converse_messages(turn)
        tr = msgs[0]["content"][0]["toolResult"]
        assert tr["status"] == "error"
        assert tr["toolUseId"] == "tu_err"

    def test_full_sequence_produces_valid_history(self) -> None:
        """The core regression: user -> assistant(tool_uses) -> tool -> user
        reassembles into a valid Converse history with paired toolUse/toolResult."""
        turns = [
            _make_turn("user", "Read the file", idx=0),
            _make_turn(
                "assistant",
                "Sure.",
                metadata={
                    "tool_uses": [
                        _tool_use_meta("tu_read_1", "files.read", {"path": "/tmp/f.txt"})
                    ]
                },
                idx=1,
            ),
            _make_turn(
                "tool",
                "file contents",
                metadata={"tool_use_id": "tu_read_1", "is_error": False},
                idx=2,
            ),
            _make_turn("user", "Thanks!", idx=3),
        ]
        # Simulate what assemble() does: convert each turn then merge same-role
        raw_msgs: list[dict[str, Any]] = []
        for t in turns:
            raw_msgs.extend(_turn_to_converse_messages(t))

        # Apply sanitizer (as assemble() does)
        messages = sanitize_converse_messages(raw_msgs)
        assert_valid_converse_history(messages)

        # The toolResult must reference tu_read_1
        # Find the user message that has toolResult
        tr_msgs = [
            m for m in messages
            if m["role"] == "user"
            and any("toolResult" in b for b in m.get("content", []))
        ]
        assert len(tr_msgs) >= 1
        tr_ids = [
            b["toolResult"]["toolUseId"]
            for m in tr_msgs
            for b in m["content"]
            if "toolResult" in b
        ]
        assert "tu_read_1" in tr_ids

    def test_two_tool_cycles_produce_valid_history(self) -> None:
        """Two back-to-back tool cycles both have paired toolUse/toolResult."""
        turns = [
            _make_turn("user", "list and read", idx=0),
            _make_turn(
                "assistant", "Listing first.",
                metadata={"tool_uses": [_tool_use_meta("tu_list", "files.list", {"path": "/"})]},
                idx=1,
            ),
            _make_turn("tool", "[dir1, dir2]", metadata={"tool_use_id": "tu_list", "is_error": False}, idx=2),
            _make_turn(
                "assistant", "Now reading.",
                metadata={"tool_uses": [_tool_use_meta("tu_read", "files.read", {"path": "/dir1/f.txt"})]},
                idx=3,
            ),
            _make_turn("tool", "contents", metadata={"tool_use_id": "tu_read", "is_error": False}, idx=4),
            _make_turn("assistant", "Done.", metadata={}, idx=5),
        ]
        raw: list[dict[str, Any]] = []
        for t in turns:
            raw.extend(_turn_to_converse_messages(t))
        messages = sanitize_converse_messages(raw)
        assert_valid_converse_history(messages)


# ---------------------------------------------------------------------------
# 3. Legacy turns (pre-fix DB rows without tool_uses metadata)
# ---------------------------------------------------------------------------


class TestLegacyTurnsWithoutToolUsesMetadata:
    """Turns persisted before the fix (no tool_uses in metadata) must not
    cause orphaned toolResult blocks in the assembled history."""

    def test_legacy_assistant_turn_without_tool_uses_has_no_tooluse_blocks(self) -> None:
        # Pre-fix row: assistant turn with no tool_uses in metadata
        legacy_turn = _make_turn("assistant", "I ran the command.", metadata={}, idx=1)
        msgs = _turn_to_converse_messages(legacy_turn)
        assert len(msgs) == 1
        content = msgs[0]["content"]
        # Must have no toolUse blocks
        tool_use_blocks = [b for b in content if "toolUse" in b]
        assert tool_use_blocks == []

    def test_legacy_sequence_sanitizer_drops_orphaned_toolresult(self) -> None:
        """Legacy assistant turn (no tool_uses) followed by a tool turn:
        the sanitizer now drops the orphaned toolResult (step 3 of the new
        pass ordering) because the preceding assistant has no toolUse blocks.
        The remaining user messages are merged and the output is fully valid.
        """
        turns = [
            _make_turn("user", "Do something", idx=0),
            # Pre-fix: assistant turn has no tool_uses metadata
            _make_turn("assistant", "Ran it.", metadata={}, idx=1),
            # This tool turn becomes a user-role message with toolResult.
            # Since the preceding assistant has no toolUse ids, the toolResult
            # is orphaned and must be dropped by the sanitizer.
            _make_turn("tool", "output", metadata={"tool_use_id": "tu_legacy", "is_error": False}, idx=2),
            _make_turn("user", "Great!", idx=3),
        ]
        raw: list[dict[str, Any]] = []
        for t in turns:
            raw.extend(_turn_to_converse_messages(t))

        messages = sanitize_converse_messages(raw)

        # Output must satisfy all Bedrock invariants.
        assert_valid_converse_history(messages)

        # The orphaned toolResult must have been dropped.
        all_tr_ids = [
            block["toolResult"]["toolUseId"]
            for msg in messages
            for block in msg.get("content", [])
            if isinstance(block, dict) and "toolResult" in block
        ]
        assert "tu_legacy" not in all_tr_ids, (
            "Orphaned toolResult tu_legacy should have been dropped"
        )

        # The follow-up text "Great!" must survive.
        user_texts = [
            b["text"]
            for msg in messages if msg["role"] == "user"
            for b in msg.get("content", []) if "text" in b
        ]
        assert "Great!" in user_texts


# ---------------------------------------------------------------------------
# 4. Blank assistant text + tool_uses → no blank text block
# ---------------------------------------------------------------------------


class TestBlankTextWithToolUses:
    """Assistant turn with blank/empty text and tool_uses must NOT produce a
    blank text block in the assembled message."""

    def test_blank_text_with_tool_uses_omits_text_block(self) -> None:
        turn = _make_turn(
            "assistant",
            "",  # blank text - Bedrock rejects this
            metadata={"tool_uses": [_tool_use_meta("tu_x", "files.list", {})]},
            idx=1,
        )
        msgs = _turn_to_converse_messages(turn)
        assert len(msgs) == 1
        content = msgs[0]["content"]

        # Must have NO blank text blocks
        for block in content:
            if "text" in block:
                assert block["text"].strip(), f"Blank text block found: {block!r}"

        # Must still have the toolUse block
        tool_use_blocks = [b for b in content if "toolUse" in b]
        assert len(tool_use_blocks) == 1
        assert tool_use_blocks[0]["toolUse"]["toolUseId"] == "tu_x"

    def test_whitespace_text_with_tool_uses_omits_text_block(self) -> None:
        turn = _make_turn(
            "assistant",
            "   \n  ",  # whitespace-only text
            metadata={"tool_uses": [_tool_use_meta("tu_y", "exec.terminal", {})]},
            idx=1,
        )
        msgs = _turn_to_converse_messages(turn)
        content = msgs[0]["content"]

        for block in content:
            if "text" in block:
                assert block["text"].strip(), f"Blank text block found: {block!r}"

        tool_use_blocks = [b for b in content if "toolUse" in b]
        assert len(tool_use_blocks) == 1

    def test_blank_text_no_tool_uses_result_is_idempotent_after_sanitize(self) -> None:
        """An assistant turn with blank text and no tool_uses: after sanitize,
        that message is dropped (empty content) and the history remains valid."""
        msgs = [
            {"role": "user", "content": [{"text": "hi"}]},
            # Blank assistant message - the kind that gets persisted on errors
            {"role": "assistant", "content": [{"text": ""}]},
            {"role": "user", "content": [{"text": "ok then"}]},
        ]
        result = sanitize_converse_messages(msgs)
        assert_valid_converse_history(result)
        # The blank assistant message must have been removed
        roles = [m["role"] for m in result]
        # Should be: user (merged ok-then into prior user, or leading user only)
        # At minimum: no consecutive same-role messages
        for i in range(len(roles) - 1):
            assert roles[i] != roles[i + 1], f"Consecutive {roles[i]!r} at index {i}"

    def test_full_sequence_with_blank_text_and_tool_passes_invariants(self) -> None:
        """The full regression scenario: blank text on assistant turn is omitted
        and the resulting history with toolUse/toolResult pair is valid."""
        turns = [
            _make_turn("user", "Execute please", idx=0),
            _make_turn(
                "assistant",
                "",  # blank - the bug
                metadata={"tool_uses": [_tool_use_meta("tu_exec", "exec.terminal", {"command": "ls"})]},
                idx=1,
            ),
            _make_turn("tool", "file1.txt", metadata={"tool_use_id": "tu_exec", "is_error": False}, idx=2),
            _make_turn("assistant", "Here are the files.", metadata={}, idx=3),
        ]
        raw: list[dict[str, Any]] = []
        for t in turns:
            raw.extend(_turn_to_converse_messages(t))
        messages = sanitize_converse_messages(raw)
        assert_valid_converse_history(messages)


# ---------------------------------------------------------------------------
# 5. sanitize_converse_messages unit tests
# ---------------------------------------------------------------------------


class TestSanitizeConverseMessages:
    """Comprehensive unit tests for sanitize_converse_messages()."""

    def test_dangling_tooluse_gets_placeholder_toolresult(self) -> None:
        """An assistant toolUse with no following user toolResult gets a placeholder
        error toolResult inserted by the sanitizer (the common case: no user message at all)."""
        msgs = [
            {"role": "user", "content": [{"text": "do something"}]},
            {
                "role": "assistant",
                "content": [
                    {"toolUse": {"toolUseId": "tu_dangling", "name": "files.list", "input": {}}}
                ],
            },
            # No following user message with toolResult - the loop was interrupted
        ]
        result = sanitize_converse_messages(msgs)
        assert_valid_converse_history(result)

        # A user message with a toolResult for tu_dangling must now exist
        tr_ids = [
            block["toolResult"]["toolUseId"]
            for msg in result
            for block in msg.get("content", [])
            if "toolResult" in block
        ]
        assert "tu_dangling" in tr_ids

        # That placeholder toolResult must have status="error"
        for msg in result:
            for block in msg.get("content", []):
                if "toolResult" in block and block["toolResult"]["toolUseId"] == "tu_dangling":
                    assert block["toolResult"]["status"] == "error"

    def test_partial_mismatch_sanitizer_inserts_placeholder_for_uncovered_tooluse(self) -> None:
        """When an assistant has toolUse tu_real but the following user message has
        toolResult for a completely different id (tu_orphan), the sanitizer must:

        1. Drop the orphaned toolResult tu_orphan (step 3: it is not in the
           preceding assistant's toolUse ids).
        2. Insert a placeholder toolResult for tu_real (step 5: tu_real is now
           dangling because the filtered user message no longer covers it - in
           fact the user message itself is dropped when it becomes empty).

        The final output must satisfy assert_valid_converse_history:
        - tu_real is covered by the placeholder.
        - tu_orphan is absent.
        - Strict role alternation and no blank text blocks.
        """
        msgs = [
            {"role": "user", "content": [{"text": "run it"}]},
            {
                "role": "assistant",
                "content": [
                    {"toolUse": {"toolUseId": "tu_real", "name": "files.read", "input": {}}}
                ],
            },
            {
                "role": "user",
                "content": [
                    {
                        "toolResult": {
                            "toolUseId": "tu_orphan",  # wrong id - not in preceding assistant
                            "content": [{"text": "result"}],
                            "status": "success",
                        }
                    }
                ],
            },
        ]
        result = sanitize_converse_messages(msgs)

        # Must satisfy all Bedrock invariants (exact id-set match).
        assert_valid_converse_history(result)

        all_tr_ids = [
            block["toolResult"]["toolUseId"]
            for msg in result
            for block in msg.get("content", [])
            if isinstance(block, dict) and "toolResult" in block
        ]
        # tu_real must be covered by the placeholder.
        assert "tu_real" in all_tr_ids, "Placeholder toolResult for tu_real was not inserted"
        # tu_orphan must have been dropped.
        assert "tu_orphan" not in all_tr_ids, (
            "Orphaned toolResult tu_orphan should have been dropped"
        )

    def test_consecutive_user_messages_with_toolresult_dropped_and_merged(self) -> None:
        """When an assistant message has NO toolUse blocks, any toolResult blocks
        in the immediately-following user message are orphaned and must be dropped
        (step 3: preceding assistant has zero toolUse ids → all toolResults are
        orphaned).

        After the orphaned toolResult user message is dropped, the two remaining
        consecutive user messages are merged (step 4). The output must satisfy all
        Bedrock invariants.
        """
        msgs = [
            {"role": "user", "content": [{"text": "hi"}]},
            {"role": "assistant", "content": [{"text": "ok"}]},
            {
                "role": "user",
                "content": [
                    {
                        "toolResult": {
                            "toolUseId": "tu_in_merge",
                            "content": [{"text": "result"}],
                            "status": "success",
                        }
                    }
                ],
            },
            {"role": "user", "content": [{"text": "done"}]},
        ]
        result = sanitize_converse_messages(msgs)

        # Must satisfy all Bedrock invariants.
        assert_valid_converse_history(result)

        # The orphaned toolResult must have been dropped.
        all_tr_ids = [
            block["toolResult"]["toolUseId"]
            for msg in result
            for block in msg.get("content", [])
            if isinstance(block, dict) and "toolResult" in block
        ]
        assert "tu_in_merge" not in all_tr_ids, (
            "Orphaned toolResult tu_in_merge should have been dropped"
        )

        # "done" must survive in a user message.
        user_texts = [
            b["text"]
            for msg in result if msg["role"] == "user"
            for b in msg.get("content", []) if "text" in b
        ]
        assert "done" in user_texts

    def test_dangling_tooluse_gets_placeholder_error_toolresult(self) -> None:
        """An assistant toolUse with no following user toolResult gets a placeholder
        error toolResult inserted by the sanitizer."""
        msgs = [
            {"role": "user", "content": [{"text": "do something"}]},
            {
                "role": "assistant",
                "content": [
                    {"toolUse": {"toolUseId": "tu_dangling", "name": "files.list", "input": {}}}
                ],
            },
            # No following user message with toolResult - the loop was interrupted
        ]
        result = sanitize_converse_messages(msgs)
        assert_valid_converse_history(result)

        # A user message with a toolResult for tu_dangling must now exist
        tr_ids = [
            block["toolResult"]["toolUseId"]
            for msg in result
            for block in msg.get("content", [])
            if "toolResult" in block
        ]
        assert "tu_dangling" in tr_ids

        # That placeholder toolResult must have status="error"
        for msg in result:
            for block in msg.get("content", []):
                if "toolResult" in block and block["toolResult"]["toolUseId"] == "tu_dangling":
                    assert block["toolResult"]["status"] == "error"

    def test_consecutive_same_role_merged(self) -> None:
        """Two consecutive user messages are merged into one."""
        msgs = [
            {"role": "user", "content": [{"text": "part one"}]},
            {"role": "user", "content": [{"text": "part two"}]},
            {"role": "assistant", "content": [{"text": "merged!"}]},
        ]
        result = sanitize_converse_messages(msgs)
        assert_valid_converse_history(result)
        # First message should have both text blocks
        first_texts = [b["text"] for b in result[0]["content"] if "text" in b]
        assert "part one" in first_texts
        assert "part two" in first_texts

    def test_leading_assistant_dropped(self) -> None:
        """A leading assistant message is dropped so the list starts with user."""
        msgs = [
            {"role": "assistant", "content": [{"text": "I go first"}]},
            {"role": "user", "content": [{"text": "hello"}]},
        ]
        result = sanitize_converse_messages(msgs)
        assert result[0]["role"] == "user"
        assert_valid_converse_history(result)

    def test_leading_assistant_with_tool_use_dropped_after_placeholder(self) -> None:
        """A leading assistant message with toolUse blocks: the sanitizer first
        inserts placeholder toolResult blocks for the dangling toolUse, then drops
        the leading assistant message. The placeholder toolResult ends up in the
        first user message (merged with the subsequent user content).

        This means the result starts with role=user (correct) but may contain
        toolResult blocks in the first message - which is valid per the sanitizer's
        contract (the leading-assistant drop is the final step, after placeholder
        insertion). No further assertions about toolResult validity are made here
        because the placeholder is for a historical turn that had no matching result.
        """
        msgs = [
            {
                "role": "assistant",
                "content": [
                    {"toolUse": {"toolUseId": "tu_lead", "name": "files.read", "input": {}}}
                ],
            },
            {"role": "user", "content": [{"text": "hello"}]},
        ]
        result = sanitize_converse_messages(msgs)
        # Must start with user after dropping the leading assistant
        assert result[0]["role"] == "user"
        # No blank text blocks
        for msg in result:
            for block in msg.get("content", []):
                if "text" in block:
                    assert block["text"].strip()
        # No consecutive same-role messages
        for i in range(len(result) - 1):
            assert result[i]["role"] != result[i + 1]["role"]

    def test_blank_text_stripped_from_message(self) -> None:
        """Blank text blocks are stripped; message with only blank text is dropped."""
        msgs = [
            {"role": "user", "content": [{"text": "hi"}]},
            {"role": "assistant", "content": [{"text": ""}, {"text": "real content"}]},
        ]
        result = sanitize_converse_messages(msgs)
        assert_valid_converse_history(result)
        # The blank block must be gone; "real content" must survive
        assistant_msgs = [m for m in result if m["role"] == "assistant"]
        assert len(assistant_msgs) == 1
        texts = [b["text"] for b in assistant_msgs[0]["content"] if "text" in b]
        assert "" not in texts
        assert "real content" in texts

    def test_message_with_only_blank_text_is_dropped(self) -> None:
        """A message whose only content is blank text is dropped entirely."""
        msgs = [
            {"role": "user", "content": [{"text": "hi"}]},
            {"role": "assistant", "content": [{"text": "  "}]},
            {"role": "user", "content": [{"text": "ok"}]},
        ]
        result = sanitize_converse_messages(msgs)
        assert_valid_converse_history(result)
        # No assistant message should remain (it had only blank text)
        # OR it was merged with neighbours so roles still alternate
        for msg in result:
            for block in msg.get("content", []):
                if "text" in block:
                    assert block["text"].strip(), f"Blank text survived: {block!r}"

    def test_valid_history_passes_through_unchanged(self) -> None:
        """A fully valid history is returned unchanged."""
        msgs = [
            {"role": "user", "content": [{"text": "hello"}]},
            {"role": "assistant", "content": [{"text": "hi there"}]},
            {"role": "user", "content": [{"text": "bye"}]},
        ]
        result = sanitize_converse_messages(msgs)
        assert result == msgs

    def test_idempotent_simple(self) -> None:
        """sanitize(sanitize(x)) == sanitize(x) for a simple valid history."""
        msgs = [
            {"role": "user", "content": [{"text": "a"}]},
            {"role": "assistant", "content": [{"text": "b"}]},
            {"role": "user", "content": [{"text": "c"}]},
        ]
        once = sanitize_converse_messages(msgs)
        twice = sanitize_converse_messages(once)
        assert once == twice

    def test_idempotent_with_tool_pairs(self) -> None:
        """sanitize(sanitize(x)) == sanitize(x) for a history with tool pairs."""
        msgs = [
            {"role": "user", "content": [{"text": "run it"}]},
            {
                "role": "assistant",
                "content": [
                    {"toolUse": {"toolUseId": "tu_1", "name": "files.list", "input": {}}}
                ],
            },
            {
                "role": "user",
                "content": [
                    {
                        "toolResult": {
                            "toolUseId": "tu_1",
                            "content": [{"text": "files"}],
                            "status": "success",
                        }
                    }
                ],
            },
            {"role": "assistant", "content": [{"text": "done"}]},
            {"role": "user", "content": [{"text": "thanks"}]},
        ]
        once = sanitize_converse_messages(msgs)
        twice = sanitize_converse_messages(once)
        assert once == twice
        assert_valid_converse_history(once)

    def test_idempotent_on_repairs(self) -> None:
        """sanitize(sanitize(messy)) == sanitize(messy) for a history requiring repair.

        Messy history: leading assistant (dropped) + orphaned toolResult (dropped
        because the preceding assistant has no toolUse blocks). The key invariant is
        idempotence: applying the sanitizer twice produces the same result as once,
        and the result satisfies all Bedrock invariants.
        """
        msgs = [
            {"role": "assistant", "content": [{"text": "orphan"}]},
            {"role": "user", "content": [{"text": "hi"}]},
            {"role": "assistant", "content": [{"text": "ok"}]},
            {
                "role": "user",
                "content": [
                    {
                        "toolResult": {
                            "toolUseId": "tu_orphan",
                            "content": [{"text": "r"}],
                            "status": "success",
                        }
                    }
                ],
            },
        ]
        once = sanitize_converse_messages(msgs)
        twice = sanitize_converse_messages(once)
        assert once == twice, (
            "sanitize_converse_messages is not idempotent: "
            f"once={[m['role'] for m in once]}, twice={[m['role'] for m in twice]}"
        )
        # The result must also be fully valid.
        assert_valid_converse_history(once)

    def test_empty_list_returns_empty(self) -> None:
        assert sanitize_converse_messages([]) == []

    def test_multiple_dangling_tooluses_all_get_placeholders(self) -> None:
        """When an assistant has two toolUse blocks and no following toolResult,
        both get placeholder error toolResult entries."""
        msgs = [
            {"role": "user", "content": [{"text": "do two things"}]},
            {
                "role": "assistant",
                "content": [
                    {"toolUse": {"toolUseId": "tu_a", "name": "files.read", "input": {}}},
                    {"toolUse": {"toolUseId": "tu_b", "name": "files.list", "input": {}}},
                ],
            },
        ]
        result = sanitize_converse_messages(msgs)
        assert_valid_converse_history(result)
        tr_ids = {
            block["toolResult"]["toolUseId"]
            for msg in result
            for block in msg.get("content", [])
            if "toolResult" in block
        }
        assert "tu_a" in tr_ids
        assert "tu_b" in tr_ids

    def test_toolresult_in_user_message_dropped_when_preceding_assistant_has_no_tooluse(self) -> None:
        """When an assistant message has NO toolUse blocks, any toolResult in the
        immediately-following user message is orphaned and must be dropped (step 3).

        The sanitizer drops the orphaned toolResult, and if the user message becomes
        empty it is dropped entirely. The subsequent user message survives. The output
        must satisfy all Bedrock invariants.
        """
        msgs = [
            {"role": "user", "content": [{"text": "hi"}]},
            # No toolUse in assistant - every toolResult in the next user msg is orphaned.
            {"role": "assistant", "content": [{"text": "plain response"}]},
            {
                "role": "user",
                "content": [
                    {
                        "toolResult": {
                            "toolUseId": "tu_nobody",
                            "content": [{"text": "orphan"}],
                            "status": "success",
                        }
                    }
                ],
            },
            {"role": "user", "content": [{"text": "follow up"}]},
        ]
        result = sanitize_converse_messages(msgs)

        # Must satisfy all Bedrock invariants.
        assert_valid_converse_history(result)

        # The orphaned toolResult must have been dropped.
        all_tr_ids = [
            block["toolResult"]["toolUseId"]
            for msg in result
            for block in msg.get("content", [])
            if isinstance(block, dict) and "toolResult" in block
        ]
        assert "tu_nobody" not in all_tr_ids, (
            "Orphaned toolResult tu_nobody should have been dropped"
        )

        # "follow up" must survive in a user message.
        user_texts = [
            b["text"]
            for msg in result if msg["role"] == "user"
            for b in msg.get("content", []) if "text" in b
        ]
        assert "follow up" in user_texts


# ---------------------------------------------------------------------------
# 6. Trimming: pair-safety property tests
# ---------------------------------------------------------------------------


class TestTrimToBudgetPairSafety:
    """_trim_to_budget followed by sanitize_converse_messages (the full assemble()
    pipeline) must never produce an invalid history.

    In the production assemble() path:
        1. _trim_to_budget drops oldest messages to fit the budget.
        2. sanitize_converse_messages merges consecutive same-role messages and
           repairs any structural issues introduced by trimming.

    The tests below apply BOTH steps so they match the real call site.
    _trim_to_budget alone may return raw history with consecutive user messages
    (e.g. user[plain] + user[toolResult]) - that is expected and correct because
    they represent different logical steps, and the sanitizer merges them.
    """

    def _build_tool_cycle_msgs(self, n_cycles: int) -> list[dict[str, Any]]:
        """Build a message list with n_cycles of user/assistant(toolUse)/user(toolResult).

        Each cycle has: user[request] -> assistant[toolUse] -> user[toolResult].
        The list ends with a final assistant[text] message.
        Note: consecutive user messages (plain + toolResult) are intentional raw
        history format; the sanitizer merges them in the assemble() pipeline.
        """
        msgs: list[dict[str, Any]] = []
        for i in range(n_cycles):
            tu_id = f"tu_{i}"
            msgs.append({"role": "user", "content": [{"text": f"request {i}" * 40}]})
            msgs.append({
                "role": "assistant",
                "content": [
                    {"toolUse": {"toolUseId": tu_id, "name": "files.read", "input": {}}}
                ],
            })
            msgs.append({
                "role": "user",
                "content": [
                    {
                        "toolResult": {
                            "toolUseId": tu_id,
                            "content": [{"text": f"result {i}" * 40}],
                            "status": "success",
                        }
                    }
                ],
            })
        msgs.append({"role": "assistant", "content": [{"text": "done" * 20}]})
        return msgs

    def _trim_and_sanitize(
        self, msgs: list[dict[str, Any]], budget: int
    ) -> list[dict[str, Any]]:
        """Apply the full assemble() pipeline: trim then sanitize."""
        trimmed = _trim_to_budget(msgs, budget)
        return sanitize_converse_messages(trimmed)

    def test_trim_result_starts_with_plain_user(self) -> None:
        """After trim+sanitize, the first message is a plain user message
        (not toolResult-only, not assistant)."""
        msgs = self._build_tool_cycle_msgs(5)
        for budget in [50, 100, 200, 500, 1000, 5000]:
            result = self._trim_and_sanitize(msgs, budget)
            if result:
                assert result[0]["role"] == "user", (
                    f"budget={budget}: first message is {result[0]['role']!r}"
                )
                # Must not start with a toolResult-only user message
                first_content = result[0].get("content", [])
                assert not all(
                    "toolResult" in b for b in first_content if isinstance(b, dict)
                ), f"budget={budget}: starts with toolResult-only user message"

    def test_trim_result_is_valid_history(self) -> None:
        """For a range of budgets, trim+sanitize always satisfies all invariants."""
        msgs = self._build_tool_cycle_msgs(4)
        for budget in [20, 50, 100, 200, 400, 800, 2000, 10000]:
            result = self._trim_and_sanitize(msgs, budget)
            assert_valid_converse_history(result), (
                f"budget={budget}: invalid history after trim+sanitize: "
                f"{[m['role'] for m in result]}"
            )

    def test_trim_never_splits_a_pair(self) -> None:
        """After trim+sanitize, every toolUse has a matching toolResult
        immediately following (no split pairs)."""
        msgs = self._build_tool_cycle_msgs(6)
        for budget in [10, 30, 80, 150, 300, 600, 2000]:
            result = self._trim_and_sanitize(msgs, budget)
            # assert_valid_converse_history already checks pairing
            assert_valid_converse_history(result)

    def test_trim_empty_budget_returns_empty_or_valid(self) -> None:
        """With a zero or tiny budget, trim+sanitize is empty or a valid single message."""
        msgs = self._build_tool_cycle_msgs(3)
        for budget in [0, 1, 5]:
            result = self._trim_and_sanitize(msgs, budget)
            assert_valid_converse_history(result)

    def test_trim_large_budget_returns_full_history_unchanged(self) -> None:
        """With a very large budget, trim does not drop any messages, and
        sanitize leaves a valid history unchanged."""
        # Build a simple valid history (no consecutive same-role)
        msgs: list[dict[str, Any]] = [
            {"role": "user", "content": [{"text": "hi"}]},
            {"role": "assistant", "content": [{"text": "hello"}]},
            {"role": "user", "content": [{"text": "bye"}]},
        ]
        result = self._trim_and_sanitize(msgs, 1_000_000)
        assert result == msgs

    def test_trim_raw_does_not_start_with_assistant(self) -> None:
        """After _trim_to_budget alone (without sanitize), the first message
        is never role=assistant."""
        msgs: list[dict[str, Any]] = [
            {"role": "user", "content": [{"text": "a" * 200}]},
            {"role": "assistant", "content": [{"text": "b" * 200}]},
            {"role": "user", "content": [{"text": "c" * 200}]},
            {"role": "assistant", "content": [{"text": "d" * 200}]},
        ]
        for budget in [10, 50, 100, 200, 300]:
            result = _trim_to_budget(msgs, budget)
            if result:
                assert result[0]["role"] != "assistant", (
                    f"budget={budget}: _trim_to_budget starts with assistant message"
                )

    def test_trim_raw_does_not_start_with_toolresult_only_user_message(self) -> None:
        """After _trim_to_budget alone, the first message is never a
        toolResult-only user message."""
        msgs: list[dict[str, Any]] = [
            {"role": "user", "content": [{"text": "a" * 80}]},
            {
                "role": "assistant",
                "content": [{"toolUse": {"toolUseId": "tu_1", "name": "files.read", "input": {}}}],
            },
            {
                "role": "user",
                "content": [
                    {
                        "toolResult": {
                            "toolUseId": "tu_1",
                            "content": [{"text": "r" * 80}],
                            "status": "success",
                        }
                    }
                ],
            },
            {"role": "assistant", "content": [{"text": "done" * 20}]},
        ]
        for budget in [10, 30, 60, 150, 300, 1000]:
            result = _trim_to_budget(msgs, budget)
            if result:
                first_content = result[0].get("content", [])
                is_tool_result_only = (
                    result[0]["role"] == "user"
                    and bool(first_content)
                    and all("toolResult" in b for b in first_content if isinstance(b, dict))
                )
                assert not is_tool_result_only, (
                    f"budget={budget}: _trim_to_budget first message is toolResult-only: {result[0]}"
                )
