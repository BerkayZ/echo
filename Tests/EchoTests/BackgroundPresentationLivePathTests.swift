/// Tests/EchoTests/BackgroundPresentationLivePathTests.swift
/// Live-path integration tests for background presentation handling.
///
/// These tests call the REAL tool handler (not a hand-crafted GateContext) with
/// `_presentation = "background"` and `_heartbeat_turn_id` in the RPC params dict,
/// exactly as Python executor.py stamps them. They would have caught the bug
/// where ActionGate background-confirm-block was dead because no Swift tool handler
/// decoded `_presentation`.
///
/// Test IDs:
///   LP1  TerminalTool.handle with _presentation=background -> block -32000,
///        would_have row written, turn_id = _heartbeat_turn_id (not "unknown")
///   LP2  JSExecutorTool.handle with _presentation=background -> block -32000,
///        would_have row turn_id = heartbeat turn id
///   LP3  FileReadTool.handle with _presentation=background -> executes (Allow path);
///        no would_have row (read-only-safe tools not blocked in background)
///   LP4  extractPresentation robustness: missing -> .foreground;
///        non-"background" string -> .foreground; "background" -> .background
///   LP5  extractHeartbeatTurnId robustness: missing -> nil; empty -> nil;
///        present -> correct value

import XCTest
@testable import Echo

final class BackgroundPresentationLivePathTests: XCTestCase {

    // MARK: - Setup

    private var eventLog: EventLog!
    private var tmpDir: URL!
    private var dbURL: URL!
    private var gate: ActionGate!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoBGLivePathTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        dbURL = tmpDir.appendingPathComponent("events.db")
        eventLog = EventLog()
        // Inject EventLog into ActionGate so would_have rows are written.
        gate = ActionGate(
            keychainStore: KeychainStore(
                serviceName: "app.echo.Echo.policies.test-lp-\(UUID().uuidString)"
            ),
            eventLog: eventLog
        )
    }

    override func tearDown() async throws {
        try? await eventLog.close()
        try? FileManager.default.removeItem(at: tmpDir)
    }

    // MARK: - Helper

    private func waitFor(timeout: TimeInterval = 2.0, predicate: @escaping () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await predicate() { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    // MARK: - LP1: TerminalTool + background → block + would_have row with heartbeat turn_id

    /// This is a live-path test: it calls the REAL TerminalTool handler (not a
    /// hand-crafted GateContext) and asserts that:
    ///   (a) ActionGate returned .block(reason:"background_no_user") -> -32000 thrown
    ///   (b) A would_have events.db row was written with turn_id = "_heartbeat_turn_id"
    ///       (NOT "unknown", which was the silent failure before the fix)
    ///   (c) The handler returned RPCError code -32000 to the caller.
    func test_LP1_terminalTool_backgroundPresentation_blocksAndWritesWouldHaveRow() async throws {
        try await eventLog.open(at: dbURL)

        let heartbeatTurnId = "heartbeat-test-0"
        let tool = TerminalTool()
        let handler = tool.makeHandler(actionGate: gate, eventLog: eventLog)

        // Params stamped by Python executor.py:319-320 (the exact production shape).
        let params = AnyCodable([
            "command": "ls",
            "timeout_ms": 5000,
            "_presentation": "background",
            "_heartbeat_turn_id": heartbeatTurnId,
            "turn_id": heartbeatTurnId
        ] as [String: Any])

        // (c) Handler must throw RPCError code -32000.
        var caughtError: RPCError?
        do {
            _ = try await handler(params)
            XCTFail("LP1: handler must throw for background exec.terminal; it did not")
        } catch let rpcErr as RPCError {
            caughtError = rpcErr
        } catch {
            XCTFail("LP1: unexpected error type: \(error)")
        }

        let err = try XCTUnwrap(caughtError, "LP1: no RPCError was thrown")
        XCTAssertEqual(err.code, RPCError.toolPermDenied,
                       "LP1: (c) handler must return -32000 to caller")
        XCTAssertTrue(err.message.contains("background_no_user") || err.message.contains("blocked"),
                      "LP1: error message should indicate background block, got: \(err.message)")

        // (b) Wait for the async EventLog write then verify the would_have row.
        await waitFor {
            let rows = try? await self.eventLog.query(
                turnId: heartbeatTurnId, tool: "exec.terminal",
                since: nil, outcome: "would_have", limit: 5)
            return (rows?.count ?? 0) >= 1
        }

        let rows = try await eventLog.query(
            turnId: heartbeatTurnId, tool: "exec.terminal",
            since: nil, outcome: "would_have", limit: 5)
        XCTAssertEqual(rows.count, 1, "LP1: (b) exactly one would_have row must be written")
        let row = try XCTUnwrap(rows.first)

        // (b) Verify would_have row has the HEARTBEAT turn_id (not "unknown").
        XCTAssertEqual(row.turnId, heartbeatTurnId,
                       "LP1: (b) would_have row turn_id must be the heartbeat turn_id, not 'unknown'")
        XCTAssertEqual(row.outcome, "would_have")
        XCTAssertEqual(row.reason, "background_no_user")
        XCTAssertNil(row.userConfirmed, "LP1: userConfirmed must be NULL in would_have rows")
        XCTAssertNil(row.resultSummary, "LP1: resultSummary must be NULL in would_have rows")
        XCTAssertTrue(row.argsSummary?.hasPrefix("WOULD_HAVE:") == true,
                      "LP1: argsSummary must start with WOULD_HAVE: (OQ-1)")
    }

    // MARK: - LP2: JSExecutorTool + background → block + would_have row

    /// Verifies the same live-path guarantee for exec.js (a second Confirm-class tool).
    func test_LP2_jsExecutorTool_backgroundPresentation_blocksAndWritesWouldHaveRow() async throws {
        try await eventLog.open(at: dbURL)

        let heartbeatTurnId = "heartbeat-test-js-0"
        let tool = JSExecutorTool()
        let handler = tool.makeHandler(actionGate: gate, eventLog: eventLog)

        let params = AnyCodable([
            "code": "console.log('hello')",
            "timeout_ms": 5000,
            "allow_network": false,
            "_presentation": "background",
            "_heartbeat_turn_id": heartbeatTurnId,
            "turn_id": heartbeatTurnId
        ] as [String: Any])

        var caughtError: RPCError?
        do {
            _ = try await handler(params)
            XCTFail("LP2: handler must throw for background exec.js")
        } catch let rpcErr as RPCError {
            caughtError = rpcErr
        } catch {
            XCTFail("LP2: unexpected error type: \(error)")
        }

        let err = try XCTUnwrap(caughtError)
        XCTAssertEqual(err.code, RPCError.toolPermDenied,
                       "LP2: exec.js in background must return -32000")

        await waitFor {
            let rows = try? await self.eventLog.query(
                turnId: heartbeatTurnId, tool: "exec.js",
                since: nil, outcome: "would_have", limit: 5)
            return (rows?.count ?? 0) >= 1
        }

        let rows = try await eventLog.query(
            turnId: heartbeatTurnId, tool: "exec.js",
            since: nil, outcome: "would_have", limit: 5)
        XCTAssertEqual(rows.count, 1, "LP2: one would_have row for exec.js in background")
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.turnId, heartbeatTurnId,
                       "LP2: would_have row turn_id must be the heartbeat turn_id")
        XCTAssertEqual(row.outcome, "would_have")
        XCTAssertEqual(row.reason, "background_no_user")
    }

    // MARK: - LP3: FileReadTool + background → executes (read-only-safe Allow path)

    /// Verifies that background presentation does NOT block read-only-safe tools.
    /// files.read default policy is .allow; background block only applies to
    /// Confirm-class and write-reversible tools.
    func test_LP3_fileReadTool_backgroundPresentation_executes() async throws {
        try await eventLog.open(at: dbURL)

        // Write a test file inside $HOME (allowlist zone) so files.read can access it.
        // We use ~/Library/Application Support/Echo/workdir/ which is guaranteed to exist.
        let workdir = EchoAppPaths.workdirPath
        try FileManager.default.createDirectory(
            atPath: workdir, withIntermediateDirectories: true, attributes: nil)
        let testFile = URL(fileURLWithPath: workdir)
            .appendingPathComponent("test-lp3-read-\(UUID().uuidString).txt")
        try "hello LP3".write(to: testFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: testFile) }

        let tool = FileReadTool()
        let handler = tool.makeReadHandler(actionGate: gate, eventLog: eventLog)

        let params = AnyCodable([
            "path": testFile.path,
            "encoding": "utf-8",
            "_presentation": "background",
            "_heartbeat_turn_id": "heartbeat-test-read-0",
            "turn_id": "heartbeat-test-read-0"
        ] as [String: Any])

        // Must NOT throw - background files.read should execute (Allow path).
        var result: AnyCodable?
        do {
            result = try await handler(params)
        } catch {
            XCTFail("LP3: files.read in background must execute (Allow), but threw: \(error)")
            return
        }

        XCTAssertNotNil(result, "LP3: files.read must return a result")

        // Verify no would_have row was written for this Allow-path tool.
        let wouldHaveRows = try await eventLog.query(
            turnId: "heartbeat-test-read-0", tool: "files.read",
            since: nil, outcome: "would_have", limit: 5)
        XCTAssertEqual(wouldHaveRows.count, 0,
                       "LP3: read-only-safe files.read must not produce a would_have row in background")

        // Verify a success row WAS written (audit trail is intact).
        let successRows = try await eventLog.query(
            turnId: "heartbeat-test-read-0", tool: "files.read",
            since: nil, outcome: "success", limit: 5)
        XCTAssertEqual(successRows.count, 1,
                       "LP3: files.read in background must produce a success audit row")
    }

    // MARK: - LP4: extractPresentation robustness

    func test_LP4_extractPresentation_missingField_returnsForground() {
        let params = AnyCodable(["command": "ls"] as [String: Any])
        XCTAssertEqual(extractPresentation(params), .foreground,
                       "LP4: missing _presentation must default to .foreground")
    }

    func test_LP4_extractPresentation_nilParams_returnsForeground() {
        XCTAssertEqual(extractPresentation(nil), .foreground,
                       "LP4: nil params must return .foreground")
    }

    func test_LP4_extractPresentation_nonBackgroundString_returnsForeground() {
        let params = AnyCodable(["_presentation": "BACKGROUND"] as [String: Any])
        XCTAssertEqual(extractPresentation(params), .foreground,
                       "LP4: 'BACKGROUND' (wrong case) must return .foreground")
    }

    func test_LP4_extractPresentation_backgroundString_returnsBackground() {
        let params = AnyCodable(["_presentation": "background"] as [String: Any])
        XCTAssertEqual(extractPresentation(params), .background,
                       "LP4: '_presentation'='background' must return .background")
    }

    func test_LP4_extractPresentation_nonStringValue_returnsForeground() {
        let params = AnyCodable(["_presentation": 1] as [String: Any])
        XCTAssertEqual(extractPresentation(params), .foreground,
                       "LP4: non-String _presentation must return .foreground")
    }

    // MARK: - LP5: extractHeartbeatTurnId robustness

    func test_LP5_extractHeartbeatTurnId_missing_returnsNil() {
        let params = AnyCodable(["command": "ls"] as [String: Any])
        XCTAssertNil(extractHeartbeatTurnId(params),
                     "LP5: missing _heartbeat_turn_id must return nil")
    }

    func test_LP5_extractHeartbeatTurnId_nilParams_returnsNil() {
        XCTAssertNil(extractHeartbeatTurnId(nil),
                     "LP5: nil params must return nil")
    }

    func test_LP5_extractHeartbeatTurnId_emptyString_returnsNil() {
        let params = AnyCodable(["_heartbeat_turn_id": ""] as [String: Any])
        XCTAssertNil(extractHeartbeatTurnId(params),
                     "LP5: empty _heartbeat_turn_id must return nil")
    }

    func test_LP5_extractHeartbeatTurnId_present_returnsValue() {
        let params = AnyCodable(["_heartbeat_turn_id": "heartbeat-test-0"] as [String: Any])
        XCTAssertEqual(extractHeartbeatTurnId(params), "heartbeat-test-0",
                       "LP5: present _heartbeat_turn_id must return its value")
    }
}
