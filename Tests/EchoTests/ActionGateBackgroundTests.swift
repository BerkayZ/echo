/// Tests/EchoTests/ActionGateBackgroundTests.swift
/// Background safety tests for ActionGate.
///
/// These tests verify the critical safety property:
///   - Background + Confirm-class tool -> .block(reason:"background_no_user")
///     + a would_have events.db row written
///   - Background + write-reversible tool -> .block + would_have row
///   - Background + read-only-safe tool -> .allow (no block, no would_have)
///   - Foreground (non-background) path unchanged
///   - always-allow foreground policy does NOT leak into background
///
/// Test IDs:
///   BG1  background exec.terminal -> block + would_have row
///   BG2  background files.write -> block + would_have row
///   BG3  background ui.set_clipboard -> block + would_have row
///   BG4  background files.read -> allow (read-only safe, no block)
///   BG5  background screen.capture -> allow (read-only safe)
///   BG6  background files.list -> allow (read-only safe)
///   BG7  foreground exec.terminal -> confirm (not block; existing T21 complement)
///   BG8  always-allow foreground policy does NOT grant background access
///   BG9  would_have row has correct fields
///   BG10 background exec.js -> block + would_have row
///   BG11 background input.execute_macro -> block + would_have row
///   BG12 background ui.get_clipboard -> block + would_have row (Confirm class)
///   BG13 heartbeatTurnId flows into would_have row turn_id

import XCTest
@testable import Echo

final class ActionGateBackgroundTests: XCTestCase {

    // MARK: - Setup

    private var log: EventLog!
    private var tmpURL: URL!
    private var gate: ActionGate!
    private let background = GateContext(presentation: .background, echoBundleId: "app.echo.Echo")
    private let foreground = GateContext(presentation: .foreground, echoBundleId: "app.echo.Echo")

    override func setUp() async throws {
        log    = EventLog()
        tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bg-events-\(UUID().uuidString).db")
        try await log.open(at: tmpURL)

        // Inject the EventLog so would_have rows are written.
        gate = ActionGate(
            keychainStore: KeychainStore(serviceName: "app.echo.Echo.policies.test-bg-\(UUID().uuidString)"),
            eventLog: log
        )
    }

    override func tearDown() async throws {
        try? await log.close()
        try? FileManager.default.removeItem(at: tmpURL)
    }

    // MARK: - Helper

    /// Wait for up to `timeout` seconds until `predicate()` returns true.
    private func waitFor(timeout: TimeInterval = 2.0, predicate: @escaping () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await predicate() { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    // MARK: - BG1: background exec.terminal → block + would_have row

    func test_BG1_backgroundTerminalBlockAndWouldHaveRow() async throws {
        let turnId = "heartbeat-20260523T091500Z-0"
        var ctx = background
        ctx.heartbeatTurnId = turnId

        let d = await gate.evaluate(
            tool: "exec.terminal",
            args: .terminal(command: "ls /tmp", cwd: nil),
            turnId: turnId, context: ctx
        )
        if case .block(let reason) = d {
            XCTAssertEqual(reason, "background_no_user")
        } else {
            XCTFail("BG1: exec.terminal in background should be .block, got \(d)")
        }

        // Wait for the async EventLog write to complete.
        await waitFor {
            let rows = try? await self.log.query(
                turnId: turnId, tool: "exec.terminal",
                since: nil, outcome: "would_have", limit: 10)
            return (rows?.count ?? 0) >= 1
        }

        let rows = try await log.query(turnId: turnId, tool: "exec.terminal",
                                        since: nil, outcome: "would_have", limit: 10)
        XCTAssertEqual(rows.count, 1, "BG1: exactly one would_have row")
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.outcome, "would_have")
        XCTAssertEqual(row.turnId, turnId)
        XCTAssertNil(row.userConfirmed, "BG1: userConfirmed must be NULL for would_have rows")
        XCTAssertNil(row.resultSummary, "BG1: resultSummary must be NULL for would_have rows")
        XCTAssertEqual(row.reason, "background_no_user")
        XCTAssertTrue(row.argsSummary?.hasPrefix("WOULD_HAVE:") == true,
                      "BG1: argsSummary must start with WOULD_HAVE: (OQ-1)")
    }

    // MARK: - BG2: background files.write → block + would_have row

    func test_BG2_backgroundFilesWriteBlockAndWouldHaveRow() async throws {
        let turnId = "heartbeat-20260523T091500Z-1"
        var ctx = background
        ctx.heartbeatTurnId = turnId

        let d = await gate.evaluate(
            tool: "files.write",
            args: .fileWrite(path: "/tmp/test.txt", insideWorkdir: false),
            turnId: turnId, context: ctx
        )
        if case .block(let reason) = d {
            XCTAssertEqual(reason, "background_no_user",
                           "BG2: files.write in background must block with background_no_user")
        } else {
            XCTFail("BG2: files.write in background should be .block, got \(d)")
        }

        await waitFor {
            let rows = try? await self.log.query(
                turnId: turnId, tool: "files.write",
                since: nil, outcome: "would_have", limit: 10)
            return (rows?.count ?? 0) >= 1
        }

        let rows = try await log.query(turnId: turnId, tool: "files.write",
                                        since: nil, outcome: "would_have", limit: 10)
        XCTAssertEqual(rows.count, 1, "BG2: exactly one would_have row for files.write")
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.outcome, "would_have")
        XCTAssertNil(row.userConfirmed)
        XCTAssertNil(row.resultSummary)
    }

    // MARK: - BG3: background ui.set_clipboard → block + would_have row

    func test_BG3_backgroundSetClipboardBlockAndWouldHaveRow() async throws {
        let turnId = "heartbeat-20260523T091500Z-2"
        var ctx = background
        ctx.heartbeatTurnId = turnId

        let d = await gate.evaluate(
            tool: "ui.set_clipboard",
            args: .generic,
            turnId: turnId, context: ctx
        )
        if case .block(let reason) = d {
            XCTAssertEqual(reason, "background_no_user",
                           "BG3: ui.set_clipboard in background must block")
        } else {
            XCTFail("BG3: ui.set_clipboard in background should be .block, got \(d)")
        }

        await waitFor {
            let rows = try? await self.log.query(
                turnId: turnId, tool: "ui.set_clipboard",
                since: nil, outcome: "would_have", limit: 10)
            return (rows?.count ?? 0) >= 1
        }

        let rows = try await log.query(turnId: turnId, tool: "ui.set_clipboard",
                                        since: nil, outcome: "would_have", limit: 10)
        XCTAssertEqual(rows.count, 1, "BG3: exactly one would_have row for ui.set_clipboard")
    }

    // MARK: - BG4: background files.read → allow (read-only safe)

    func test_BG4_backgroundFilesReadAllows() async {
        let d = await gate.evaluate(
            tool: "files.read", args: .generic,
            turnId: "bg4-turn", context: background
        )
        if case .allow = d { /* pass */ } else {
            XCTFail("BG4: files.read in background should be .allow (read-only safe), got \(d)")
        }
    }

    // MARK: - BG5: background screen.capture → allow

    func test_BG5_backgroundScreenCaptureAllows() async {
        let d = await gate.evaluate(
            tool: "screen.capture", args: .generic,
            turnId: "bg5-turn", context: background
        )
        if case .allow = d { /* pass */ } else {
            XCTFail("BG5: screen.capture in background should be .allow, got \(d)")
        }
    }

    // MARK: - BG6: background files.list → allow

    func test_BG6_backgroundFilesListAllows() async {
        let d = await gate.evaluate(
            tool: "files.list", args: .generic,
            turnId: "bg6-turn", context: background
        )
        if case .allow = d { /* pass */ } else {
            XCTFail("BG6: files.list in background should be .allow, got \(d)")
        }
    }

    // MARK: - BG7: foreground exec.terminal → confirm (not block)

    func test_BG7_foregroundTerminalIsConfirmNotBlock() async {
        let d = await gate.evaluate(
            tool: "exec.terminal",
            args: .terminal(command: "ls /tmp", cwd: nil),
            turnId: "bg7-turn", context: foreground
        )
        if case .confirm = d { /* pass */ } else {
            XCTFail("BG7: exec.terminal in foreground should be .confirm, got \(d)")
        }
    }

    // MARK: - BG8: foreground always-allow does NOT grant background access

    func test_BG8_alwaysAllowDoesNotLeakToBackground() async throws {
        // Set "always allow" for exec.terminal in the foreground.
        await gate.record(
            tool: "exec.terminal",
            args: .terminal(command: "ls", cwd: nil),
            decision: .allowAlways,
            turnId: "bg8-setup"
        )

        // Background presentation must still block.
        let d = await gate.evaluate(
            tool: "exec.terminal",
            args: .terminal(command: "ls /tmp", cwd: nil),
            turnId: "bg8-turn", context: background
        )
        if case .block(let reason) = d {
            XCTAssertEqual(reason, "background_no_user",
                           "BG8: always-allow foreground policy must NOT override background block")
        } else {
            XCTFail("BG8: exec.terminal must still be blocked in background even with always-allow, got \(d)")
        }
    }

    // MARK: - BG9: would_have row canonical fields

    func test_BG9_wouldHaveRowCanonicalFields() async throws {
        let turnId = "heartbeat-20260523T091500Z-3"
        var ctx = background
        ctx.heartbeatTurnId = turnId

        _ = await gate.evaluate(
            tool: "exec.terminal",
            args: .terminal(command: "open /Applications/Calculator.app", cwd: nil),
            turnId: turnId, context: ctx
        )

        await waitFor {
            let rows = try? await self.log.query(
                turnId: turnId, tool: "exec.terminal",
                since: nil, outcome: "would_have", limit: 5)
            return (rows?.count ?? 0) >= 1
        }

        let rows = try await log.query(turnId: turnId, tool: "exec.terminal",
                                        since: nil, outcome: "would_have", limit: 5)
        guard let row = rows.first else {
            XCTFail("BG9: expected a would_have row")
            return
        }
        // would_have row required fields:
        XCTAssertEqual(row.outcome, "would_have",          "BG9: outcome must be 'would_have'")
        XCTAssertNil(row.userConfirmed,                    "BG9: user_confirmed must be NULL")
        XCTAssertNil(row.resultSummary,                    "BG9: result_summary must be NULL")
        XCTAssertEqual(row.reason, "background_no_user",   "BG9: reason must be background_no_user")
        XCTAssertEqual(row.turnId, turnId,                 "BG9: turn_id must match heartbeat turn id")
        XCTAssertTrue(row.argsSummary?.hasPrefix("WOULD_HAVE:") == true,
                      "BG9: args_summary must begin with WOULD_HAVE: (OQ-1 canonical)")
    }

    // MARK: - BG10: background exec.js → block

    func test_BG10_backgroundExecJsBlock() async {
        let d = await gate.evaluate(
            tool: "exec.js",
            args: .js(code: "console.log(1)", allowNetwork: false),
            turnId: "bg10-turn", context: background
        )
        if case .block(let reason) = d {
            XCTAssertEqual(reason, "background_no_user")
        } else {
            XCTFail("BG10: exec.js in background should be .block, got \(d)")
        }
    }

    // MARK: - BG11: background input.execute_macro → block

    func test_BG11_backgroundMacroBlock() async {
        let d = await gate.evaluate(
            tool: "input.execute_macro",
            args: .generic,
            turnId: "bg11-turn", context: background
        )
        if case .block(let reason) = d {
            XCTAssertEqual(reason, "background_no_user")
        } else {
            XCTFail("BG11: input.execute_macro in background should be .block, got \(d)")
        }
    }

    // MARK: - BG12: background ui.get_clipboard -> block (Confirm class)

    func test_BG12_backgroundGetClipboardBlock() async {
        let d = await gate.evaluate(
            tool: "ui.get_clipboard",
            args: .generic,
            turnId: "bg12-turn", context: background
        )
        if case .block(let reason) = d {
            XCTAssertEqual(reason, "background_no_user",
                           "BG12: ui.get_clipboard must block in background")
        } else {
            XCTFail("BG12: ui.get_clipboard in background should be .block, got \(d)")
        }
    }

    // MARK: - BG13: heartbeatTurnId flows into would_have row turn_id

    func test_BG13_heartbeatTurnIdFlowsIntoRow() async throws {
        let heartbeatTurnId = "heartbeat-20260523T120000Z-4"
        let localTurnId     = "local-dispatcher-id"   // the dispatcher's local id
        var ctx = background
        ctx.heartbeatTurnId = heartbeatTurnId

        _ = await gate.evaluate(
            tool: "files.edit",
            args: .fileWrite(path: "/tmp/foo.txt", insideWorkdir: false),
            turnId: localTurnId, context: ctx
        )

        await waitFor {
            let rows = try? await self.log.query(
                turnId: heartbeatTurnId, tool: "files.edit",
                since: nil, outcome: "would_have", limit: 5)
            return (rows?.count ?? 0) >= 1
        }

        let rows = try await log.query(
            turnId: heartbeatTurnId, tool: "files.edit",
            since: nil, outcome: "would_have", limit: 5)
        XCTAssertEqual(rows.count, 1, "BG13: row should be keyed by heartbeatTurnId, not local turnId")
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.turnId, heartbeatTurnId,
                       "BG13: turn_id in would_have row must be the heartbeat turn id")
    }
}
