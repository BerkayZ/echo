/// Tests/EchoTests/WorkdirWatcherTests.swift
/// Tests for WorkdirWatcher: FSEvents integration, debounce, event-ID
/// persistence, workdir reconfiguration, and boot-time reboot detection.
///
/// ## Test strategy
///
/// Tests WW1-WW4 use a *real* FSEventStream against a temporary directory so
/// that the full kernel→Swift path is exercised.  FSEvents latency on macOS is
/// non-deterministic; tests use generous expectations (up to 15 s) and wait for
/// the delegate callback via XCTestExpectation rather than polling.
///
/// Test WW5 (reboot detection) drives a `TestableWorkdirWatcher` variant that
/// exposes the `resolveSinceWhen` logic without requiring a real reboot.
///
/// Each test creates its own isolated temporary directory via
/// `FileManager.default.temporaryDirectory.appendingPathComponent(UUID())` so
/// that parallel test execution produces no interference.
///
/// ## NO ignore filtering in Swift
///
/// None of these tests assert that certain paths are excluded - that is
/// intentional.  WorkdirWatcher forwards ALL paths to the delegate; filtering
/// is the brain's responsibility (W-A5b IgnoreMatcher).  Swift is the raw
/// event detector, not the policy engine.

import XCTest
@testable import Echo

// MARK: - Test delegate

/// Thread-safe delegate that collects batches and reboot notifications for assertions.
final class WorkdirWatcherTestDelegate: WorkdirWatcherDelegate, @unchecked Sendable {

    // Thread safety via lock - called from XCTestExpectation fulfillment
    // which may race with the MainActor.
    private let lock = NSLock()

    private var _batches: [WorkdirChangeBatch] = []
    private var _rebootCount: Int = 0

    var batches: [WorkdirChangeBatch] {
        lock.withLock { _batches }
    }

    var rebootCount: Int {
        lock.withLock { _rebootCount }
    }

    // Per-batch expectations so tests can await a specific delivery.
    var batchExpectations: [XCTestExpectation] = []
    var rebootExpectation: XCTestExpectation?

    func workdirWatcher(_ watcher: WorkdirWatcher, didDetectBatch batch: WorkdirChangeBatch) async {
        lock.withLock { _batches.append(batch) }
        // Fulfill the oldest unfulfilled batch expectation (if any).
        if let exp = batchExpectations.first {
            batchExpectations.removeFirst()
            exp.fulfill()
        }
    }

    func workdirWatcherDidDetectReboot(_ watcher: WorkdirWatcher) async {
        lock.withLock { _rebootCount += 1 }
        rebootExpectation?.fulfill()
    }

    func reset() {
        lock.withLock {
            _batches.removeAll()
            _rebootCount = 0
        }
    }
}

// MARK: - WorkdirWatcherTests

@MainActor
final class WorkdirWatcherTests: XCTestCase {

    // MARK: - Helpers

    /// Creates a fresh, isolated temporary directory for each test.
    ///
    /// The returned URL has symlinks resolved (e.g. /var → /private/var on macOS)
    /// so that paths derived from it match the canonical paths that FSEvents
    /// reports after `URL.resolvingSymlinksInPath()` normalization in the watcher.
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoWatcherTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Resolve symlinks so the returned path is canonical and matches what
        // the watcher's C callback normalizes paths to.
        return dir.resolvingSymlinksInPath()
    }

    /// Clears the persisted event ID so each test starts from a clean state.
    private func clearPersistedState() {
        UserDefaults.standard.removeObject(forKey: "EchoWorkdirWatcher.lastFSEventId")
        UserDefaults.standard.removeObject(forKey: "EchoWorkdirWatcher.lastBootTimeSec")
    }

    // MARK: - WW1: Watcher detects a new file

    /// Create a temp dir, start the watcher, write a file, expect a batch
    /// containing at least one `.created` (or `.modified`) event for that file.
    ///
    /// Note: FSEvents may coalesce created + modified into a single event with
    /// the `kFSEventStreamEventFlagItemCreated` flag or just `Modified`.  We
    /// assert the path appears in the batch.
    func test_WW1_watcher_detects_new_file() async throws {
        clearPersistedState()
        let tmpDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let delegate = WorkdirWatcherTestDelegate()
        // Use a very short debounce (0.2 s) so tests don't have to wait 5 s.
        let watcher = WorkdirWatcher(workdir: tmpDir, debounceSeconds: 0.2)
        watcher.delegate = delegate

        try watcher.start()
        defer { watcher.stop() }

        let exp = expectation(description: "WW1: batch received")
        delegate.batchExpectations.append(exp)

        // Give FSEvents time to register before writing.
        try await Task.sleep(nanoseconds: 200_000_000)

        let newFile = tmpDir.appendingPathComponent("test-file-\(UUID().uuidString).txt")
        try "hello world".write(to: newFile, atomically: true, encoding: .utf8)

        await fulfillment(of: [exp], timeout: 15)

        let batches = delegate.batches
        XCTAssertFalse(batches.isEmpty, "WW1: at least one batch should have been delivered")

        let allPaths = batches.flatMap { $0.changes.map(\.path) }
        let found = allPaths.contains { $0 == newFile.path }
        XCTAssertTrue(found, "WW1: new file path must appear in delivered batch (paths: \(allPaths))")
    }

    // MARK: - WW2: Watcher debounces a burst of 50 files

    /// Write 50 files rapidly; expect exactly ONE batch (debounce coalesces them).
    func test_WW2_watcher_debounces_burst() async throws {
        clearPersistedState()
        let tmpDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let delegate = WorkdirWatcherTestDelegate()
        // 0.5 s debounce - short enough that the test completes in reasonable
        // time, long enough to coalesce the 50-file burst.
        let watcher = WorkdirWatcher(workdir: tmpDir, debounceSeconds: 0.5)
        watcher.delegate = delegate

        try watcher.start()
        defer { watcher.stop() }

        let exp = expectation(description: "WW2: single batch received")
        delegate.batchExpectations.append(exp)

        // Register FSEvents stream before writing.
        try await Task.sleep(nanoseconds: 200_000_000)

        // Write 50 files as fast as possible.
        for i in 0..<50 {
            let f = tmpDir.appendingPathComponent("burst-\(i)-\(UUID().uuidString).txt")
            try "\(i)".write(to: f, atomically: true, encoding: .utf8)
        }

        // Wait for the single debounced batch.
        await fulfillment(of: [exp], timeout: 15)

        // Wait an extra window to confirm no second batch arrives.
        try await Task.sleep(nanoseconds: 800_000_000)

        let batchCount = delegate.batches.count
        XCTAssertEqual(batchCount, 1,
            "WW2: 50 rapid file writes should coalesce into exactly 1 batch (got \(batchCount))")

        let changeCount = delegate.batches[0].changes.count
        XCTAssertGreaterThanOrEqual(changeCount, 1,
            "WW2: the batch must contain at least one change")
    }

    // MARK: - WW3: Persists event ID across stop/start

    /// Write a file, stop the watcher, restart it, write another file.
    /// The second batch's `firstEventID` must be greater than the first
    /// batch's `lastEventID` - proving the watcher resumed from the stored ID.
    func test_WW3_watcher_persists_event_id() async throws {
        clearPersistedState()
        let tmpDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // --- First run ---
        let delegate1 = WorkdirWatcherTestDelegate()
        let watcher1 = WorkdirWatcher(workdir: tmpDir, debounceSeconds: 0.2)
        watcher1.delegate = delegate1
        try watcher1.start()

        let exp1 = expectation(description: "WW3: first batch")
        delegate1.batchExpectations.append(exp1)

        try await Task.sleep(nanoseconds: 200_000_000)
        let file1 = tmpDir.appendingPathComponent("file1-\(UUID().uuidString).txt")
        try "first".write(to: file1, atomically: true, encoding: .utf8)

        await fulfillment(of: [exp1], timeout: 15)
        let firstBatch = delegate1.batches[0]
        watcher1.stop()

        let storedIDAfterFirst = watcher1.lastProcessedEventID
        XCTAssertGreaterThan(storedIDAfterFirst, 0,
            "WW3: lastProcessedEventID should be non-zero after first batch")

        // Brief pause so the file system state is stable.
        try await Task.sleep(nanoseconds: 100_000_000)

        // --- Second run (fresh WorkdirWatcher instance; reads UserDefaults) ---
        let delegate2 = WorkdirWatcherTestDelegate()
        let watcher2 = WorkdirWatcher(workdir: tmpDir, debounceSeconds: 0.2)
        watcher2.delegate = delegate2
        try watcher2.start()

        let exp2 = expectation(description: "WW3: second batch")
        delegate2.batchExpectations.append(exp2)

        try await Task.sleep(nanoseconds: 200_000_000)
        let file2 = tmpDir.appendingPathComponent("file2-\(UUID().uuidString).txt")
        try "second".write(to: file2, atomically: true, encoding: .utf8)

        await fulfillment(of: [exp2], timeout: 15)
        let secondBatch = delegate2.batches[0]
        watcher2.stop()

        XCTAssertGreaterThan(secondBatch.firstEventID, firstBatch.lastEventID,
            "WW3: second batch's firstEventID (\(secondBatch.firstEventID)) should exceed first batch's lastEventID (\(firstBatch.lastEventID))")
    }

    // MARK: - WW4: Reconfigure handles workdir switch

    /// Start watcher on dir A.  Write to dir A (verify it fires).  Reconfigure
    /// to dir B.  Write to dir B (verify it fires).  Write to dir A again and
    /// verify that event does NOT appear in the new batches.
    func test_WW4_watcher_handles_workdir_reconfigure() async throws {
        clearPersistedState()
        let dirA = try makeTempDir()
        let dirB = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let delegate = WorkdirWatcherTestDelegate()
        let watcher = WorkdirWatcher(workdir: dirA, debounceSeconds: 0.2)
        watcher.delegate = delegate

        try watcher.start()
        defer { watcher.stop() }

        // -- Write to dirA while watching dirA --
        let expA = expectation(description: "WW4: batch from dirA")
        delegate.batchExpectations.append(expA)

        try await Task.sleep(nanoseconds: 200_000_000)
        let fileA = dirA.appendingPathComponent("in-a-\(UUID().uuidString).txt")
        try "inA".write(to: fileA, atomically: true, encoding: .utf8)

        await fulfillment(of: [expA], timeout: 15)

        let batchesAfterA = delegate.batches
        XCTAssertFalse(batchesAfterA.isEmpty, "WW4: should have gotten a batch for dirA write")
        delegate.reset()

        // -- Reconfigure to dirB --
        try watcher.reconfigureWorkdir(dirB)
        try await Task.sleep(nanoseconds: 200_000_000)

        // -- Write to dirB - should arrive --
        let expB = expectation(description: "WW4: batch from dirB")
        delegate.batchExpectations.append(expB)

        let fileB = dirB.appendingPathComponent("in-b-\(UUID().uuidString).txt")
        try "inB".write(to: fileB, atomically: true, encoding: .utf8)

        await fulfillment(of: [expB], timeout: 15)

        let batchesAfterB = delegate.batches
        XCTAssertFalse(batchesAfterB.isEmpty, "WW4: should have gotten a batch for dirB write")

        // -- Write to dirA again - should NOT appear in new batches --
        let countBeforeStaleWrite = delegate.batches.count
        try "stale".write(to: fileA, atomically: true, encoding: .utf8)

        // Wait long enough for an event to arrive if the stream is still on dirA.
        try await Task.sleep(nanoseconds: 800_000_000)

        let countAfterStaleWrite = delegate.batches.count
        // Depending on FS timing, dirA events may or may not arrive.  What we
        // can assert is that any new batch paths do NOT start with dirA.path.
        let stalePathsFound = delegate.batches
            .dropFirst(countBeforeStaleWrite)
            .flatMap { $0.changes.map(\.path) }
            .filter { $0.hasPrefix(dirA.path) }
        XCTAssertTrue(stalePathsFound.isEmpty,
            "WW4: events from old workdir (dirA) must not appear after reconfigure (found: \(stalePathsFound))")
        _ = countAfterStaleWrite  // silence unused-variable warning
    }

    // MARK: - WW5: Reboot detection via UserDefaults mocking

    /// Simulate a reboot by writing a mismatched boot time into UserDefaults,
    /// then constructing a new WorkdirWatcher (which calls `resolveSinceWhen`
    /// in `start()`).  The delegate must receive `workdirWatcherDidDetectReboot`.
    func test_WW5_watcher_reboot_detection() async throws {
        clearPersistedState()
        let tmpDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Plant a stored event ID so the watcher doesn't take the "first ever
        // launch" branch (which wouldn't check boot time at all).
        UserDefaults.standard.set(UInt64(12345), forKey: "EchoWorkdirWatcher.lastFSEventId")
        // Plant a boot time that is guaranteed to differ from the real boot time.
        // We use 1 (1970-01-01 00:00:01 UTC) which will never match a modern Mac.
        UserDefaults.standard.set(Int64(1), forKey: "EchoWorkdirWatcher.lastBootTimeSec")

        let delegate = WorkdirWatcherTestDelegate()
        let rebootExp = expectation(description: "WW5: reboot callback fired")
        delegate.rebootExpectation = rebootExp

        let watcher = WorkdirWatcher(workdir: tmpDir, debounceSeconds: 5.0)
        watcher.delegate = delegate

        try watcher.start()
        defer { watcher.stop() }

        await fulfillment(of: [rebootExp], timeout: 5)

        XCTAssertEqual(delegate.rebootCount, 1,
            "WW5: exactly one reboot notification should fire when boot times differ")

        // After a reboot, the stored event ID should be zeroed out so we start
        // fresh on the next launch.
        XCTAssertEqual(watcher.lastProcessedEventID, 0,
            "WW5: lastProcessedEventID must be reset to 0 after reboot detection")
    }

    // MARK: - WW6: stop() is idempotent

    func test_WW6_stop_is_idempotent() async throws {
        clearPersistedState()
        let tmpDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let watcher = WorkdirWatcher(workdir: tmpDir, debounceSeconds: 0.2)
        try watcher.start()

        // Multiple stops must not crash.
        watcher.stop()
        watcher.stop()
        watcher.stop()
    }

    // MARK: - WW7: start() throws when already running

    func test_WW7_start_throws_when_already_running() async throws {
        clearPersistedState()
        let tmpDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let watcher = WorkdirWatcher(workdir: tmpDir, debounceSeconds: 0.2)
        try watcher.start()
        defer { watcher.stop() }

        do {
            try watcher.start()
            XCTFail("WW7: second start() should throw watcherAlreadyRunning")
        } catch WorkdirWatcherError.watcherAlreadyRunning {
            // expected
        } catch {
            XCTFail("WW7: unexpected error — \(error)")
        }
    }

    // MARK: - WW8: start() throws for non-existent workdir

    func test_WW8_start_throws_for_inaccessible_workdir() async throws {
        clearPersistedState()
        let nonexistentDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("does-not-exist-\(UUID().uuidString)", isDirectory: true)

        let watcher = WorkdirWatcher(workdir: nonexistentDir, debounceSeconds: 0.2)

        do {
            try watcher.start()
            XCTFail("WW8: start() on non-existent dir should throw")
        } catch WorkdirWatcherError.workdirNotAccessible {
            // expected
        } catch {
            XCTFail("WW8: unexpected error — \(error)")
        }
    }
}
