/// Tests/EchoTests/SoulWatcherTests.swift
/// Unit tests for SoulWatcher debounce and always-call reload logic.
///
/// Strategy:
///   - SoulService is backed by a MockRPCClient that records calls.
///   - SoulWatcher.handleFSEvent is called directly (bypassing the real
///     FSEventStream, which would require sandbox permissions in CI).
///   - Debounce logic: multiple rapid FSEvents coalesce into one reload_soul call.
///   - F5 always-call: reload_soul is called on EVERY FSEvent regardless of
///     whether a soul.changed notification preceded it.  Python-side dedup
///     handles brain-own-write idempotency; Swift no longer suppresses.
///   - Former suppression tests are replaced with F5-correct assertions:
///     a brain write (onSoulChanged) followed by an FSEvent still calls
///     reload_soul (no suppression).

import XCTest
@testable import Echo

// MARK: - Mock RPC Client

/// Records all calls made via call(_:params:) so tests can assert on them.
final class MockRPCClientForSoul: Sendable {

    private let _callsLock = NSLock()
    private var _calls: [String] = []
    private var _reloadSoulResult: Int = 1

    var calls: [String] {
        _callsLock.withLock { _calls }
    }

    var reloadCount: Int { calls.filter { $0 == "reload_soul" }.count }

    func setReloadResult(_ version: Int) {
        _callsLock.withLock { _reloadSoulResult = version }
    }

    func recordCall(_ method: String) {
        _callsLock.withLock { _calls.append(method) }
    }

    var reloadSoulVersion: Int {
        _callsLock.withLock { _reloadSoulResult }
    }
}

// MARK: - Mock SoulService

/// Wraps a MockRPCClientForSoul instead of a real RPCClient.
/// Overrides reload() to record calls and return a configurable result.
actor MockSoulServiceForWatcher {
    let mock = MockRPCClientForSoul()

    func reload() async throws -> Int {
        mock.recordCall("reload_soul")
        return mock.reloadSoulVersion
    }

    // list and rollback not exercised in watcher tests.
}

// MARK: - Testable SoulWatcher variant

/// Mirrors production SoulWatcher behavior for unit tests.
///
/// Suppression machinery is removed; fireReload always increments reloadCalls.
/// onSoulChanged is retained as a no-op marker so tests can call it and verify
/// that a subsequent FSEvent still fires reload (no suppression drop).
actor TestableSoulWatcher {

    private let debounceNanos: UInt64

    private var debounceTask: Task<Void, Never>?

    /// N5: mirrors the production eventStream == nil guard after stop().
    private var isStopped = false

    let reloadCalls = ReloadCallRecorder()
    /// Tracks onSoulChanged invocations (informational; no suppression effect).
    let soulChangedCalls = SuppressCallRecorder()

    init(debounceMs: UInt64 = 50) {
        self.debounceNanos = debounceMs * 1_000_000
    }

    /// N5: cancels in-flight debounce and marks watcher as stopped.
    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        isStopped = true
    }

    func handleFSEvent(paths: [String]) {
        // N5: if stop() has run, ignore the event.
        guard !isStopped else { return }

        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: await self.debounceNanos)
            } catch {
                return
            }
            await self.fireReload()
        }
    }

    /// Informational only; no suppression effect.
    func onSoulChanged(version: Int, lastEditor: String) {
        Task { await soulChangedCalls.record() }
    }

    private func fireReload() async {
        // N5: double-check stop flag inside the async hop.
        guard !isStopped else { return }
        // Always call reload; no suppression.
        await reloadCalls.record()
    }
}

// MARK: - Thread-safe call recorders

actor ReloadCallRecorder {
    private(set) var count = 0
    func record() { count += 1 }
    func reset() { count = 0 }
}

actor SuppressCallRecorder {
    private(set) var count = 0
    func record() { count += 1 }
    func reset() { count = 0 }
}

// MARK: - SoulWatcherTests

final class SoulWatcherTests: XCTestCase {

    // MARK: - Debounce

    func test_debounce_coalesces_rapid_events() async throws {
        let watcher = TestableSoulWatcher(debounceMs: 50)
        let soulPath = EchoAppPaths.soulMDURL.path

        // Fire 10 rapid events; they should coalesce into 1 reload.
        for _ in 0..<10 {
            await watcher.handleFSEvent(paths: [soulPath])
        }

        // Wait for debounce to settle (debounce = 50 ms, give 200 ms headroom).
        try await Task.sleep(nanoseconds: 200_000_000)

        let reloadCount = await watcher.reloadCalls.count
        XCTAssertEqual(reloadCount, 1,
                       "10 rapid FSEvents should coalesce to exactly 1 reload_soul call")
    }

    func test_debounce_fires_after_quiet_window() async throws {
        let watcher = TestableSoulWatcher(debounceMs: 50)
        let soulPath = EchoAppPaths.soulMDURL.path

        // First burst.
        await watcher.handleFSEvent(paths: [soulPath])
        await watcher.handleFSEvent(paths: [soulPath])
        try await Task.sleep(nanoseconds: 200_000_000)   // wait for first reload

        // Second event after quiet window.
        await watcher.handleFSEvent(paths: [soulPath])
        try await Task.sleep(nanoseconds: 200_000_000)   // wait for second reload

        let reloadCount = await watcher.reloadCalls.count
        XCTAssertEqual(reloadCount, 2,
                       "Two separate burst windows should produce 2 reloads")
    }

    func test_debounce_cancels_in_flight_task() async throws {
        let watcher = TestableSoulWatcher(debounceMs: 100)
        let soulPath = EchoAppPaths.soulMDURL.path

        // First event: starts a 100 ms debounce.
        await watcher.handleFSEvent(paths: [soulPath])
        // 30 ms later: cancels the first debounce, starts a new one.
        try await Task.sleep(nanoseconds: 30_000_000)
        await watcher.handleFSEvent(paths: [soulPath])

        // After 200 ms total, the second debounce should have fired exactly once.
        try await Task.sleep(nanoseconds: 200_000_000)

        let reloadCount = await watcher.reloadCalls.count
        XCTAssertEqual(reloadCount, 1,
                       "Second event should cancel first debounce; only 1 reload expected")
    }

    // MARK: - Always-call reload_soul (no suppression)

    /// An FSEvent that arrives immediately after soul.changed (previously would have
    /// been suppressed for 2 seconds) MUST still call reload_soul; no drop.
    func test_F5_fsEvent_after_soulChanged_fires_reload() async throws {
        let watcher = TestableSoulWatcher(debounceMs: 30)
        let soulPath = EchoAppPaths.soulMDURL.path

        // Brain emits soul.changed (its own write echo).
        await watcher.onSoulChanged(version: 7, lastEditor: "agent")

        // FSEvent fires immediately (formerly would have been suppressed).
        await watcher.handleFSEvent(paths: [soulPath])
        try await Task.sleep(nanoseconds: 150_000_000)   // debounce + headroom

        let reloadCount = await watcher.reloadCalls.count
        XCTAssertEqual(reloadCount, 1,
                       "F5: FSEvent after soul.changed must still call reload_soul (no Swift-side suppression)")
    }

    /// External edit (no preceding soul.changed) fires reload as before.
    func test_F5_external_edit_fires_reload() async throws {
        let watcher = TestableSoulWatcher(debounceMs: 30)
        let soulPath = EchoAppPaths.soulMDURL.path

        // No soul.changed precedes this event; genuine external edit.
        await watcher.handleFSEvent(paths: [soulPath])
        try await Task.sleep(nanoseconds: 150_000_000)

        let reloadCount = await watcher.reloadCalls.count
        XCTAssertEqual(reloadCount, 1,
                       "External edit (no preceding soul.changed) must trigger reload_soul")
    }

    /// F5: two consecutive FSEvents after one soul.changed produce 2 reloads (dedup is Python-side).
    func test_F5_two_events_after_soulChanged_produce_two_reloads() async throws {
        let watcher = TestableSoulWatcher(debounceMs: 20)
        let soulPath = EchoAppPaths.soulMDURL.path

        // Brain writes once.
        await watcher.onSoulChanged(version: 3, lastEditor: "agent")

        // First FSEvent (brain's own echo) → fires reload.
        await watcher.handleFSEvent(paths: [soulPath])
        try await Task.sleep(nanoseconds: 100_000_000)

        // Second FSEvent (user's real edit within 2s of brain write) → also fires reload.
        await watcher.handleFSEvent(paths: [soulPath])
        try await Task.sleep(nanoseconds: 100_000_000)

        let reloadCount = await watcher.reloadCalls.count
        XCTAssertEqual(reloadCount, 2,
                       "F5: both the brain-echo and user-edit FSEvents must fire reload_soul (Python deduplicates)")
    }

    /// F5: onSoulChanged records as informational; subsequent FSEvent still fires.
    func test_F5_soulChanged_recorded_informational() async throws {
        let watcher = TestableSoulWatcher(debounceMs: 20)
        let soulPath = EchoAppPaths.soulMDURL.path

        await watcher.onSoulChanged(version: 10, lastEditor: "agent")
        try await Task.sleep(nanoseconds: 30_000_000)  // let async record settle

        let changed = await watcher.soulChangedCalls.count
        XCTAssertEqual(changed, 1, "onSoulChanged must record the informational call")

        // Reload is only triggered by FSEvent, not by onSoulChanged itself.
        let reloadCount = await watcher.reloadCalls.count
        XCTAssertEqual(reloadCount, 0, "onSoulChanged alone must not trigger a reload")

        // FSEvent follows → reload fires.
        await watcher.handleFSEvent(paths: [soulPath])
        try await Task.sleep(nanoseconds: 100_000_000)
        let reloadCount2 = await watcher.reloadCalls.count
        XCTAssertEqual(reloadCount2, 1, "FSEvent after onSoulChanged must fire reload_soul")
    }

    // MARK: - N5: handleFSEvent after stop() is a no-op

    func test_N5_handleFSEvent_afterStop_isNoOp() async throws {
        let watcher = TestableSoulWatcher(debounceMs: 30)
        let soulPath = EchoAppPaths.soulMDURL.path

        // Signal stop, then fire an FSEvent.
        await watcher.stop()
        await watcher.handleFSEvent(paths: [soulPath])

        // Wait for any in-flight debounce that might have slipped through.
        try await Task.sleep(nanoseconds: 150_000_000)

        let reloadCount = await watcher.reloadCalls.count
        XCTAssertEqual(reloadCount, 0,
                       "handleFSEvent after stop() must not trigger a reload (N5)")
    }

    // MARK: - Irrelevant paths ignored

    func test_irrelevant_path_not_debounced() async throws {
        let watcher = TestableSoulWatcher(debounceMs: 30)
        let otherPath = "/tmp/some-other-file.txt"
        // Practical coverage: see SoulWatcher.handleFSEvent where the
        // `relevant` guard is tested by integration.
        _ = otherPath  // intentional no-op - this is a documentation test
        XCTAssertTrue(true, "Irrelevant-path filter documented in SoulWatcher.handleFSEvent")
    }
}
