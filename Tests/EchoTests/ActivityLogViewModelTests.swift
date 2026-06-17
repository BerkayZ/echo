/// Tests/EchoTests/ActivityLogViewModelTests.swift
/// Activity Log viewmodel tests.
///
/// Test inventory:
///   T1  load() returns events from EventLog in newest-first order
///   T2  toolFilter = "exec.terminal" → only exec.terminal rows returned
///   T3  outcomeFilter = "blocked" → only blocked rows
///   T4  dateRange = .lastHour → rows within the hour only
///   T5  turnIdFilter → rows for that turn only
///   T6  revokeAlwaysAllow → ActionGate policy set to .confirm, toolPolicies updated
///   T7  pagination: if rows > pageSize (100) → hasMore = true;
///       loadMore() appends next page
///   T8  EventLog unavailable (not opened) → errorMessage set, rows empty

import XCTest
@testable import Echo

@MainActor
final class ActivityLogViewModelTests: XCTestCase {

    private var tmpDir: URL!
    private var eventLog: EventLog!
    private var actionGate: ActionGate!
    private var keychainStore: KeychainStore!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoActivityLogTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        eventLog = EventLog()
        let svc = "app.echo.test.policies.\(UUID().uuidString)"
        keychainStore = KeychainStore(serviceName: svc)
        actionGate = ActionGate(keychainStore: keychainStore)
    }

    override func tearDown() async throws {
        try? await eventLog.close()
        try? await keychainStore.clearPolicies()
        try? FileManager.default.removeItem(at: tmpDir)
    }

    private func openLog() async throws {
        let url = tmpDir.appendingPathComponent("events.db")
        try await eventLog.open(at: url)
    }

    // MARK: - T1: basic load

    func test_T1_basicLoad() async throws {
        try await openLog()
        let isoFmt = ISO8601DateFormatter()
        let t1 = Date(timeIntervalSince1970: 1_000_000)
        let t2 = Date(timeIntervalSince1970: 2_000_000)

        _ = try await eventLog.append(event: EventRow(
            ts: isoFmt.string(from: t1),
            tool: "files.read", userConfirmed: 0, outcome: "success"))
        _ = try await eventLog.append(event: EventRow(
            ts: isoFmt.string(from: t2),
            tool: "exec.terminal", userConfirmed: 1, outcome: "success"))

        let vm = ActivityLogViewModel(eventLog: eventLog, actionGate: actionGate)
        await vm.load()

        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.rows.count, 2)
        // Newest first.
        XCTAssertEqual(vm.rows[0].tool, "exec.terminal")
        XCTAssertEqual(vm.rows[1].tool, "files.read")
    }

    // MARK: - T2: tool filter

    func test_T2_toolFilter() async throws {
        try await openLog()
        _ = try await eventLog.append(event: EventRow(
            tool: "exec.terminal", userConfirmed: 1, outcome: "success"))
        _ = try await eventLog.append(event: EventRow(
            tool: "files.read", userConfirmed: 0, outcome: "success"))
        _ = try await eventLog.append(event: EventRow(
            tool: "exec.terminal", userConfirmed: 1, outcome: "blocked"))

        let vm = ActivityLogViewModel(eventLog: eventLog, actionGate: actionGate)
        vm.toolFilter = "exec.terminal"
        await vm.load()

        XCTAssertEqual(vm.rows.count, 2)
        XCTAssertTrue(vm.rows.allSatisfy { $0.tool == "exec.terminal" })
    }

    // MARK: - T3: outcome filter

    func test_T3_outcomeFilter() async throws {
        try await openLog()
        _ = try await eventLog.append(event: EventRow(
            tool: "exec.terminal", userConfirmed: 0, outcome: "success"))
        _ = try await eventLog.append(event: EventRow(
            tool: "exec.terminal", userConfirmed: 0, outcome: "blocked"))
        _ = try await eventLog.append(event: EventRow(
            tool: "files.read",    userConfirmed: 0, outcome: "success"))

        let vm = ActivityLogViewModel(eventLog: eventLog, actionGate: actionGate)
        vm.outcomeFilter = "blocked"
        await vm.load()

        XCTAssertEqual(vm.rows.count, 1)
        XCTAssertEqual(vm.rows[0].outcome, "blocked")
    }

    // MARK: - T4: date range filter

    func test_T4_dateRangeLastHour() async throws {
        try await openLog()
        let isoFmt = ISO8601DateFormatter()
        let oldDate = Date().addingTimeInterval(-7200)  // 2 hours ago
        let newDate = Date().addingTimeInterval(-60)    // 1 minute ago

        _ = try await eventLog.append(event: EventRow(
            ts: isoFmt.string(from: oldDate),
            tool: "files.read", userConfirmed: 0, outcome: "success"))
        _ = try await eventLog.append(event: EventRow(
            ts: isoFmt.string(from: newDate),
            tool: "exec.terminal", userConfirmed: 1, outcome: "success"))

        let vm = ActivityLogViewModel(eventLog: eventLog, actionGate: actionGate)
        vm.dateRange = .lastHour
        await vm.load()

        XCTAssertEqual(vm.rows.count, 1)
        XCTAssertEqual(vm.rows[0].tool, "exec.terminal")
    }

    // MARK: - T5: turn ID filter

    func test_T5_turnIdFilter() async throws {
        try await openLog()
        _ = try await eventLog.append(event: EventRow(
            turnId: "turn-A", tool: "exec.terminal", userConfirmed: 1, outcome: "success"))
        _ = try await eventLog.append(event: EventRow(
            turnId: "turn-B", tool: "files.read", userConfirmed: 0, outcome: "success"))
        _ = try await eventLog.append(event: EventRow(
            turnId: "turn-A", tool: "files.list", userConfirmed: 0, outcome: "success"))

        let vm = ActivityLogViewModel(eventLog: eventLog, actionGate: actionGate)
        vm.turnIdFilter = "turn-A"
        await vm.load()

        XCTAssertEqual(vm.rows.count, 2)
        XCTAssertTrue(vm.rows.allSatisfy { $0.turnId == "turn-A" })
    }

    // MARK: - T6: revokeAlwaysAllow flips policy to .confirm

    func test_T6_revokeAlwaysAllow() async throws {
        try await openLog()
        await actionGate.loadPersistedPolicies()

        // Set exec.terminal to always-allow
        await actionGate.setPolicy(tool: "exec.terminal", policy: .allow)
        _ = try await eventLog.append(event: EventRow(
            tool: "exec.terminal", userConfirmed: 1, outcome: "success"))

        let vm = ActivityLogViewModel(eventLog: eventLog, actionGate: actionGate)
        await vm.load()

        // Verify it shows .allow before revoking
        XCTAssertEqual(vm.toolPolicies["exec.terminal"], .allow)

        // Revoke
        await vm.revokeAlwaysAllow(for: "exec.terminal")

        // toolPolicies should now be .confirm
        XCTAssertEqual(vm.toolPolicies["exec.terminal"], .confirm,
                       "revokeAlwaysAllow should set policy to .confirm")

        // ActionGate should also reflect the change
        let current = await actionGate.policy(for: "exec.terminal")
        XCTAssertEqual(current, .confirm,
                       "ActionGate should store the revoked .confirm policy")
    }

    // MARK: - T7: pagination hasMore

    func test_T7_pagination() async throws {
        try await openLog()
        // Insert 101 rows (one more than page size).
        for i in 0..<101 {
            _ = try await eventLog.append(event: EventRow(
                tool: "files.read",
                userConfirmed: 0,
                outcome: i % 2 == 0 ? "success" : "error"
            ))
        }

        let vm = ActivityLogViewModel(eventLog: eventLog, actionGate: actionGate)
        await vm.load()

        XCTAssertEqual(vm.rows.count, 100, "First page should contain exactly 100 rows")
        XCTAssertTrue(vm.hasMore, "hasMore should be true when there are more than 100 rows")

        await vm.loadMore()
        XCTAssertGreaterThan(vm.rows.count, 100, "loadMore should append additional rows")
    }

    // MARK: - T8: EventLog not open → error message

    func test_T8_eventLogNotOpenSetsError() async throws {
        // Deliberately do NOT call openLog().
        let vm = ActivityLogViewModel(eventLog: eventLog, actionGate: actionGate)
        await vm.load()

        XCTAssertNotNil(vm.errorMessage,
                        "errorMessage should be set when EventLog is not open")
        XCTAssertTrue(vm.rows.isEmpty,
                      "rows should be empty when EventLog is not open")
    }
}
