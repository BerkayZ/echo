/// Storage/HeartbeatWatcher.swift
/// FSEvents-based external-edit detection for heartbeat.md.
///
/// Mirrors SoulWatcher (always-call pattern) for the heartbeat subsystem.
/// Watches `workdir/heartbeat.md`. On modification (debounced 500 ms):
///   1. Always calls `reload_heartbeat()` RPC (idempotency guaranteed by Python).
///   2. On response, calls `heartbeatScheduler.updateInterval(result.interval_minutes,
///      quietHoursWindow: result.quiet_hours)` so a user editing heartbeat.md's
///      interval re-arms the Swift timer without needing to open Settings.
///
/// ## Always-call approach
///
/// Swift does NOT suppress `reload_heartbeat` after any internal write.
/// Python's `reload_heartbeat` handler is idempotent: it re-parses the file,
/// compares version/state, and no-ops cheaply when nothing changed.
/// This eliminates any drop window where a genuine user edit could be silently lost.
///
/// ## Debounce
///
/// Editors often produce multiple rapid FSEvents (truncate + write, rename-atomic).
/// All events within a 500 ms window are coalesced into one `reload_heartbeat` call.
///
/// ## Thread model
///
/// FSEventStream callback fires on a private DispatchQueue.
/// All state mutations happen through the `HeartbeatWatcher` actor.

import Foundation
import os

// MARK: - HeartbeatWatcherDelegate

/// Implemented by the caller to observe HeartbeatWatcher events.
protocol HeartbeatWatcherDelegate: AnyObject, Sendable {
    /// Called just before `reload_heartbeat` is sent to the brain (after debounce).
    func heartbeatWatcherWillReload() async
    /// Called when `reload_heartbeat` completed successfully.
    func heartbeatWatcherDidReload(intervalMinutes: Int, enabled: Bool) async
}

/// Default no-op implementations so conforming types only override what they need.
extension HeartbeatWatcherDelegate {
    func heartbeatWatcherWillReload() async {}
    func heartbeatWatcherDidReload(intervalMinutes: Int, enabled: Bool) async {}
}

// MARK: - HeartbeatWatcher

/// FSEvents watcher for heartbeat.md external edits.
///
/// Lifecycle:
///   1. `start()`: creates and schedules the FSEventStream.
///   2. `stop()`: invalidates stream, cancels pending debounce.
actor HeartbeatWatcher {

    // MARK: - Configuration

    /// Debounce window in nanoseconds (500 ms, same as SoulWatcher).
    private let debounceNanos: UInt64 = 500_000_000

    // MARK: - Dependencies

    private let rpcClient: RPCClient
    private let heartbeatScheduler: HeartbeatScheduler
    private let watchedPath: String
    private weak var delegate: (any HeartbeatWatcherDelegate)?

    private let log = Logger(subsystem: "com.echo.storage", category: "HeartbeatWatcher")

    // MARK: - FSEvents state

    private var eventStream: FSEventStreamRef?
    private let callbackQueue = DispatchQueue(label: "com.echo.heartbeatwatcher.fsevents", qos: .utility)

    // MARK: - Debounce task

    private var debounceTask: Task<Void, Never>?

    // MARK: - Init

    /// - Parameters:
    ///   - rpcClient:           The connected RPCClient used to call `reload_heartbeat`.
    ///   - heartbeatScheduler:  The scheduler whose `updateInterval` is called on reload.
    ///   - watchedPath:         Path to heartbeat.md; defaults to the production path.
    ///   - delegate:            Optional delegate for test instrumentation.
    init(
        rpcClient: RPCClient,
        heartbeatScheduler: HeartbeatScheduler,
        watchedPath: String = EchoAppPaths.workdirPath + "/heartbeat.md",
        delegate: (any HeartbeatWatcherDelegate)? = nil
    ) {
        self.rpcClient          = rpcClient
        self.heartbeatScheduler = heartbeatScheduler
        self.watchedPath        = watchedPath
        self.delegate           = delegate
    }

    // MARK: - Lifecycle

    /// Start watching heartbeat.md.  Safe to call only once.
    func start() {
        guard eventStream == nil else {
            log.warning("HeartbeatWatcher: start() called on an already-running watcher")
            return
        }

        let watchDir = (watchedPath as NSString).deletingLastPathComponent

        let selfPtr = Unmanaged.passRetained(HeartbeatWatcherBridge(watcher: self))

        var context = FSEventStreamContext(
            version: 0,
            info: selfPtr.toOpaque(),
            retain: { ptr in return ptr },
            release: { ptr in
                if let ptr { Unmanaged<HeartbeatWatcherBridge>.fromOpaque(ptr).release() }
            },
            copyDescription: nil
        )

        let flags: FSEventStreamCreateFlags =
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes) |
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents) |
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            heartbeatWatcherCallback,
            &context,
            [watchDir] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.1,
            flags
        ) else {
            log.error("HeartbeatWatcher: FSEventStreamCreate failed for \(watchDir, privacy: .public)")
            selfPtr.release()
            return
        }

        eventStream = stream
        FSEventStreamSetDispatchQueue(stream, callbackQueue)
        FSEventStreamStart(stream)
        log.info("HeartbeatWatcher: started watching \(watchDir, privacy: .public)")
    }

    /// Stop the watcher.  Idempotent.
    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        if let stream = eventStream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            eventStream = nil
        }
        log.info("HeartbeatWatcher: stopped")
    }

    // MARK: - FSEvents callback dispatch

    /// Invoked by the C callback for every FSEvent batch that includes the watched file.
    func handleFSEvent(paths: [String]) {
        guard eventStream != nil else {
            log.debug("HeartbeatWatcher: handleFSEvent called after stop() - ignoring")
            return
        }

        let relevant = paths.contains { path in
            let normalized = URL(fileURLWithPath: path).standardized.path
            let target = URL(fileURLWithPath: watchedPath).standardized.path
            return normalized == target
        }
        guard relevant else { return }

        log.debug("HeartbeatWatcher: FSEvent for heartbeat.md - scheduling debounced reload")

        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: self.debounceNanos)
            } catch {
                return
            }
            await self.fireReload()
        }
    }

    // MARK: - Reload logic

    /// Always calls reload_heartbeat; Python deduplicates own-write echoes via state comparison.
    private func fireReload() async {
        log.info("HeartbeatWatcher: FSEvent settled - calling reload_heartbeat (Python deduplicates)")
        await delegate?.heartbeatWatcherWillReload()
        do {
            let result: ReloadHeartbeatResult = try await rpcClient.call(
                "reload_heartbeat",
                params: ReloadHeartbeatParams()
            )
            log.info("HeartbeatWatcher: reload_heartbeat ok enabled=\(result.enabled) interval=\(result.interval_minutes)")
            heartbeatScheduler.updateInterval(result.interval_minutes)
            await delegate?.heartbeatWatcherDidReload(
                intervalMinutes: result.interval_minutes,
                enabled: result.enabled
            )
        } catch {
            // Non-fatal: the scheduler continues with its last-known interval.
            // Python returns -32601 if reload_heartbeat is not yet registered; that
            // is expected during early deployment and is not treated as an error.
            log.warning("HeartbeatWatcher: reload_heartbeat failed - \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - FSEventStream C callback bridge

private final class HeartbeatWatcherBridge: @unchecked Sendable {
    let watcher: HeartbeatWatcher
    init(watcher: HeartbeatWatcher) { self.watcher = watcher }
}

private func heartbeatWatcherCallback(
    _ streamRef: ConstFSEventStreamRef,
    _ clientCallBackInfo: UnsafeMutableRawPointer?,
    _ numEvents: Int,
    _ eventPaths: UnsafeMutableRawPointer,
    _ eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    _ eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let info = clientCallBackInfo else { return }
    let bridge = Unmanaged<HeartbeatWatcherBridge>.fromOpaque(info).takeUnretainedValue()

    let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
    let pathCount = CFArrayGetCount(cfPaths)
    guard pathCount > 0 else { return }
    var paths: [String] = []
    paths.reserveCapacity(pathCount)
    for i in 0..<pathCount {
        if let rawPtr = CFArrayGetValueAtIndex(cfPaths, i) {
            let cfStr = Unmanaged<CFString>.fromOpaque(rawPtr).takeUnretainedValue()
            paths.append(cfStr as String)
        }
    }
    guard !paths.isEmpty else { return }

    let watcher = bridge.watcher
    Task {
        await watcher.handleFSEvent(paths: paths)
    }
}
