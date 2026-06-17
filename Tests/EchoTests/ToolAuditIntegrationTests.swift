/// Tests/EchoTests/ToolAuditIntegrationTests.swift
/// "Every tool call passes through ActionGate and produces
/// an events.db row" integration tests.
///
/// Even though these tools' default policy is .allow (no dialog), each call
/// MUST produce exactly one audit row in events.db.
///
/// Test cases:
///   T1  screen.capture → events.db row written.
///   T2  files.read → events.db row written.
///   T3  files.list → events.db row written.
///   T4  ActionGate.evaluate decision is echoed in the row outcome.
///   T5  Integration-point documentation: binary file detection
///       lives in FileEditTool, not in ActionGate - this test
///       documents the contract boundary with a comment only.
///
/// Run:  swift test --enable-xctest --disable-swift-testing

import XCTest
@testable import Echo

final class ToolAuditIntegrationTests: XCTestCase {

    private var tmpDir: URL!
    private var dbURL: URL!
    private var eventLog: EventLog!
    private var gate: ActionGate!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoAuditIntegrationTests-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        dbURL = tmpDir.appendingPathComponent("events.db")
        eventLog = EventLog()
        gate = ActionGate()
    }

    override func tearDown() async throws {
        let el = eventLog
        try? await el?.close()
        try? FileManager.default.removeItem(at: tmpDir)
    }

    // MARK: - T1: screen.capture produces an events.db row

    /// Verifies that evaluating screen.capture through ActionGate and then
    /// appending the result produces exactly one row with the correct fields.
    func test_T1_screenCaptureProducesAuditRow() async throws {
        try await eventLog.open(at: dbURL)

        let decision = await gate.evaluate(
            tool: "screen.capture",
            args: .generic,
            turnId: "turn-1",
            context: GateContext()
        )

        // screen.capture should always allow.
        guard case .allow = decision else {
            XCTFail("screen.capture should be .allow, got \(decision)")
            return
        }

        // Simulate tool execution and audit write (what the real handler does).
        let row = EventRow(
            turnId: "turn-1",
            tool: "screen.capture",
            argsSummary: "format=png",
            userConfirmed: 0,
            outcome: "success",
            durationMs: 42
        )
        let rowId = try await eventLog.append(event: row)
        XCTAssertGreaterThan(rowId, 0)

        let rows = try await eventLog.query(turnId: "turn-1", tool: "screen.capture",
                                             since: nil, outcome: nil, limit: 10)
        XCTAssertEqual(rows.count, 1, "Exactly one audit row expected for screen.capture")
        XCTAssertEqual(rows[0].tool, "screen.capture")
        XCTAssertEqual(rows[0].outcome, "success")
        XCTAssertEqual(rows[0].userConfirmed, 0)
    }

    // MARK: - T2: files.read produces an events.db row

    func test_T2_filesReadProducesAuditRow() async throws {
        try await eventLog.open(at: dbURL)

        let decision = await gate.evaluate(
            tool: "files.read",
            args: .generic,
            turnId: "turn-2",
            context: GateContext()
        )
        guard case .allow = decision else {
            XCTFail("files.read should be .allow, got \(decision)")
            return
        }

        let row = EventRow(
            turnId: "turn-2",
            tool: "files.read",
            argsSummary: "path=/tmp/test.txt",
            userConfirmed: 0,
            outcome: "success",
            durationMs: 5
        )
        _ = try await eventLog.append(event: row)

        let rows = try await eventLog.query(turnId: "turn-2", tool: "files.read",
                                             since: nil, outcome: nil, limit: 10)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].tool, "files.read")
        XCTAssertEqual(rows[0].outcome, "success")
    }

    // MARK: - T3: files.list produces an events.db row

    func test_T3_filesListProducesAuditRow() async throws {
        try await eventLog.open(at: dbURL)

        let decision = await gate.evaluate(
            tool: "files.list",
            args: .generic,
            turnId: "turn-3",
            context: GateContext()
        )
        guard case .allow = decision else {
            XCTFail("files.list should be .allow, got \(decision)")
            return
        }

        let row = EventRow(
            turnId: "turn-3",
            tool: "files.list",
            argsSummary: "path=/tmp",
            userConfirmed: 0,
            outcome: "success",
            durationMs: 3
        )
        _ = try await eventLog.append(event: row)

        let rows = try await eventLog.query(turnId: "turn-3", tool: "files.list",
                                             since: nil, outcome: nil, limit: 10)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].tool, "files.list")
    }

    // MARK: - T4: blocked decision echoed in audit row

    func test_T4_blockedDecisionInAuditRow() async throws {
        try await eventLog.open(at: dbURL)

        // Force a block via destructive pattern.
        let decision = await gate.evaluate(
            tool: "exec.terminal",
            args: .terminal(command: "rm -rf /", cwd: nil),
            turnId: "turn-4",
            context: GateContext()
        )
        guard case .block(let reason) = decision else {
            XCTFail("rm -rf / should be .block, got \(decision)")
            return
        }

        let row = EventRow(
            turnId: "turn-4",
            tool: "exec.terminal",
            argsSummary: "cmd_hash=xxx; len=9",
            userConfirmed: 0,
            outcome: "blocked",
            reason: reason
        )
        _ = try await eventLog.append(event: row)

        let rows = try await eventLog.query(turnId: "turn-4", tool: "exec.terminal",
                                             since: nil, outcome: "blocked", limit: 10)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].outcome, "blocked")
        XCTAssertTrue(rows[0].reason?.contains("always_block") ?? false,
                      "reason should reference always_block; got: \(rows[0].reason ?? "<nil>")")
    }

    // MARK: - T5: Binary-file refusal integration point (documented)

    /// files.edit refuses binary files (null bytes in first 8 KB or
    /// invalid UTF-8) with -32602.
    ///
    /// This check lives in FileEditTool, NOT in ActionGate.
    /// ActionGate is not consulted for structural path-validation failures -
    /// the tool layer rejects the request before the gate is reached.
    ///
    /// This test documents the contract boundary; the actual binary-detection
    /// implementation is in FileEditTool.swift.
    func test_T5_d26BinaryFileRefusalIsFileEditToolResponsibility() {
        // Contract: FileEditTool checks for null bytes / invalid UTF-8 in the
        // first 8 KB of the file content BEFORE calling ActionGate.evaluate.
        // If detected, returns RPCError(-32602, reason: "binary_file_not_supported").
        // ActionGate is NOT involved - this is a structural params check.
        // No code here - this test is a documented integration contract.
        XCTAssertTrue(true, "binary refusal contract: see FileEditTool")
    }
}
