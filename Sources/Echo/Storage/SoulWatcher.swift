/// Storage/SoulWatcher.swift
/// FSEvents-based external-edit detection for soul.md.
///
/// Watches `workdir/soul.md` via FSEventStreamCreate (not polling).
/// On a detected modification, debounces 500 ms and then ALWAYS calls
/// `reload_soul()` on the brain.
///
/// ## Reload-loop suppression (always-call approach)
///
/// Previous implementation: Swift suppressed `reload_soul` for 2 s after
/// a `soul.changed` notification from the brain, to avoid a reload loop
/// on the brain's own atomic write. A genuine user edit landing within
/// that 2 s window was silently dropped.
///
/// Current approach: Swift ALWAYS calls `reload_soul` on every FSEvent
/// (after the 500 ms debounce). The Python `reload_soul` handler is
/// idempotent: it re-parses the file, compares `(version, last_editor)`,
/// and returns the current version as a no-op when the file hasn't changed.
///   - External user edit landing any time: reload_soul ingests it.
///   - Brain's own write echo: Python compares version/editor and no-ops.
///   - No drop window exists.
///
/// `onSoulChanged(version:lastEditor:)` is retained for logging and for the
/// delegate's informational callback; it no longer drives suppression.
///
/// ## Debounce
///
/// Editors (Vim, VS Code, even `echo >`) often produce multiple rapid
/// FSEvents (truncate + write, or rename-atomic).  All events within a
/// 500 ms window are coalesced into one `reload_soul` call.
///
/// ## Thread model
///
/// FSEventStream callback fires on a private DispatchQueue.
/// All state mutations happen through the `SoulWatcher` actor so no
/// shared-mutable-state race is possible.

import Foundation
import os

// MARK: - SoulWatcherDelegate

/// Implemented by the caller (AppDelegate / test harness) to observe calls.
///
/// `soulWatcherDidSuppressReload` has been removed. Swift no longer suppresses
/// any `reload_soul` calls; Python-side dedup handles brain own-write
/// idempotency. The `soulWatcherOnSoulChanged` callback is retained as an
/// informational hook for logging/test observation only.
protocol SoulWatcherDelegate: AnyObject, Sendable {
    /// Called when `reload_soul` is about to be sent to the brain (after debounce).
    func soulWatcherWillReload() async
    /// Called when a `reload_soul` call completed (version = returned soul_version).
    func soulWatcherDidReload(to version: Int) async
    /// Called when `soul.changed` notification is received from the brain (informational).
    func soulWatcherOnSoulChanged(version: Int, lastEditor: String) async
}

/// Default no-op implementations so conforming types only override what they need.
extension SoulWatcherDelegate {
    func soulWatcherWillReload() async {}
    func soulWatcherDidReload(to version: Int) async {}
    func soulWatcherOnSoulChanged(version: Int, lastEditor: String) async {}
}

// MARK: - SoulWatcher

/// FSEvents watcher for soul.md external edits.
///
/// Lifecycle:
///   1. `start()`: creates and schedules the FSEventStream.
///   2. `onSoulChanged(version:lastEditor:)`: call when `soul.changed`
///      notification arrives (Python → Swift); used for logging only.
///   3. `stop()`: invalidates stream, cancels pending debounce.
///
/// Swift no longer suppresses `reload_soul` after a brain write.
/// Every FSEvent (after 500 ms debounce) unconditionally calls `reload_soul`.
/// Python-side dedup via `(version, last_editor)` comparison makes the call
/// a cheap no-op when soul.md hasn't changed since the brain wrote it.
actor SoulWatcher {

    // MARK: - Configuration

    /// Debounce window in nanoseconds (500 ms).
    private let debounceNanos: UInt64 = 500_000_000

    // MARK: - Dependencies

    private let soulService: SoulService
    private let watchedPath: String
    private weak var delegate: (any SoulWatcherDelegate)?

    private let log = Logger(subsystem: "com.echo.storage", category: "SoulWatcher")

    // MARK: - FSEvents state (managed from DispatchQueue callback)

    private var eventStream: FSEventStreamRef?
    private let callbackQueue = DispatchQueue(label: "com.echo.soulwatcher.fsevents", qos: .utility)

    // MARK: - Debounce task

    private var debounceTask: Task<Void, Never>?

    // MARK: - Init

    /// - Parameters:
    ///   - soulService: the SoulService actor that issues `reload_soul` RPC.
    ///   - watchedPath: path to soul.md; defaults to `EchoAppPaths.soulMDURL.path`.
    ///   - delegate: optional delegate for test instrumentation.
    init(
        soulService: SoulService,
        watchedPath: String = EchoAppPaths.soulMDURL.path,
        delegate: (any SoulWatcherDelegate)? = nil
    ) {
        self.soulService = soulService
        self.watchedPath = watchedPath
        self.delegate = delegate
    }

    // MARK: - Lifecycle

    /// Start watching soul.md.  Safe to call only once.
    func start() {
        guard eventStream == nil else {
            log.warning("SoulWatcher: start() called on an already-running watcher")
            return
        }

        // FSEventStream watches the containing directory; we filter to the
        // specific file in the callback.
        let watchDir = (watchedPath as NSString).deletingLastPathComponent

        // Bridge `self` (actor) into the C callback via Unmanaged.
        // The callback will hop back onto the actor via a Task.
        let selfPtr = Unmanaged.passRetained(SoulWatcherBridge(watcher: self))

        var context = FSEventStreamContext(
            version: 0,
            info: selfPtr.toOpaque(),
            retain: { ptr in
                // Retain: called by CoreServices when the stream is created.
                // We return the same pointer; retain counting is managed by Unmanaged.
                return ptr
            },
            release: { ptr in
                // Release: called when the stream is invalidated.
                if let ptr { Unmanaged<SoulWatcherBridge>.fromOpaque(ptr).release() }
            },
            copyDescription: nil
        )

        // Create the stream watching the workdir directory.
        let flags: FSEventStreamCreateFlags =
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes) |
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents) |
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            soulWatcherCallback,
            &context,
            [watchDir] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.1,   // latency seconds: we do our own debounce; keep this short
            flags
        ) else {
            log.error("SoulWatcher: FSEventStreamCreate failed for \(watchDir, privacy: .public)")
            selfPtr.release()
            return
        }

        eventStream = stream
        FSEventStreamSetDispatchQueue(stream, callbackQueue)
        FSEventStreamStart(stream)
        log.info("SoulWatcher: started watching \(watchDir, privacy: .public)")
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
        log.info("SoulWatcher: stopped")
    }

    // MARK: - soul.changed notification handler (Python → Swift)

    /// Called when the `soul.changed` RPC notification arrives from the brain.
    ///
    /// This method no longer sets a suppression marker. It is retained for
    /// logging and for the delegate's informational callback only. Swift always
    /// calls `reload_soul` regardless of whether a `soul.changed` was received;
    /// Python-side dedup handles the idempotency for the brain's own writes.
    ///
    /// - Parameters:
    ///   - version:    the `version` field from `SoulChangedParams`.
    ///   - lastEditor: the `last_editor` value from the written frontmatter
    ///                 (typically "agent"); used for logging.
    func onSoulChanged(version: Int, lastEditor: String) {
        log.info("SoulWatcher: soul.changed received v=\(version) editor=\(lastEditor, privacy: .public) (informational; no suppression)")
        Task { [weak self] in
            guard let self else { return }
            await self.delegate?.soulWatcherOnSoulChanged(version: version, lastEditor: lastEditor)
        }
    }

    // MARK: - FSEvents callback dispatch (called from the C callback bridge)

    /// Invoked by the C callback for every FSEvent batch that includes the
    /// watched file. Schedules a debounced reload.
    ///
    /// Early-returns when the watcher has been stopped. The C-callback hop-task
    /// (`Task { await watcher.handleFSEvent(paths:) }`) is untracked; if `stop()` runs
    /// while that task is in flight this guard prevents a post-stop reload from firing.
    func handleFSEvent(paths: [String]) {
        // If stop() has already run, eventStream is nil; ignore the event.
        guard eventStream != nil else {
            log.debug("SoulWatcher: handleFSEvent called after stop() - ignoring")
            return
        }

        // Filter to events that touch soul.md specifically.
        let relevant = paths.contains { path in
            let normalized = URL(fileURLWithPath: path).standardized.path
            let target = URL(fileURLWithPath: watchedPath).standardized.path
            return normalized == target
        }
        guard relevant else { return }

        log.debug("SoulWatcher: FSEvent for soul.md - scheduling debounced reload")

        // Cancel any pending debounce and replace it.
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: self.debounceNanos)
            } catch {
                // Task was cancelled (another event arrived within the window).
                return
            }
            await self.fireReload()
        }
    }

    // MARK: - Reload logic

    /// Always call reload_soul (no suppression).
    /// Python deduplicates brain-own-write echoes via (version, last_editor) comparison.
    private func fireReload() async {
        log.info("SoulWatcher: FSEvent settled - calling reload_soul (Python deduplicates)")
        await delegate?.soulWatcherWillReload()
        do {
            let version = try await soulService.reload()
            log.info("SoulWatcher: reload_soul returned soul_version=\(version)")
            await delegate?.soulWatcherDidReload(to: version)
        } catch {
            // Non-fatal: the brain handles last-known-good fallback internally.
            log.error("SoulWatcher: reload_soul failed - \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - FSEventStream C callback bridge

/// Thin Obj-C-compatible wrapper to bridge the C FSEventStream callback
/// back to the Swift actor safely.
private final class SoulWatcherBridge: @unchecked Sendable {
    let watcher: SoulWatcher
    init(watcher: SoulWatcher) { self.watcher = watcher }
}

/// C-compatible FSEventStream callback.
private func soulWatcherCallback(
    _ streamRef: ConstFSEventStreamRef,
    _ clientCallBackInfo: UnsafeMutableRawPointer?,
    _ numEvents: Int,
    _ eventPaths: UnsafeMutableRawPointer,
    _ eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    _ eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let info = clientCallBackInfo else { return }
    let bridge = Unmanaged<SoulWatcherBridge>.fromOpaque(info).takeUnretainedValue()

    // Extract paths from the CFArray.
    // FSEventStream passes eventPaths as an untyped pointer to a CFArray.
    // We bridge it via Unmanaged / CFBridging.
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

    // Hop onto the actor; the callback runs on the watcher's dispatch queue.
    let watcher = bridge.watcher
    Task {
        await watcher.handleFSEvent(paths: paths)
    }
}
