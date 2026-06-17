/// Tests/EchoTests/ChainVerifierTests.swift
/// Hash-chain verifier unit tests for EventLog.verifyChain().
///
/// Test cases:
///   T1  Fresh (empty) DB → .ok
///   T2  Single row (no prior) → .ok (first row prevHash is nil, no chain to verify)
///   T3  Multi-row intact chain → .ok
///   T4  Tamper a row's tool name → .firstMismatchAt with the correct rowId
///   T5  Tamper the first row's ts → the SECOND row is the first mismatch
///   T6  DB not open → throws EventLogError.notOpen
///   T7  verifyChain() is non-blocking (doesn't corrupt actor state)
///
/// Run: swift test --enable-xctest --disable-swift-testing

import XCTest
import GRDB
@testable import Echo

final class ChainVerifierTests: XCTestCase {

    private var tmpDir: URL!
    private var dbURL: URL!
    private var log: EventLog!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoChainVerifierTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        dbURL = tmpDir.appendingPathComponent("events.db")
        log = EventLog()
    }

    override func tearDown() async throws {
        let l = log
        try? await l?.close()
        try? FileManager.default.removeItem(at: tmpDir)
    }

    // MARK: - T1: empty DB → .ok

    func test_T1_emptyDB_ok() async throws {
        try await log.open(at: dbURL)
        let result = try await log.verifyChain()
        XCTAssertEqual(result, .ok, "Empty DB must verify as .ok")
    }

    // MARK: - T2: single row → .ok

    func test_T2_singleRow_ok() async throws {
        try await log.open(at: dbURL)
        _ = try await log.append(event: EventRow(
            tool: "files.read", userConfirmed: 0, outcome: "success"))
        let result = try await log.verifyChain()
        XCTAssertEqual(result, .ok, "Single row (nil prevHash) must verify as .ok")
    }

    // MARK: - T3: intact multi-row chain → .ok

    func test_T3_intactChain_ok() async throws {
        try await log.open(at: dbURL)
        let isoFmt = ISO8601DateFormatter()
        for i in 0..<5 {
            _ = try await log.append(event: EventRow(
                ts: isoFmt.string(from: Date(timeIntervalSince1970: Double(i * 1000))),
                tool: "files.read",
                userConfirmed: 0,
                outcome: "success"
            ))
        }
        let result = try await log.verifyChain()
        XCTAssertEqual(result, .ok, "Intact 5-row chain must verify as .ok")
    }

    // MARK: - T4: tamper a row's tool name → firstMismatchAt correct rowId

    func test_T4_tamperedToolName_firstMismatch() async throws {
        try await log.open(at: dbURL)
        let isoFmt = ISO8601DateFormatter()

        var rowIds: [Int64] = []
        for i in 0..<4 {
            let id = try await log.append(event: EventRow(
                ts: isoFmt.string(from: Date(timeIntervalSince1970: Double(i * 1000))),
                tool: "files.read",
                userConfirmed: 0,
                outcome: "success"
            ))
            rowIds.append(id)
        }

        // The chain is now intact. Tamper row index 1 (rowIds[1]) by mutating
        // its `tool` column directly via GRDB, bypassing EventLog's append logic.
        // This breaks the hash link for the NEXT row (rowIds[2]), whose prevHash
        // was computed from the unmodified row 1.
        let pool = try DatabasePool(path: dbURL.path)
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE events SET tool = 'TAMPERED' WHERE id = ?",
                arguments: [rowIds[1]]
            )
        }
        try pool.close()

        let result = try await log.verifyChain()

        // The first mismatch should be at rowIds[2]: its stored prevHash was
        // computed from the original row 1, but we've since changed row 1's tool.
        switch result {
        case .ok:
            XCTFail("Expected .firstMismatchAt but got .ok")
        case .firstMismatchAt(let rowId, _):
            XCTAssertEqual(rowId, rowIds[2],
                           "First mismatch must be at the row AFTER the tampered row (rowIds[2])")
        }
    }

    // MARK: - T5: tamper first row's ts → second row is first mismatch

    func test_T5_tamperedFirstRowTs_secondRowMismatch() async throws {
        try await log.open(at: dbURL)
        let isoFmt = ISO8601DateFormatter()

        var rowIds: [Int64] = []
        for i in 0..<3 {
            let id = try await log.append(event: EventRow(
                ts: isoFmt.string(from: Date(timeIntervalSince1970: Double(i * 1000))),
                tool: "exec.terminal",
                userConfirmed: 1,
                outcome: "success"
            ))
            rowIds.append(id)
        }

        // Close the EventLog actor's pool before tampering so the tamper is
        // visible to a fresh pool opened by verifyChain().
        try await log.close()

        // Tamper the FIRST row's ts directly via a separate pool.
        // NOTE: the original ts for i=0 is ISO8601DateFormatter().string(from: Date(0))
        // which already equals "1970-01-01T00:00:00Z", so we must write a *different*
        // value to produce an actual mutation that breaks the chain.
        let tamperPool = try DatabasePool(path: dbURL.path)
        try await tamperPool.write { db in
            try db.execute(
                sql: "UPDATE events SET ts = '2099-12-31T23:59:59Z' WHERE id = ?",
                arguments: [rowIds[0]]
            )
        }
        try tamperPool.close()

        // Reopen the EventLog so verifyChain() sees the tampered data.
        try await log.open(at: dbURL)
        let result = try await log.verifyChain()

        switch result {
        case .ok:
            XCTFail("Expected .firstMismatchAt but got .ok")
        case .firstMismatchAt(let rowId, _):
            // Row 0 (rowIds[0]) has nil prevHash - nothing to check for it.
            // Row 1 (rowIds[1]) has a prevHash computed from the original row 0:
            // after tampering row 0, row 1's stored prevHash no longer matches.
            XCTAssertEqual(rowId, rowIds[1],
                           "First mismatch must be at rowIds[1] (second row) when first row is tampered")
        }
    }

    // MARK: - T6: DB not open → throws

    func test_T6_notOpen_throws() async {
        let unopened = EventLog()
        do {
            _ = try await unopened.verifyChain()
            XCTFail("Expected EventLogError.notOpen")
        } catch EventLogError.notOpen {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - T7: verifyChain does not corrupt actor state (non-blocking re-entrant test)

    func test_T7_verifyChainNonBlocking() async throws {
        try await log.open(at: dbURL)

        // Insert some rows.
        for i in 0..<3 {
            _ = try await log.append(event: EventRow(
                tool: "files.read_\(i)",
                userConfirmed: 0,
                outcome: "success"
            ))
        }

        // Run verifyChain concurrently with a normal append to confirm no deadlock.
        async let verifyTask = log.verifyChain()
        async let appendTask = log.append(event: EventRow(
            tool: "concurrent.append", userConfirmed: 0, outcome: "success"))

        let (result, _) = try await (verifyTask, appendTask)

        // After both tasks complete the actor should still work correctly.
        XCTAssertEqual(result, .ok,
                       "Chain must be intact after concurrent verify+append")

        // Confirm we can still read rows normally.
        let rows = try await log.recent(limit: 10)
        XCTAssertEqual(rows.count, 4,
                       "All 4 rows should be readable after concurrent verify+append")
    }

    // MARK: - T8: ChainVerificationResult equality

    func test_T8_chainVerificationResultEquality() {
        XCTAssertEqual(ChainVerificationResult.ok, ChainVerificationResult.ok)
        XCTAssertEqual(
            ChainVerificationResult.firstMismatchAt(rowId: 5, ts: "2026-01-01T00:00:00Z"),
            ChainVerificationResult.firstMismatchAt(rowId: 5, ts: "2026-01-01T00:00:00Z")
        )
        XCTAssertNotEqual(
            ChainVerificationResult.ok,
            ChainVerificationResult.firstMismatchAt(rowId: 1, ts: "2026-01-01T00:00:00Z")
        )
    }
}
