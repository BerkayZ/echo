/// Tests/EchoTests/EventLogTests.swift
/// EventLog unit tests.
///
/// Test cases:
///   T1  Schema creation is idempotent (open twice, same schema).
///   T2  append-and-query round-trip for all columns.
///   T3  recent(limit:) returns newest-first order.
///   T4  query(turnId:) filters correctly and hits idx_events_turn_id.
///   T5  query(tool:) filters correctly and hits idx_events_tool.
///   T6  query(since:) filters correctly and hits idx_events_ts.
///   T7  query(outcome:) filters correctly and hits idx_events_outcome.
///   T8  purgeCommandFullBefore(_:) nulls command_full on old rows, leaves
///       recent rows intact; row itself is not deleted.
///   T9  EventLog.notOpen throws EventLogError.notOpen before open().
///   T10 Corrupt DB is renamed and a fresh DB is created.
///   T11 would_have row with userConfirmed=nil round-trips.
///
/// Run:  swift test --enable-xctest --disable-swift-testing

import XCTest
import GRDB
@testable import Echo

final class EventLogTests: XCTestCase {

    private var tmpDir: URL!
    private var dbURL: URL!
    private var log: EventLog!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoEventLogTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        dbURL = tmpDir.appendingPathComponent("events.db")
        log = EventLog()
    }

    override func tearDown() async throws {
        // actor-isolated close must be awaited
        let l = log
        try? await l?.close()
        try? FileManager.default.removeItem(at: tmpDir)
    }

    // MARK: - T1: idempotent open

    func test_T1_openIdempotent() async throws {
        try await log.open(at: dbURL)
        // Opening again should migrate idempotently - no throw.
        let log2 = EventLog()
        try await log2.open(at: dbURL)
        try await log2.close()
        // Verify schema_version row.
        let pool = try DatabasePool(path: dbURL.path)
        let version = try await pool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'schema_version'")
        }
        try pool.close()
        XCTAssertEqual(version, "1")
    }

    // MARK: - T2: append + query round-trip

    func test_T2_appendQueryRoundTrip() async throws {
        try await log.open(at: dbURL)
        let ts = ISO8601DateFormatter().string(from: Date())
        let original = EventRow(
            ts: ts,
            turnId: "turn-abc",
            tool: "exec.terminal",
            argsSummary: "cmd_hash=abc123; len=42",
            resultSummary: "exit=0; duration_ms=123",
            userConfirmed: 1,
            outcome: "success",
            reason: nil,
            commandFull: "echo hello",
            durationMs: 123
        )
        let rowId = try await log.append(event: original)
        XCTAssertGreaterThan(rowId, 0, "Row id must be > 0")

        let rows = try await log.recent(limit: 10)
        XCTAssertEqual(rows.count, 1)
        let r = rows[0]
        XCTAssertEqual(r.turnId, "turn-abc")
        XCTAssertEqual(r.tool, "exec.terminal")
        XCTAssertEqual(r.argsSummary, "cmd_hash=abc123; len=42")
        XCTAssertEqual(r.resultSummary, "exit=0; duration_ms=123")
        XCTAssertEqual(r.userConfirmed, 1)
        XCTAssertEqual(r.outcome, "success")
        XCTAssertEqual(r.commandFull, "echo hello")
        XCTAssertEqual(r.durationMs, 123)
        XCTAssertEqual(r.id, rowId)
    }

    // MARK: - T3: recent newest-first

    func test_T3_recentOrder() async throws {
        try await log.open(at: dbURL)
        let isoFmt = ISO8601DateFormatter()
        // Insert three rows with distinct timestamps.
        let dates = [
            Date(timeIntervalSince1970: 1000),
            Date(timeIntervalSince1970: 2000),
            Date(timeIntervalSince1970: 3000),
        ]
        for (i, d) in dates.enumerated() {
            _ = try await log.append(event: EventRow(
                ts: isoFmt.string(from: d),
                tool: "files.read",
                userConfirmed: 0,
                outcome: "success-\(i)"
            ))
        }
        let rows = try await log.recent(limit: 10)
        XCTAssertEqual(rows.count, 3)
        // Newest first.
        XCTAssertEqual(rows[0].outcome, "success-2")
        XCTAssertEqual(rows[2].outcome, "success-0")
    }

    // MARK: - T4: query by turnId (exercises idx_events_turn_id)

    func test_T4_queryByTurnId() async throws {
        try await log.open(at: dbURL)
        _ = try await log.append(event: EventRow(
            turnId: "turn-1", tool: "exec.terminal", userConfirmed: 0, outcome: "success"))
        _ = try await log.append(event: EventRow(
            turnId: "turn-2", tool: "files.read", userConfirmed: 0, outcome: "blocked"))
        _ = try await log.append(event: EventRow(
            turnId: "turn-1", tool: "files.list", userConfirmed: 0, outcome: "success"))

        let turn1 = try await log.query(turnId: "turn-1", tool: nil, since: nil, outcome: nil, limit: 50)
        XCTAssertEqual(turn1.count, 2)
        XCTAssertTrue(turn1.allSatisfy { $0.turnId == "turn-1" })

        // Verify the index is present via GRDB pool.
        let pool = try DatabasePool(path: dbURL.path)
        let eqp = try await pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM events WHERE turn_id = ?",
                             arguments: ["turn-1"])
        }
        try pool.close()
        let eqpString = eqp.map { $0.description }.joined(separator: " ")
        XCTAssertTrue(eqpString.lowercased().contains("idx_events_turn_id"),
                      "Expected idx_events_turn_id in EXPLAIN QUERY PLAN, got: \(eqpString)")
    }

    // MARK: - T5: query by tool (exercises idx_events_tool)

    func test_T5_queryByTool() async throws {
        try await log.open(at: dbURL)
        _ = try await log.append(event: EventRow(tool: "exec.terminal", userConfirmed: 0, outcome: "success"))
        _ = try await log.append(event: EventRow(tool: "files.read",    userConfirmed: 0, outcome: "success"))
        _ = try await log.append(event: EventRow(tool: "exec.terminal", userConfirmed: 1, outcome: "success"))

        let terminal = try await log.query(turnId: nil, tool: "exec.terminal", since: nil, outcome: nil, limit: 50)
        XCTAssertEqual(terminal.count, 2)
        XCTAssertTrue(terminal.allSatisfy { $0.tool == "exec.terminal" })

        let pool = try DatabasePool(path: dbURL.path)
        let eqp = try await pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM events WHERE tool = ?",
                             arguments: ["exec.terminal"])
        }
        try pool.close()
        let eqpString = eqp.map { $0.description }.joined(separator: " ")
        XCTAssertTrue(eqpString.lowercased().contains("idx_events_tool"),
                      "Expected idx_events_tool in EXPLAIN QUERY PLAN, got: \(eqpString)")
    }

    // MARK: - T6: query by since (exercises idx_events_ts)

    func test_T6_queryBySince() async throws {
        try await log.open(at: dbURL)
        let isoFmt = ISO8601DateFormatter()
        let old  = Date(timeIntervalSince1970: 1_000_000)
        let recent = Date(timeIntervalSince1970: 2_000_000)
        let cutoff = Date(timeIntervalSince1970: 1_500_000)
        _ = try await log.append(event: EventRow(ts: isoFmt.string(from: old),    tool: "files.read", userConfirmed: 0, outcome: "success"))
        _ = try await log.append(event: EventRow(ts: isoFmt.string(from: recent), tool: "files.read", userConfirmed: 0, outcome: "success"))

        let rows = try await log.query(turnId: nil, tool: nil, since: cutoff, outcome: nil, limit: 50)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].ts, isoFmt.string(from: recent))

        let pool = try DatabasePool(path: dbURL.path)
        let cutoffStr = isoFmt.string(from: cutoff)
        let eqp = try await pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM events WHERE ts >= ?",
                             arguments: [cutoffStr])
        }
        try pool.close()
        let eqpString = eqp.map { $0.description }.joined(separator: " ")
        XCTAssertTrue(eqpString.lowercased().contains("idx_events_ts"),
                      "Expected idx_events_ts in EXPLAIN QUERY PLAN, got: \(eqpString)")
    }

    // MARK: - T7: query by outcome (exercises idx_events_outcome)

    func test_T7_queryByOutcome() async throws {
        try await log.open(at: dbURL)
        _ = try await log.append(event: EventRow(tool: "exec.terminal", userConfirmed: 0, outcome: "success"))
        _ = try await log.append(event: EventRow(tool: "exec.terminal", userConfirmed: 0, outcome: "blocked"))
        _ = try await log.append(event: EventRow(tool: "files.read",    userConfirmed: 0, outcome: "success"))

        let blocked = try await log.query(turnId: nil, tool: nil, since: nil, outcome: "blocked", limit: 50)
        XCTAssertEqual(blocked.count, 1)
        XCTAssertEqual(blocked[0].outcome, "blocked")

        let pool = try DatabasePool(path: dbURL.path)
        let eqp = try await pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM events WHERE outcome = ?",
                             arguments: ["blocked"])
        }
        try pool.close()
        let eqpString = eqp.map { $0.description }.joined(separator: " ")
        XCTAssertTrue(eqpString.lowercased().contains("idx_events_outcome"),
                      "Expected idx_events_outcome in EXPLAIN QUERY PLAN, got: \(eqpString)")
    }

    // MARK: - T8: purgeCommandFullBefore

    func test_T8_purgeCommandFull() async throws {
        try await log.open(at: dbURL)
        let isoFmt = ISO8601DateFormatter()
        let old    = Date(timeIntervalSince1970: 1_000_000)
        let recent = Date(timeIntervalSince1970: 2_000_000)
        let cutoff = Date(timeIntervalSince1970: 1_500_000)

        _ = try await log.append(event: EventRow(
            ts: isoFmt.string(from: old),
            tool: "exec.terminal",
            userConfirmed: 1, outcome: "success",
            commandFull: "rm old-stuff.txt"
        ))
        _ = try await log.append(event: EventRow(
            ts: isoFmt.string(from: recent),
            tool: "exec.terminal",
            userConfirmed: 1, outcome: "success",
            commandFull: "echo hello"
        ))

        try await log.purgeCommandFullBefore(cutoff)

        let rows = try await log.recent(limit: 10)
        XCTAssertEqual(rows.count, 2, "Rows should NOT be deleted, only command_full nulled")

        let oldRow    = rows.first { $0.ts == isoFmt.string(from: old) }
        let recentRow = rows.first { $0.ts == isoFmt.string(from: recent) }

        XCTAssertNil(oldRow?.commandFull,    "Old row's command_full should be nil after purge")
        XCTAssertEqual(recentRow?.commandFull, "echo hello", "Recent row should be untouched")
        // Verify the row itself still exists (outcome intact).
        XCTAssertEqual(oldRow?.outcome, "success")
    }

    // MARK: - T9: notOpen throws before open()

    func test_T9_notOpenThrows() async {
        let unopened = EventLog()
        do {
            _ = try await unopened.append(event: EventRow(tool: "x", userConfirmed: 0, outcome: "success"))
            XCTFail("Expected EventLogError.notOpen")
        } catch EventLogError.notOpen {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - T10: Corrupt DB rename (T10)
    //
    // NOTE: This test writes a binary-invalid SQLite header (first 16 bytes are
    // not "SQLite format 3\000") to produce a file that GRDB's integrity check
    // will detect as corrupt.  A file of pure ASCII text that happens to be
    // shorter than SQLite's 100-byte header may be silently treated as empty by
    // some GRDB/SQLite versions.  We use the minimum-length invalid file.

    func test_T10_corruptDBRenamedAndFresh() async throws {
        // Write a file with a recognisably non-SQLite header.
        // SQLite magic is "SQLite format 3\000" (16 bytes); anything else → error 26.
        var garbage = Data(count: 512)  // 512 zero bytes - not a valid SQLite header
        garbage[0] = 0xFF
        garbage[1] = 0xFE
        garbage[2] = 0x00
        try garbage.write(to: dbURL)

        // open() should detect corruption (pool construction fails on non-SQLite file),
        // rename the broken file, and create a fresh DB.
        try await log.open(at: dbURL)

        // The fresh DB should be usable.
        _ = try await log.append(event: EventRow(tool: "test", userConfirmed: 0, outcome: "success"))
        let rows = try await log.recent(limit: 5)
        XCTAssertEqual(rows.count, 1, "Fresh DB after corruption should accept new rows")

        // The corrupt file should have been renamed.
        let dir = dbURL.deletingLastPathComponent()
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let hasCorruptFile = contents.contains { $0.hasPrefix("events.db.corrupt-") }
        XCTAssertTrue(hasCorruptFile, "Corrupt DB should be renamed with .corrupt- prefix")
    }

    // MARK: - T11: would_have row with userConfirmed = nil

    func test_T11_wouldHaveRow() async throws {
        try await log.open(at: dbURL)
        let row = EventRow(
            turnId: "heartbeat-123",
            tool: "exec.terminal",
            argsSummary: "WOULD_HAVE: cmd_hash=abc; len=10",
            resultSummary: nil,
            userConfirmed: nil,   // nil for would_have rows
            outcome: "would_have",
            reason: "background_no_user"
        )
        let rowId = try await log.append(event: row)
        XCTAssertGreaterThan(rowId, 0)

        let rows = try await log.recent(limit: 10)
        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows[0].userConfirmed, "would_have row must have nil user_confirmed")
        XCTAssertEqual(rows[0].outcome, "would_have")
        XCTAssertEqual(rows[0].reason, "background_no_user")
    }

    // MARK: - T12: prev_hash chain

    func test_T12_prevHashChain() async throws {
        try await log.open(at: dbURL)

        // First row: prevHash must be nil.
        let id1 = try await log.append(event: EventRow(
            tool: "files.read", userConfirmed: 0, outcome: "success"))

        // Second row: prevHash must be non-nil and a 64-char hex SHA-256.
        let id2 = try await log.append(event: EventRow(
            tool: "exec.terminal", userConfirmed: 1, outcome: "success"))

        let rows = try await log.recent(limit: 10)
        let row1 = rows.first { $0.id == id1 }
        let row2 = rows.first { $0.id == id2 }

        XCTAssertNil(row1?.prevHash, "First row must have nil prevHash")
        XCTAssertNotNil(row2?.prevHash, "Second row must have a prevHash")
        if let hash = row2?.prevHash {
            XCTAssertEqual(hash.count, 64, "SHA-256 hash should be 64 hex chars")
            XCTAssertTrue(hash.allSatisfy { $0.isHexDigit },
                          "prevHash should be hex characters only")
        }
    }

    // MARK: - T13: purgeRowsBefore deletes whole rows

    func test_T13_purgeRowsBefore() async throws {
        try await log.open(at: dbURL)
        let isoFmt = ISO8601DateFormatter()
        let old    = Date(timeIntervalSince1970: 1_000_000)
        let recent = Date(timeIntervalSince1970: 2_000_000)
        let cutoff = Date(timeIntervalSince1970: 1_500_000)

        _ = try await log.append(event: EventRow(
            ts: isoFmt.string(from: old),
            tool: "exec.terminal",
            userConfirmed: 1, outcome: "success",
            commandFull: "echo old"
        ))
        _ = try await log.append(event: EventRow(
            ts: isoFmt.string(from: recent),
            tool: "files.read",
            userConfirmed: 0, outcome: "success"
        ))

        try await log.purgeRowsBefore(cutoff)

        let rows = try await log.recent(limit: 10)
        XCTAssertEqual(rows.count, 1, "Only the recent row should remain after purgeRowsBefore")
        XCTAssertEqual(rows[0].tool, "files.read", "Remaining row should be the recent one")
    }

    // MARK: - T14: Hash-chain determinism regression (BLOCKER 1 fix)
    //
    // Appends 5 rows, then walks the chain and verifies that recomputing
    // SHA-256(canonical(row N-1)) matches each row N's stored prev_hash.
    // This proves the chain is constructed without row.id (which is 0 before
    // SQLite assigns it) and that a chain verifier can reconstruct it.

    func test_T14_hashChainDeterministicReconstruction() async throws {
        try await log.open(at: dbURL)

        // Append 5 diverse rows so the canonical includes varying column values.
        let isoFmt = ISO8601DateFormatter()
        let rows: [EventRow] = [
            EventRow(ts: isoFmt.string(from: Date(timeIntervalSince1970: 1000)),
                     turnId: "turn-a", tool: "files.read", argsSummary: "path=/tmp/a",
                     resultSummary: "bytes=42", userConfirmed: 0, outcome: "success",
                     reason: nil, commandFull: nil),
            EventRow(ts: isoFmt.string(from: Date(timeIntervalSince1970: 2000)),
                     turnId: "turn-a", tool: "exec.terminal", argsSummary: "cmd_hash=abc; len=10",
                     resultSummary: "exit=0", userConfirmed: 1, outcome: "success",
                     reason: nil, commandFull: "echo hi"),
            EventRow(ts: isoFmt.string(from: Date(timeIntervalSince1970: 3000)),
                     turnId: "turn-b", tool: "exec.js", argsSummary: "hash=xyz; len=20",
                     resultSummary: "exit=1", userConfirmed: 0, outcome: "error",
                     reason: "js_error", commandFull: "throw new Error('test')"),
            EventRow(ts: isoFmt.string(from: Date(timeIntervalSince1970: 4000)),
                     turnId: "turn-b", tool: "files.edit", argsSummary: "path=/tmp/b; edits=2",
                     resultSummary: "applied 2 edits", userConfirmed: 1, outcome: "success",
                     reason: nil, commandFull: nil),
            EventRow(ts: isoFmt.string(from: Date(timeIntervalSince1970: 5000)),
                     turnId: "turn-c", tool: "input.execute_macro", argsSummary: "3 steps",
                     resultSummary: "completed=3/3", userConfirmed: 1, outcome: "success",
                     reason: nil, commandFull: nil),
        ]

        var insertedIds: [Int64] = []
        for row in rows {
            let id = try await log.append(event: row)
            insertedIds.append(id)
        }

        // Fetch all rows ordered by id ascending (chain order).
        let fetched = try await log.query(
            turnId: nil, tool: nil, since: nil, outcome: nil, limit: 100
        ).sorted { $0.id < $1.id }

        XCTAssertEqual(fetched.count, 5, "Should have 5 rows")

        // First row must have nil prevHash.
        XCTAssertNil(fetched[0].prevHash, "First row prevHash must be nil")

        // Walk the chain: for row N (N > 0), recompute hash from row N-1 and
        // assert it matches row N's stored prev_hash.
        for n in 1..<fetched.count {
            let prior = fetched[n - 1]
            let current = fetched[n]

            let recomputed = EventLog.computeChainHash(prior: prior)
            XCTAssertNotNil(recomputed,
                            "computeChainHash(prior:) must return non-nil for row \(n)")
            XCTAssertEqual(recomputed, current.prevHash,
                           "Chain hash mismatch at row \(n): recomputed=\(recomputed ?? "<nil>") stored=\(current.prevHash ?? "<nil>")")
        }
    }

    // MARK: - T15: computeChainHash excludes the new row's id (BLOCKER 1 fix)
    //
    // Directly tests that computeChainHash(prior:) produces the same output
    // regardless of what id the "next" row would have - i.e., it only depends
    // on the prior row's persisted fields.

    func test_T15_chainHashIndependentOfNextId() {
        // A stable prior row with a known id.
        let prior = EventRow(
            id: 42,
            ts: "2026-01-01T00:00:00Z",
            turnId: "turn-xyz",
            tool: "exec.terminal",
            argsSummary: "cmd_hash=aaa; len=5",
            resultSummary: "exit=0",
            userConfirmed: 1,
            outcome: "success",
            reason: nil,
            commandFull: "ls",
            durationMs: 100,
            prevHash: nil
        )

        let hash1 = EventLog.computeChainHash(prior: prior)
        XCTAssertNotNil(hash1)
        XCTAssertEqual(hash1?.count, 64, "SHA-256 must be 64 hex chars")

        // Calling again with the same prior should produce an identical hash -
        // it must NOT include any state from the "next" row being inserted.
        let hash2 = EventLog.computeChainHash(prior: prior)
        XCTAssertEqual(hash1, hash2, "Hash must be deterministic for the same prior row")
    }
}
