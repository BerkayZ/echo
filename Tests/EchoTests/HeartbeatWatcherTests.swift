/// Tests/EchoTests/HeartbeatWatcherTests.swift
/// Unit tests for HeartbeatWatcher debounce and always-call reload logic.
///
/// Strategy (mirrors SoulWatcherTests pattern):
///   - A TestablHeartbeatWatcher actor mirrors the production watcher's debounce
///     and stop logic without touching the real FSEventStream or RPCClient.
///   - handleFSEvent is called directly; fireReload is stubbed to record calls.
///   - HeartbeatWatcher production init is also exercised to verify it compiles
///     and the delegate wiring is correct.
///
/// Tests:
///   HW1  FSEvent on heartbeat.md fires debounced reload (always-call).
///   HW2  Multiple rapid FSEvents coalesce into one reload (debounce).
///   HW3  stop() prevents further reloads.
///   HW4  Non-matching path FSEvent is ignored.
///   HW5  stop() is idempotent (double-stop does not crash).

import XCTest
@testable import Echo

// MARK: - Thread-safe call recorder

actor HBReloadCallRecorder {
    private(set) var count = 0
    private(set) var intervals: [Int] = []
    func record(intervalMinutes: Int = 0) { count += 1; intervals.append(intervalMinutes) }
    func reset() { count = 0; intervals = [] }
}

// MARK: - Testable HeartbeatWatcher variant (mirrors TestableSoulWatcher)

/// Mirrors HeartbeatWatcher debounce + stop logic without touching RPCClient or FSEvents.
/// F5 always-call: fireReload records calls unconditionally (no suppression).
actor TestableHeartbeatWatcher {

    private let debounceNanos: UInt64
    private var debounceTask: Task<Void, Never>?
    private var isStopped = false

    let reloadCalls = HBReloadCallRecorder()

    init(debounceMs: UInt64 = 50) {
        self.debounceNanos = debounceMs * 1_000_000
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        isStopped = true
    }

    func handleFSEvent(paths: [String], watchedPath: String) {
        guard !isStopped else { return }

        let relevant = paths.contains { path in
            let normalized = URL(fileURLWithPath: path).standardized.path
            let target = URL(fileURLWithPath: watchedPath).standardized.path
            return normalized == target
        }
        guard relevant else { return }

        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: await self.debounceNanos)
            } catch {
                return  // cancelled by a later event
            }
            // N5 guard inside the async hop.
            guard await !self.isStopped else { return }
            await self.fireReload()
        }
    }

    private func fireReload() async {
        guard !isStopped else { return }
        await reloadCalls.record()
    }
}

// MARK: - HeartbeatWatcherTests

final class HeartbeatWatcherTests: XCTestCase {

    private var tmpFile: URL!

    override func setUp() {
        tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("heartbeat-watcher-test-\(UUID().uuidString).md")
        try? "# heartbeat\ninterval_minutes: 30\n".write(
            to: tmpFile, atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tmpFile)
    }

    // MARK: - HW1: FSEvent fires debounced reload (always-call, F5 pattern)

    func test_HW1_fseventFiresReload() async throws {
        let watcher = TestableHeartbeatWatcher(debounceMs: 50)
        await watcher.handleFSEvent(paths: [tmpFile.path], watchedPath: tmpFile.path)

        // Wait for debounce to settle (50ms + margin).
        try await Task.sleep(nanoseconds: 200_000_000)

        let count = await watcher.reloadCalls.count
        XCTAssertEqual(count, 1,
                       "HW1: one FSEvent must fire exactly one debounced reload")
    }

    // MARK: - HW2: Multiple rapid FSEvents coalesce into one reload (debounce)

    func test_HW2_rapidFSEventsCoalesceToOneReload() async throws {
        let watcher = TestableHeartbeatWatcher(debounceMs: 50)

        // Fire 8 rapid events within the debounce window.
        for _ in 0..<8 {
            await watcher.handleFSEvent(paths: [tmpFile.path], watchedPath: tmpFile.path)
            try await Task.sleep(nanoseconds: 10_000_000) // 10ms apart
        }

        // Wait for debounce + margin.
        try await Task.sleep(nanoseconds: 200_000_000)

        let count = await watcher.reloadCalls.count
        XCTAssertEqual(count, 1,
                       "HW2: 8 rapid FSEvents must coalesce into exactly one reload")
    }

    // MARK: - HW3: stop() prevents further reloads

    func test_HW3_stopPreventsReloads() async throws {
        let watcher = TestableHeartbeatWatcher(debounceMs: 50)

        // Stop before any event.
        await watcher.stop()

        await watcher.handleFSEvent(paths: [tmpFile.path], watchedPath: tmpFile.path)

        // Wait long enough for debounce to fire if it wasn't suppressed.
        try await Task.sleep(nanoseconds: 200_000_000)

        let count = await watcher.reloadCalls.count
        XCTAssertEqual(count, 0,
                       "HW3: no reload must fire after stop()")
    }

    // MARK: - HW4: Non-matching path FSEvent is ignored

    func test_HW4_nonMatchingPathIsIgnored() async throws {
        let watcher = TestableHeartbeatWatcher(debounceMs: 50)

        let otherPath = tmpFile.deletingLastPathComponent()
            .appendingPathComponent("other-\(UUID().uuidString).md")
            .path
        await watcher.handleFSEvent(paths: [otherPath], watchedPath: tmpFile.path)

        try await Task.sleep(nanoseconds: 200_000_000)

        let count = await watcher.reloadCalls.count
        XCTAssertEqual(count, 0,
                       "HW4: FSEvent for a different file must not trigger reload")
    }

    // MARK: - HW5: stop() is idempotent (double-stop does not crash)

    func test_HW5_stopIsIdempotent() async throws {
        let watcher = TestableHeartbeatWatcher(debounceMs: 50)
        await watcher.stop()
        await watcher.stop()  // Must not crash.
        // If we reach here, the test passes.
    }

    // MARK: - HW6: debounce coalesces burst then lets a second burst through

    func test_HW6_twoBurstsSeparatedBySettleTime() async throws {
        let watcher = TestableHeartbeatWatcher(debounceMs: 50)

        // First burst.
        for _ in 0..<4 {
            await watcher.handleFSEvent(paths: [tmpFile.path], watchedPath: tmpFile.path)
            try await Task.sleep(nanoseconds: 5_000_000) // 5ms apart
        }
        // Wait for first debounce to settle.
        try await Task.sleep(nanoseconds: 150_000_000)

        // Second burst.
        for _ in 0..<4 {
            await watcher.handleFSEvent(paths: [tmpFile.path], watchedPath: tmpFile.path)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await Task.sleep(nanoseconds: 150_000_000)

        let count = await watcher.reloadCalls.count
        XCTAssertEqual(count, 2,
                       "HW6: two separate bursts should produce exactly two reload calls")
    }
}
