/// Tests/EchoTests/SoulAuditNotificationTests.swift
/// soul.audit notification to events.db row.
///
/// Tests the two observable surfaces:
///   1. SoulAuditParams Codable round-trip (the struct in RPCSchema.swift).
///   2. EventRow field-mapping logic for the soul.audit handler
///      (the mapping code lives in AppDelegate.onBrainConnected; we replicate it
///      here rather than instantiating AppDelegate, which requires a live
///      NSApplication + BrainProcess. The logic is simple enough that a
///      co-located mirror is the right trade-off; any drift will be caught
///      when both versions are present in the same PR review).
///
/// Test cases:
///   T1  SoulAuditParams Codable round-trip: success variant (all fields).
///   T2  SoulAuditParams Codable round-trip: blocked variant (reason non-nil).
///   T3  SoulAuditParams Codable round-trip: reason nil (success, no reason field).
///   T4  EventRow mapping: success audit -> correct tool / args_summary / result_summary
///       / user_confirmed / outcome / reason / command_full.
///   T5  EventRow mapping: blocked audit -> outcome="blocked", result_summary=reason,
///       reason column = reason.
///   T6  EventRow mapping: user_confirmed=true -> userConfirmed=1.
///   T7  EventRow mapping: user_confirmed=false -> userConfirmed=0.
///   T8  args_summary includes section:operation prefix.
///   T9  args_summary appends truncated reason when present.
///   T10 command_full is always nil (soul content is never logged).
///   T11 EventLog integration: append soul.audit EventRow and verify it is
///       queryable by tool="soul.edit" and outcome="blocked".
///   T13 soul.audit payload with turn_id -> EventRow.turnId populated.
///   T14 soul.audit payload without turn_id -> EventRow.turnId is nil (back-compat).
///
/// Run:  swift test --enable-xctest --disable-swift-testing

import XCTest
@testable import Echo

final class SoulAuditNotificationTests: XCTestCase {

    // MARK: - Fixtures

    /// Build a SoulAuditParams JSON payload and decode it.
    private func decode(_ dict: [String: Any]) throws -> SoulAuditParams {
        let data = try JSONSerialization.data(withJSONObject: dict)
        return try JSONDecoder().decode(SoulAuditParams.self, from: data)
    }

    private var successPayload: [String: Any] {
        [
            "tool": "soul.edit",
            "section": "preferences",
            "operation": "update",
            "outcome": "success",
            "reason": NSNull(),
            "old_version": 3,
            "new_version": 4,
            "user_confirmed": true,
            // turn_id absent - tests that optional decoding is back-compatible.
        ]
    }

    private var blockedPayload: [String: Any] {
        [
            "tool": "soul.edit",
            "section": "principles",
            "operation": "replace_principle",
            "outcome": "blocked",
            "reason": "Proposed edit violates immutability constraint on core-principles section.",
            "old_version": 5,
            "new_version": 5,
            "user_confirmed": false,
        ]
    }

    /// Payload that includes a turn_id (agent-turn-sourced audit event).
    private var turnIdPayload: [String: Any] {
        [
            "tool": "soul.edit",
            "section": "preferences",
            "operation": "update",
            "outcome": "success",
            "reason": NSNull(),
            "old_version": 7,
            "new_version": 8,
            "user_confirmed": true,
            "turn_id": "turn-abc-123",
        ]
    }

    // MARK: - T1: success round-trip

    func test_T1_successPayload_roundTrip() throws {
        let p = try decode(successPayload)
        XCTAssertEqual(p.tool, "soul.edit")
        XCTAssertEqual(p.section, "preferences")
        XCTAssertEqual(p.operation, "update")
        XCTAssertEqual(p.outcome, "success")
        XCTAssertNil(p.reason)
        XCTAssertEqual(p.old_version, 3)
        XCTAssertEqual(p.new_version, 4)
        XCTAssertTrue(p.user_confirmed)
    }

    // MARK: - T2: blocked round-trip

    func test_T2_blockedPayload_roundTrip() throws {
        let p = try decode(blockedPayload)
        XCTAssertEqual(p.tool, "soul.edit")
        XCTAssertEqual(p.section, "principles")
        XCTAssertEqual(p.outcome, "blocked")
        XCTAssertNotNil(p.reason)
        XCTAssertTrue(p.reason!.contains("immutability"))
        XCTAssertEqual(p.old_version, 5)
        XCTAssertEqual(p.new_version, 5)
        XCTAssertFalse(p.user_confirmed)
    }

    // MARK: - T3: reason nil

    func test_T3_reasonNil_decodesOk() throws {
        var d = successPayload
        d["reason"] = NSNull()
        let p = try decode(d)
        XCTAssertNil(p.reason)
    }

    // MARK: - T4: EventRow mapping success

    func test_T4_eventRow_success_fields() throws {
        let audit = try decode(successPayload)
        let row = makeEventRow(from: audit)

        XCTAssertEqual(row.tool, "soul.edit")
        XCTAssertEqual(row.outcome, "success")
        XCTAssertEqual(row.userConfirmed, 1)
        XCTAssertNil(row.commandFull, "command_full must be nil for soul.audit rows (soul content is never logged)")
        // result_summary for success = "v<old>→v<new>"
        XCTAssertEqual(row.resultSummary, "v3→v4")
        // reason column is nil for success
        XCTAssertNil(row.reason)
    }

    // MARK: - T5: EventRow mapping blocked

    func test_T5_eventRow_blocked_fields() throws {
        let audit = try decode(blockedPayload)
        let row = makeEventRow(from: audit)

        XCTAssertEqual(row.tool, "soul.edit")
        XCTAssertEqual(row.outcome, "blocked")
        XCTAssertEqual(row.userConfirmed, 0)
        XCTAssertNil(row.commandFull, "command_full must be nil for soul.audit rows (soul content is never logged)")
        // result_summary for blocked = the reason string
        XCTAssertEqual(row.resultSummary, audit.reason)
        // reason column should be populated
        XCTAssertEqual(row.reason, audit.reason)
    }

    // MARK: - T6: user_confirmed = true → 1

    func test_T6_userConfirmedTrue_maps_to_1() throws {
        var d = successPayload
        d["user_confirmed"] = true
        let p = try decode(d)
        let row = makeEventRow(from: p)
        XCTAssertEqual(row.userConfirmed, 1)
    }

    // MARK: - T7: user_confirmed = false → 0

    func test_T7_userConfirmedFalse_maps_to_0() throws {
        var d = successPayload
        d["user_confirmed"] = false
        let p = try decode(d)
        let row = makeEventRow(from: p)
        XCTAssertEqual(row.userConfirmed, 0)
    }

    // MARK: - T8: args_summary prefix is section:operation

    func test_T8_argsSummary_prefix() throws {
        let audit = try decode(successPayload)
        let row = makeEventRow(from: audit)
        XCTAssertTrue(row.argsSummary?.hasPrefix("preferences:update") ?? false,
                      "args_summary must start with '<section>:<operation>'")
    }

    // MARK: - T9: args_summary appends truncated reason

    func test_T9_argsSummary_truncates_long_reason() throws {
        let longReason = String(repeating: "x", count: 200)
        var d = blockedPayload
        d["reason"] = longReason
        let audit = try decode(d)
        let row = makeEventRow(from: audit)

        guard let summary = row.argsSummary else {
            XCTFail("args_summary must not be nil when reason is present")
            return
        }
        // Must include the section:operation prefix.
        XCTAssertTrue(summary.hasPrefix("principles:replace_principle"))
        // Must truncate the reason (120-char limit + ellipsis).
        XCTAssertTrue(summary.contains("…"),
                      "Long reason must be truncated with ellipsis in args_summary")
        // Total length must be less than 200 + prefix - i.e. truncation happened.
        XCTAssertLessThan(summary.count, longReason.count + 50,
                          "args_summary should be shorter than the raw reason + prefix")
    }

    // MARK: - T10: command_full is always nil (soul content is never logged)

    func test_T10_commandFull_always_nil() throws {
        for payload in [successPayload, blockedPayload] {
            let audit = try decode(payload)
            let row = makeEventRow(from: audit)
            XCTAssertNil(row.commandFull,
                         "soul.audit rows must never populate command_full")
        }
    }

    // MARK: - T11: EventLog integration - append and query

    func test_T11_eventLog_soul_audit_rows_queryable() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoulAuditTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dbURL = tmpDir.appendingPathComponent("events.db")
        let log = EventLog()
        try await log.open(at: dbURL)
        defer { Task { try? await log.close() } }

        // Write a "success" soul.audit row.
        let successAudit = try decode(successPayload)
        let successRow = makeEventRow(from: successAudit)
        _ = try await log.append(event: successRow)

        // Write a "blocked" soul.audit row.
        let blockedAudit = try decode(blockedPayload)
        let blockedRow = makeEventRow(from: blockedAudit)
        _ = try await log.append(event: blockedRow)

        // Query by tool.
        let byTool = try await log.query(
            turnId: nil, tool: "soul.edit", since: nil, outcome: nil, limit: 50)
        XCTAssertEqual(byTool.count, 2, "Both soul.audit rows should be queryable by tool")

        // Query by outcome=blocked - should find exactly the blocked row.
        let blockedRows = try await log.query(
            turnId: nil, tool: nil, since: nil, outcome: "blocked", limit: 50)
        XCTAssertEqual(blockedRows.count, 1)
        XCTAssertEqual(blockedRows[0].outcome, "blocked")
        XCTAssertEqual(blockedRows[0].tool, "soul.edit")
        XCTAssertNotNil(blockedRows[0].reason,
                        "Blocked soul.audit row must preserve reason in events.db")
        XCTAssertNil(blockedRows[0].commandFull,
                     "command_full must remain nil in persisted soul.audit rows")

        // The success row must have resultSummary "v3→v4".
        let successRows = try await log.query(
            turnId: nil, tool: nil, since: nil, outcome: "success", limit: 50)
        XCTAssertEqual(successRows.count, 1)
        XCTAssertEqual(successRows[0].resultSummary, "v3→v4")
        XCTAssertEqual(successRows[0].userConfirmed, 1)
    }

    // MARK: - soul.rollback tool variant

    func test_T12_soulRollback_tool_field() throws {
        var d = successPayload
        d["tool"] = "soul.rollback"
        d["section"] = "full"
        d["operation"] = "restore_v3"
        let audit = try decode(d)
        let row = makeEventRow(from: audit)
        XCTAssertEqual(row.tool, "soul.rollback")
        XCTAssertTrue(row.argsSummary?.hasPrefix("full:restore_v3") ?? false)
    }

    // MARK: - T13: payload with turn_id populates EventRow.turnId

    func test_T13_turnId_populated_when_present() throws {
        let audit = try decode(turnIdPayload)
        XCTAssertEqual(audit.turn_id, "turn-abc-123",
                       "SoulAuditParams must decode turn_id when present in payload")
        let row = makeEventRow(from: audit)
        XCTAssertEqual(row.turnId, "turn-abc-123",
                       "EventRow.turnId must be set from audit.turn_id for Activity Log correlation")
    }

    // MARK: - T14: payload without turn_id leaves EventRow.turnId nil (back-compat)

    func test_T14_turnId_nil_when_absent() throws {
        // successPayload does not include turn_id - simulates legacy / heartbeat payloads.
        let audit = try decode(successPayload)
        XCTAssertNil(audit.turn_id,
                     "SoulAuditParams.turn_id must be nil when absent from payload")
        let row = makeEventRow(from: audit)
        XCTAssertNil(row.turnId,
                     "EventRow.turnId must be nil when turn_id is absent from audit payload")
    }

    // MARK: - T15: EventLog integration with turn_id

    func test_T15_eventLog_turnId_queryable() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoulAuditTurnIdTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dbURL = tmpDir.appendingPathComponent("events.db")
        let log = EventLog()
        try await log.open(at: dbURL)
        defer { Task { try? await log.close() } }

        // Write a soul.audit row with a turn_id.
        let turnAudit = try decode(turnIdPayload)
        let turnRow = makeEventRow(from: turnAudit)
        _ = try await log.append(event: turnRow)

        // Write a soul.audit row without a turn_id (heartbeat / legacy).
        let noTurnAudit = try decode(successPayload)
        let noTurnRow = makeEventRow(from: noTurnAudit)
        _ = try await log.append(event: noTurnRow)

        // Query by turn_id - should return only the first row.
        let byTurn = try await log.query(
            turnId: "turn-abc-123", tool: nil, since: nil, outcome: nil, limit: 50)
        XCTAssertEqual(byTurn.count, 1,
                       "Only the row with matching turn_id should be returned")
        XCTAssertEqual(byTurn[0].turnId, "turn-abc-123")
        XCTAssertEqual(byTurn[0].tool, "soul.edit")

        // Query without turn_id filter - both rows should be present.
        let all = try await log.query(
            turnId: nil, tool: "soul.edit", since: nil, outcome: nil, limit: 50)
        XCTAssertEqual(all.count, 2, "Both soul.audit rows should be present regardless of turn_id")

        // The no-turn_id row should have nil turnId in the db.
        let noTurnRows = all.filter { $0.turnId == nil }
        XCTAssertEqual(noTurnRows.count, 1,
                       "Row without turn_id should persist with nil turnId in events.db")
    }

    // MARK: - Helper: mirrors the AppDelegate soul.audit handler field mapping

    /// Mirrors the field-mapping logic from AppDelegate.onBrainConnected soul.audit handler.
    /// Any change to the handler must be reflected here and vice-versa.
    /// Includes turn_id passthrough for Activity Log correlation.
    private func makeEventRow(from audit: SoulAuditParams) -> EventRow {
        var argsSummary = "\(audit.section):\(audit.operation)"
        if let reason = audit.reason {
            let truncated = reason.count > 120 ? String(reason.prefix(120)) + "…" : reason
            argsSummary += "; reason: \(truncated)"
        }

        let resultSummary: String
        if audit.outcome == "success" {
            resultSummary = "v\(audit.old_version)→v\(audit.new_version)"
        } else {
            resultSummary = audit.reason ?? "blocked"
        }

        return EventRow(
            turnId: audit.turn_id,   // correlate with Activity Log turn_id
            tool: audit.tool,
            argsSummary: argsSummary,
            resultSummary: resultSummary,
            userConfirmed: audit.user_confirmed ? 1 : 0,
            outcome: audit.outcome,
            reason: audit.reason,
            commandFull: nil
        )
    }
}
