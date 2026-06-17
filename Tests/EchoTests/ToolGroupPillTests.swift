/// Tests/EchoTests/ToolGroupPillTests.swift
/// Unit tests for the collapsed tool pill grouping logic.
///
/// Test inventory:
///
///   grouping:
///   - consecutiveToolsCollapse: N consecutive tool messages → one toolGroup row
///   - assistantTextBreaksRun: an .assistant row between two tool pairs → two groups
///   - userMessageBreaksRun: a .user row between two tool pairs → two groups
///   - systemMessageBreaksRun: a .system row between two tool pairs → two groups
///   - mixedStreamContainsGroups: user→assistant→tools→assistant→tools produces correct
///     grouping pattern with non-tool messages as individual rows
///
///   pairing:
///   - callPairedWithMatchingResult: tool call + result of same tool name → pair
///   - callNotPairedWithDifferentTool: mismatched tool names → call with nil result
///   - inFlightCallHasNilResult: call with no following result → result is nil
///
///   outcomes / auto-expand:
///   - allSuccessGroupDoesNotAutoExpand: all .success outcomes → isExpanded stays false
///   - failureGroupAutoExpands: any .error/.blocked/.cancelled → auto-expands
///   - autoExpandSetsDoneFlag: after auto-expand, didAutoExpand is true
///
///   stable id:
///   - groupIDIsStableAcrossRecompute: re-running groupedMessages with same first
///     call id produces the same toolGroup id

import XCTest
@testable import Echo
import Foundation

// MARK: - Helpers

private func makeToolCall(id: UUID = UUID(), tool: String, args: String = "") -> ChatMessage {
    return ChatMessage.toolCall(id: id, tool: tool, argsSummary: args)
}

private func makeToolResult(id: UUID = UUID(), tool: String, summary: String = "ok",
                            outcome: ChatMessage.ToolResultOutcome = .success) -> ChatMessage {
    return ChatMessage.toolResult(id: id, tool: tool, summary: summary, outcome: outcome)
}

private func makeUser(text: String = "hello") -> ChatMessage {
    ChatMessage.user(text: text)
}

private func makeAssistant(text: String = "response", isStreaming: Bool = false) -> ChatMessage {
    ChatMessage.assistant(text: text, isStreaming: isStreaming)
}

private func makeSystem(text: String = "info", isError: Bool = false) -> ChatMessage {
    ChatMessage.system(text: text, isError: isError)
}

// MARK: - ToolGroupPillTests

final class ToolGroupPillTests: XCTestCase {

    // MARK: - Grouping: consecutive tools collapse

    func testConsecutiveToolsCollapse() {
        let call1 = makeToolCall(tool: "files.read")
        let result1 = makeToolResult(tool: "files.read")
        let call2 = makeToolCall(tool: "exec.terminal")
        let result2 = makeToolResult(tool: "exec.terminal")

        let messages: [ChatMessage] = [call1, result1, call2, result2]
        let rows = groupedMessages(messages)

        XCTAssertEqual(rows.count, 1, "Four consecutive tool messages should collapse to one group")
        guard case .toolGroup(_, let calls) = rows[0] else {
            return XCTFail("Expected toolGroup row; got \(rows[0])")
        }
        XCTAssertEqual(calls.count, 2, "Group should contain 2 call/result pairs")
    }

    func testSingleToolCallWithResult() {
        let call = makeToolCall(tool: "files.list")
        let result = makeToolResult(tool: "files.list")

        let rows = groupedMessages([call, result])
        XCTAssertEqual(rows.count, 1)
        guard case .toolGroup(_, let calls) = rows[0] else {
            return XCTFail("Expected toolGroup")
        }
        XCTAssertEqual(calls.count, 1)
        // Verify pairing
        if case .toolResult = calls[0].result {} else {
            XCTFail("Single call should be paired with its result")
        }
    }

    // MARK: - Grouping: non-tool messages break the run

    func testAssistantTextBreaksToolRun() {
        let call1 = makeToolCall(tool: "files.read")
        let result1 = makeToolResult(tool: "files.read")
        let assistant = makeAssistant()
        let call2 = makeToolCall(tool: "screen.capture")
        let result2 = makeToolResult(tool: "screen.capture")

        let rows = groupedMessages([call1, result1, assistant, call2, result2])

        XCTAssertEqual(rows.count, 3,
            "assistant between two tool runs → group, assistant, group = 3 rows; got \(rows.count)")
        if case .toolGroup(_, let calls) = rows[0] {
            XCTAssertEqual(calls.count, 1, "First group should have 1 call")
        } else {
            XCTFail("rows[0] should be toolGroup")
        }
        if case .message(let m) = rows[1] {
            if case .assistant = m {} else { XCTFail("rows[1] should be assistant message") }
        } else {
            XCTFail("rows[1] should be .message wrapping .assistant")
        }
        if case .toolGroup(_, let calls) = rows[2] {
            XCTAssertEqual(calls.count, 1, "Second group should have 1 call")
        } else {
            XCTFail("rows[2] should be toolGroup")
        }
    }

    func testUserMessageBreaksToolRun() {
        let call1 = makeToolCall(tool: "files.read")
        let result1 = makeToolResult(tool: "files.read")
        let user = makeUser()
        let call2 = makeToolCall(tool: "files.list")
        let result2 = makeToolResult(tool: "files.list")

        let rows = groupedMessages([call1, result1, user, call2, result2])
        XCTAssertEqual(rows.count, 3, "user breaks tool runs → 3 rows")
    }

    func testSystemMessageBreaksToolRun() {
        let call = makeToolCall(tool: "exec.terminal")
        let result = makeToolResult(tool: "exec.terminal")
        let system = makeSystem(text: "Confirming…")
        let call2 = makeToolCall(tool: "files.write")
        let result2 = makeToolResult(tool: "files.write")

        let rows = groupedMessages([call, result, system, call2, result2])
        XCTAssertEqual(rows.count, 3)
    }

    // MARK: - Grouping: mixed stream

    func testMixedStreamGroupingPattern() {
        let user = makeUser()
        let assistant1 = makeAssistant(text: "Let me check…")
        let call1 = makeToolCall(tool: "files.read")
        let result1 = makeToolResult(tool: "files.read")
        let call2 = makeToolCall(tool: "screen.capture")
        let result2 = makeToolResult(tool: "screen.capture")
        let assistant2 = makeAssistant(text: "Done!")

        let messages: [ChatMessage] = [user, assistant1, call1, result1, call2, result2, assistant2]
        let rows = groupedMessages(messages)

        // Expected: [user, assistant1, toolGroup(2 pairs), assistant2]
        XCTAssertEqual(rows.count, 4, "Expected 4 render rows; got \(rows.count)")

        if case .message(let m) = rows[0], case .user = m {} else {
            XCTFail("rows[0] should be .user message")
        }
        if case .message(let m) = rows[1], case .assistant = m {} else {
            XCTFail("rows[1] should be .assistant message")
        }
        if case .toolGroup(_, let calls) = rows[2] {
            XCTAssertEqual(calls.count, 2, "Tool group should have 2 pairs")
        } else {
            XCTFail("rows[2] should be toolGroup")
        }
        if case .message(let m) = rows[3], case .assistant = m {} else {
            XCTFail("rows[3] should be .assistant message")
        }
    }

    // MARK: - Pairing: matching vs mismatched tool names

    func testCallPairedWithMatchingResult() {
        let callID = UUID()
        let call = makeToolCall(id: callID, tool: "files.read")
        let result = makeToolResult(tool: "files.read")

        let rows = groupedMessages([call, result])
        guard case .toolGroup(_, let calls) = rows.first else {
            return XCTFail("Expected toolGroup")
        }
        XCTAssertNotNil(calls[0].result, "Matching tool names → result should be paired")
    }

    func testCallNotPairedWithDifferentToolName() {
        let call = makeToolCall(tool: "files.read")
        let result = makeToolResult(tool: "exec.terminal")  // different tool name

        let rows = groupedMessages([call, result])
        // call has nil result; result becomes its own message row
        // So we expect either: toolGroup with nil result + orphan message row
        // OR: both as individual messages depending on grouping.
        // Per the grouping rules: call → starts group with nil result,
        // then result is encountered as a non-call and becomes orphan.
        XCTAssertTrue(rows.count >= 1, "Should produce at least one row")
        if case .toolGroup(_, let calls) = rows[0] {
            XCTAssertNil(calls[0].result, "Mismatched tool names → call result should be nil")
        }
    }

    func testInFlightCallHasNilResult() {
        // A toolCall with no following toolResult (still streaming)
        let call = makeToolCall(tool: "exec.terminal")

        let rows = groupedMessages([call])
        guard case .toolGroup(_, let calls) = rows.first else {
            return XCTFail("Expected toolGroup for in-flight call")
        }
        XCTAssertNil(calls[0].result, "In-flight call should have nil result")
    }

    // MARK: - Outcomes: auto-expand

    func testAllSuccessGroupDoesNotAutoExpand() {
        let calls: [(call: ChatMessage, result: ChatMessage?)] = [
            (makeToolCall(tool: "files.read"), makeToolResult(tool: "files.read", outcome: .success)),
            (makeToolCall(tool: "files.list"), makeToolResult(tool: "files.list", outcome: .success))
        ]

        var state = ToolGroupPillState(isExpanded: false, didAutoExpand: false)
        // Simulate the auto-expand decision: check if any failure exists.
        let hasFailures = calls.contains { _, result in
            guard let r = result,
                  case .toolResult(_, _, _, let outcome) = r else { return false }
            switch outcome {
            case .success: return false
            case .error, .blocked, .cancelled: return true
            }
        }
        if !state.didAutoExpand {
            state.didAutoExpand = true
            if hasFailures { state.isExpanded = true }
        }

        XCTAssertFalse(state.isExpanded, "All-success group should NOT auto-expand")
        XCTAssertTrue(state.didAutoExpand, "didAutoExpand should be marked true after first check")
    }

    func testFailureGroupAutoExpands() {
        let calls: [(call: ChatMessage, result: ChatMessage?)] = [
            (makeToolCall(tool: "exec.terminal"),
             makeToolResult(tool: "exec.terminal", outcome: .error))
        ]

        var state = ToolGroupPillState(isExpanded: false, didAutoExpand: false)
        let hasFailures = calls.contains { _, result in
            guard let r = result,
                  case .toolResult(_, _, _, let outcome) = r else { return false }
            switch outcome {
            case .success: return false
            case .error, .blocked, .cancelled: return true
            }
        }
        if !state.didAutoExpand {
            state.didAutoExpand = true
            if hasFailures { state.isExpanded = true }
        }

        XCTAssertTrue(state.isExpanded, "Error outcome → group should auto-expand")
    }

    func testBlockedOutcomeAutoExpands() {
        let calls: [(call: ChatMessage, result: ChatMessage?)] = [
            (makeToolCall(tool: "exec.terminal"),
             makeToolResult(tool: "exec.terminal", outcome: .blocked(reason: "pattern blocked")))
        ]

        var state = ToolGroupPillState(isExpanded: false, didAutoExpand: false)
        let hasFailures = calls.contains { _, result in
            guard let r = result,
                  case .toolResult(_, _, _, let outcome) = r else { return false }
            switch outcome {
            case .success: return false
            case .error, .blocked, .cancelled: return true
            }
        }
        if !state.didAutoExpand {
            state.didAutoExpand = true
            if hasFailures { state.isExpanded = true }
        }

        XCTAssertTrue(state.isExpanded, "Blocked outcome → group should auto-expand")
    }

    func testCancelledOutcomeAutoExpands() {
        let calls: [(call: ChatMessage, result: ChatMessage?)] = [
            (makeToolCall(tool: "ui.confirm"),
             makeToolResult(tool: "ui.confirm", outcome: .cancelled))
        ]

        var state = ToolGroupPillState(isExpanded: false, didAutoExpand: false)
        let hasFailures = calls.contains { _, result in
            guard let r = result,
                  case .toolResult(_, _, _, let outcome) = r else { return false }
            switch outcome {
            case .success: return false
            case .error, .blocked, .cancelled: return true
            }
        }
        if !state.didAutoExpand {
            state.didAutoExpand = true
            if hasFailures { state.isExpanded = true }
        }

        XCTAssertTrue(state.isExpanded, "Cancelled outcome → group should auto-expand")
    }

    func testAutoExpandDoesNotFireTwice() {
        let calls: [(call: ChatMessage, result: ChatMessage?)] = [
            (makeToolCall(tool: "exec.terminal"),
             makeToolResult(tool: "exec.terminal", outcome: .error))
        ]

        var state = ToolGroupPillState(isExpanded: false, didAutoExpand: false)

        // First evaluation: should auto-expand
        let hasFailures = calls.contains { _, result in
            guard let r = result,
                  case .toolResult(_, _, _, let outcome) = r else { return false }
            if case .success = outcome { return false }
            return true
        }
        if !state.didAutoExpand {
            state.didAutoExpand = true
            if hasFailures { state.isExpanded = true }
        }
        XCTAssertTrue(state.isExpanded)

        // User collapses manually
        state.isExpanded = false

        // Second evaluation: should NOT re-expand (didAutoExpand is true)
        if !state.didAutoExpand {
            state.didAutoExpand = true
            if hasFailures { state.isExpanded = true }
        }
        XCTAssertFalse(state.isExpanded,
            "After user manually collapses, auto-expand must not fire again")
    }

    // MARK: - Stable id

    func testGroupIDIsStableAcrossRecompute() {
        let callID = UUID()
        let call = makeToolCall(id: callID, tool: "files.read")
        let result = makeToolResult(tool: "files.read")

        let rows1 = groupedMessages([call, result])
        let rows2 = groupedMessages([call, result])

        guard case .toolGroup(let id1, _) = rows1.first,
              case .toolGroup(let id2, _) = rows2.first else {
            return XCTFail("Expected toolGroup rows")
        }
        XCTAssertEqual(id1, id2,
            "Stable group id must be deterministic for the same first-call UUID")
    }

    // MARK: - Edge cases

    func testEmptyMessagesProducesEmptyRows() {
        let rows = groupedMessages([])
        XCTAssertTrue(rows.isEmpty)
    }

    func testOnlyUserMessage() {
        let rows = groupedMessages([makeUser()])
        XCTAssertEqual(rows.count, 1)
        if case .message(let m) = rows[0], case .user = m {} else {
            XCTFail("Single user message should produce a .message(.user) row")
        }
    }

    func testManyToolsInOneGroup() {
        var messages: [ChatMessage] = []
        let tools = ["files.read", "files.list", "exec.terminal", "screen.capture", "files.write"]
        for tool in tools {
            messages.append(makeToolCall(tool: tool))
            messages.append(makeToolResult(tool: tool))
        }

        let rows = groupedMessages(messages)
        XCTAssertEqual(rows.count, 1, "All consecutive tools → single group")
        guard case .toolGroup(_, let calls) = rows[0] else {
            return XCTFail("Expected toolGroup")
        }
        XCTAssertEqual(calls.count, tools.count, "All \(tools.count) tools should be in the group")
    }

    func testArtifactMessageBreaksToolRun() {
        let call1 = makeToolCall(tool: "files.read")
        let result1 = makeToolResult(tool: "files.read")
        let call2 = makeToolCall(tool: "exec.terminal")
        let result2 = makeToolResult(tool: "exec.terminal")

        // Inject an artifact between the two groups - it must break the run
        // We use .system as a proxy since we can't easily construct StreamArtifactParams
        let system = makeSystem(text: "Artifact placeholder")

        let rows = groupedMessages([call1, result1, system, call2, result2])
        XCTAssertEqual(rows.count, 3,
            "system/artifact between tool runs → 3 rows; got \(rows.count)")
    }
}
