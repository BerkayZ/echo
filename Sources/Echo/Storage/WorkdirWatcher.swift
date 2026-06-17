/// Storage/WorkdirWatcher.swift
/// Recursive FSEvents workdir watcher.
///
/// Watches a workdir root recursively via `FSEventStreamCreate` with
/// `kFSEventStreamCreateFlagFileEvents`.  All raw paths are forwarded to the
/// brain without any ignore filtering - brain's `ignore.py` (IgnoreMatcher)
/// is the single source of truth for `.gitignore` + `.echoignore` +
/// built-in defaults.
///
/// ## FSEvents design
///
/// - Flags: UseCFTypes | FileEvents | NoDefer - identical to SoulWatcher /
///   HeartbeatWatcher, plus FileEvents for per-file granularity.
/// - Latency: 0.5 s - brain-facing watcher coalesces larger batches than the
///   single-file soul/heartbeat watchers (0.1 s).
/// - `sinceWhen`: persisted in UserDefaults (`EchoWorkdirWatcher.lastFSEventId`)
///   so events that arrived while Echo was not running are replayed on next
///   launch.  On first launch (no stored ID) we use
///   `kFSEventStreamEventIdSinceNow` to avoid replaying the entire history.
///
/// ## Boot-time reconciliation
///
/// FSEvent IDs are monotonically increasing but the sequence *resets* across
/// device reboots.  To detect reboots we store the kernel boot-time alongside
/// the last event ID.  On launch, if the current boot time differs from the
/// stored boot time we fall back to `kFSEventStreamEventIdSinceNow` and fire
/// `workdirWatcherDidDetectReboot(_:)` so the brain can decide whether to
/// run a full reconciliation scan.
///
/// Boot time is read via `sysctlbyname("kern.boottime")` once at init; the
/// value is a `timeval` struct whose `tv_sec` component gives wall-clock
/// seconds since epoch, stable for the lifetime of the boot.
///
/// ## Application-layer debounce
///
/// The 0.5 s FSEvents latency is a kernel-level coalescing hint.  An
/// additional 5-second (configurable) application-layer debounce window
/// coalesces all paths that arrive within that window into one
/// `WorkdirChangeBatch`.  This mirrors SoulWatcher / HeartbeatWatcher but
/// with a longer window appropriate for large-burst scenarios (e.g. a
/// `git checkout` of 500 files).  Implementation: Task.sleep cancellation
/// pattern (same as SoulWatcher).
///
/// ## Thread model
///
/// `WorkdirWatcher` is `@MainActor`-isolated per the public API spec.
/// The FSEvents C callback fires on a private serial DispatchQueue.  The
/// callback marshals batches back onto the MainActor via
/// `Task { @MainActor in ... }`.
///
/// ## Memory
///
/// Each batch is delivered to the delegate and then released.  The watcher
/// holds no unbounded change history; only `lastFSEventId` (a `UInt64`) is
/// retained between batches.

import Foundation
import os

// MARK: - Public types

/// A single file-system change event delivered by the watcher.
public struct WorkdirChange: Sendable {
    public enum Kind: String, Sendable {
        case created
        case modified
        case removed
        case renamed
    }

    public let path: String
    public let kind: Kind
    public let timestamp: Date
}

/// A coalesced batch of changes produced by the 5-second debounce window.
public struct WorkdirChangeBatch: Sendable {
    public let changes: [WorkdirChange]
    /// FSEvent ID of the oldest event in this batch.
    public let firstEventID: UInt64
    /// FSEvent ID of the newest event in this batch.
    public let lastEventID: UInt64
    /// Wall-clock time at which this batch was delivered to the delegate.
    public let coalescedAt: Date
}

// MARK: - Delegate protocol

/// Implemented by the caller (AppDelegate / RPC bridge / test harness).
///
/// Both methods are `async` so the implementation can do RPC calls without
/// blocking the main actor.
public protocol WorkdirWatcherDelegate: AnyObject, Sendable {
    /// Called with a coalesced batch of changes (5-second debounce window).
    func workdirWatcher(_ watcher: WorkdirWatcher, didDetectBatch batch: WorkdirChangeBatch) async

    /// Called once at launch if a device reboot is detected - the brain may
    /// want to initiate a full reconciliation scan.
    func workdirWatcherDidDetectReboot(_ watcher: WorkdirWatcher) async
}

/// Default no-op implementations so conforming types only override what they need.
public extension WorkdirWatcherDelegate {
    func workdirWatcher(_ watcher: WorkdirWatcher, didDetectBatch batch: WorkdirChangeBatch) async {}
    func workdirWatcherDidDetectReboot(_ watcher: WorkdirWatcher) async {}
}

// MARK: - Errors

/// Typed errors for WorkdirWatcher lifecycle operations.
public enum WorkdirWatcherError: Error {
    case streamCreationFailed
    case workdirNotAccessible(URL)
    case watcherAlreadyRunning
}

// MARK: - WorkdirWatcher

/// Recursive FSEvents watcher for the user's Echo workdir.
///
/// Lifecycle:
///   1. `init(workdir:debounceSeconds:)` - configure paths and timing.
///   2. `start()` - creates + schedules the FSEventStream.
///   3. `stop()` - tears down the stream + cancels any in-flight debounce.
///   4. `reconfigureWorkdir(_:)` - stops the old stream and starts a new one.
///
/// NO ignore filtering happens here - all raw paths are forwarded to the
/// brain so that brain's IgnoreMatcher is the single source of truth.
@MainActor
public final class WorkdirWatcher {

    // MARK: - Constants

    /// UserDefaults key for the persisted last FSEvent ID.
    private static let eventIDKey = "EchoWorkdirWatcher.lastFSEventId"
    /// UserDefaults key for the persisted boot-time (seconds since epoch).
    private static let bootTimeKey = "EchoWorkdirWatcher.lastBootTimeSec"

    // MARK: - Configuration

    private var workdir: URL
    private let debounceNanos: UInt64

    // MARK: - Delegate

    public weak var delegate: WorkdirWatcherDelegate?

    // MARK: - FSEvents state

    /// The live FSEventStream reference (non-nil while running).
    private var eventStream: FSEventStreamRef?
    /// Serial queue on which the FSEvents C callback fires.
    private let callbackQueue = DispatchQueue(
        label: "com.echo.workdirwatcher.fsevents",
        qos: .utility
    )

    // MARK: - Debounce state (MainActor-isolated)

    private var debounceTask: Task<Void, Never>?
    /// Paths + flags accumulated during the current debounce window.
    private var pendingChanges: [WorkdirChange] = []
    private var pendingFirstEventID: UInt64 = 0
    private var pendingLastEventID: UInt64 = 0

    // MARK: - Persisted state

    private let defaults = UserDefaults.standard
    /// The last FSEvent ID that was fully processed and persisted.
    public private(set) var lastProcessedEventID: UInt64 = 0

    // MARK: - Logging

    private let log = Logger(subsystem: "com.echo.storage", category: "WorkdirWatcher")

    // MARK: - Init

    /// - Parameters:
    ///   - workdir:         Root directory to watch recursively.
    ///   - debounceSeconds: Application-layer debounce window (default 5 s).
    public init(workdir: URL, debounceSeconds: TimeInterval = 5.0) {
        self.workdir = workdir
        // Convert seconds to nanoseconds clamped to a safe range.
        let clampedSeconds = max(0.1, min(60.0, debounceSeconds))
        self.debounceNanos = UInt64(clampedSeconds * 1_000_000_000)

        // Restore the last persisted event ID.
        let storedID = defaults.object(forKey: Self.eventIDKey) as? UInt64 ?? 0
        self.lastProcessedEventID = storedID
    }

    // MARK: - Lifecycle

    /// Start the FSEventStream.
    ///
    /// - Throws: `WorkdirWatcherError.watcherAlreadyRunning` if `start()` has
    ///   already been called without a matching `stop()`.
    ///   `WorkdirWatcherError.workdirNotAccessible` if the path is not reachable.
    ///   `WorkdirWatcherError.streamCreationFailed` if CoreServices fails.
    public func start() throws {
        guard eventStream == nil else {
            log.warning("WorkdirWatcher: start() called on already-running watcher")
            throw WorkdirWatcherError.watcherAlreadyRunning
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: workdir.path, isDirectory: &isDir),
              isDir.boolValue else {
            log.error("WorkdirWatcher: workdir not accessible at \(self.workdir.path, privacy: .public)")
            throw WorkdirWatcherError.workdirNotAccessible(workdir)
        }

        let sinceWhen = resolveSinceWhen()
        try createAndStartStream(workdir: workdir, sinceWhen: sinceWhen)
    }

    /// Stop the FSEventStream.  Idempotent - safe to call more than once.
    public func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        pendingChanges.removeAll()
        tearDownStream()
        log.info("WorkdirWatcher: stopped")
    }

    /// Stop the current stream (if any) and start a new one on `newWorkdir`.
    ///
    /// - Throws: Same errors as `start()`.
    public func reconfigureWorkdir(_ newWorkdir: URL) throws {
        log.info("WorkdirWatcher: reconfiguring from \(self.workdir.path, privacy: .public) to \(newWorkdir.path, privacy: .public)")
        // Tear down existing stream; discard pending events for the old workdir.
        debounceTask?.cancel()
        debounceTask = nil
        pendingChanges.removeAll()
        tearDownStream()

        workdir = newWorkdir
        // On reconfigure, start fresh from the current event horizon so we don't
        // replay old events from a different workdir.
        let freshID = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        try createAndStartStream(workdir: newWorkdir, sinceWhen: freshID)
    }

    // MARK: - Boot-time reconciliation

    /// Reads the current kernel boot time via `sysctlbyname("kern.boottime")`.
    /// Returns seconds-since-epoch as an Int64, or 0 on failure.
    private static func currentBootTimeSec() -> Int64 {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        let result = sysctlbyname("kern.boottime", &tv, &size, nil, 0)
        guard result == 0 else { return 0 }
        return Int64(tv.tv_sec)
    }

    /// Determines the `sinceWhen` parameter for FSEventStreamCreate.
    ///
    /// - On first ever launch (no stored event ID): `kFSEventStreamEventIdSinceNow`.
    /// - On reboot (stored boot time differs from current): `kFSEventStreamEventIdSinceNow`
    ///   + triggers the reconcile delegate callback.
    /// - Normal launch: the stored last event ID, so missed events are replayed.
    private func resolveSinceWhen() -> FSEventStreamEventId {
        let storedBootTime = defaults.object(forKey: Self.bootTimeKey) as? Int64 ?? 0
        let currentBootTime = Self.currentBootTimeSec()

        // Persist the current boot time so future launches can compare.
        defaults.set(currentBootTime, forKey: Self.bootTimeKey)

        // No stored event ID → first ever launch.
        guard lastProcessedEventID > 0 else {
            log.info("WorkdirWatcher: first launch - starting from kFSEventStreamEventIdSinceNow")
            return FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        }

        // Boot time changed → device was rebooted; old event IDs are invalid.
        if storedBootTime != 0 && currentBootTime != storedBootTime {
            log.info("WorkdirWatcher: reboot detected (storedBoot=\(storedBootTime) currentBoot=\(currentBootTime)) - starting from now, notifying delegate")
            // Clear the stale event ID; it means nothing across a reboot.
            persistEventID(0)
            // Fire the reconcile callback asynchronously.
            let watcher = self
            Task { @MainActor in
                await watcher.delegate?.workdirWatcherDidDetectReboot(watcher)
            }
            return FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        }

        // Normal resume - replay missed events strictly after the last known good
        // ID.  FSEventStreamCreate's `sinceWhen` parameter is inclusive at the
        // given ID, so we pass lastProcessedEventID + 1 to avoid replaying the
        // final event that was already delivered and persisted.
        let resumeID = lastProcessedEventID &+ 1   // wrapping add; overflow is
                                                    // astronomically unlikely in
                                                    // practice (UInt64 max IDs)
        log.info("WorkdirWatcher: resuming from sinceWhen=\(resumeID) (lastEventID=\(self.lastProcessedEventID))")
        return FSEventStreamEventId(resumeID)
    }

    // MARK: - FSEventStream management

    private func createAndStartStream(workdir: URL, sinceWhen: FSEventStreamEventId) throws {
        // Bridge self into the C callback via a heap-allocated wrapper.
        let bridge = WorkdirWatcherBridge(watcher: self)
        let selfPtr = Unmanaged.passRetained(bridge)

        var context = FSEventStreamContext(
            version: 0,
            info: selfPtr.toOpaque(),
            retain: { ptr in return ptr },
            release: { ptr in
                if let ptr { Unmanaged<WorkdirWatcherBridge>.fromOpaque(ptr).release() }
            },
            copyDescription: nil
        )

        let flags: FSEventStreamCreateFlags =
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes) |
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents) |
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            workdirWatcherCallback,
            &context,
            [workdir.path] as CFArray,
            sinceWhen,
            0.5,  // latency seconds - larger than soul/heartbeat (0.1s) because
                  // we coalesce bigger batches at the recursive workdir level.
            flags
        ) else {
            selfPtr.release()
            log.error("WorkdirWatcher: FSEventStreamCreate failed for \(workdir.path, privacy: .public)")
            throw WorkdirWatcherError.streamCreationFailed
        }

        eventStream = stream
        FSEventStreamSetDispatchQueue(stream, callbackQueue)
        FSEventStreamStart(stream)
        log.info("WorkdirWatcher: started watching \(workdir.path, privacy: .public) sinceWhen=\(sinceWhen)")
    }

    private func tearDownStream() {
        if let stream = eventStream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            eventStream = nil
        }
    }

    // MARK: - FSEvents callback dispatch (called via bridge from C callback)

    /// Invoked by the C callback for every FSEvent batch.
    ///
    /// Called on the `callbackQueue` dispatch queue; marshalled to MainActor
    /// before touching any mutable state.
    ///
    /// - Parameters:
    ///   - rawPaths: File paths reported by FSEvents.
    ///   - rawFlags: Parallel array of `FSEventStreamEventFlags` per path.
    ///   - rawIDs:   Parallel array of `FSEventStreamEventId` per path.
    nonisolated func handleFSEventBatch(
        rawPaths: [String],
        rawFlags: [FSEventStreamEventFlags],
        rawIDs: [FSEventStreamEventId]
    ) {
        // Marshal to the MainActor for all mutable-state access.
        Task { @MainActor in
            self.processBatchOnMain(rawPaths: rawPaths, rawFlags: rawFlags, rawIDs: rawIDs)
        }
    }

    /// Process the batch on the MainActor: categorize events, accumulate pending
    /// changes, and arm/reset the debounce timer.
    @MainActor
    private func processBatchOnMain(
        rawPaths: [String],
        rawFlags: [FSEventStreamEventFlags],
        rawIDs: [FSEventStreamEventId]
    ) {
        // Guard against callbacks arriving after stop().
        guard eventStream != nil else {
            log.debug("WorkdirWatcher: batch arrived after stop() - ignoring")
            return
        }

        let now = Date()
        var batchMinID: UInt64 = UInt64.max
        var batchMaxID: UInt64 = 0

        for i in 0..<rawPaths.count {
            let flags = rawFlags[i]
            let eventID = rawIDs[i]

            // Skip directory events - the recursive watch already covers files
            // inside directories; emitting the parent dir would double-report.
            if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0 {
                continue
            }

            // Determine the event kind from the FSEvents flags.
            // Renamed wins over removed (rename produces two events: old path
            // with Renamed flag + new path with Renamed flag).
            let kind: WorkdirChange.Kind
            if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed) != 0 {
                kind = .renamed
            } else if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved) != 0 {
                kind = .removed
            } else if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated) != 0 {
                kind = .created
            } else if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified) != 0 {
                kind = .modified
            } else {
                // Other flags (e.g. xattr-only, inode-only) - treat as modified
                // so the brain can decide if it matters.
                kind = .modified
            }

            pendingChanges.append(WorkdirChange(path: rawPaths[i], kind: kind, timestamp: now))

            if eventID < batchMinID { batchMinID = eventID }
            if eventID > batchMaxID { batchMaxID = eventID }
        }

        // Nothing relevant in this batch (all were directory events).
        guard !pendingChanges.isEmpty, batchMaxID > 0 else { return }

        // Update window-level event ID bounds.
        if pendingFirstEventID == 0 || batchMinID < pendingFirstEventID {
            pendingFirstEventID = batchMinID
        }
        if batchMaxID > pendingLastEventID {
            pendingLastEventID = batchMaxID
        }

        log.debug("WorkdirWatcher: accumulated \(self.pendingChanges.count) pending changes - resetting debounce")

        // Cancel any existing debounce and start fresh.
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: self.debounceNanos)
            } catch {
                // Task was cancelled - another event arrived within the window.
                return
            }
            await self.fireBatch()
        }
    }

    // MARK: - Batch delivery

    @MainActor
    private func fireBatch() async {
        // Guard: stream might have been stopped while debounce was in flight.
        guard eventStream != nil else {
            log.debug("WorkdirWatcher: fireBatch - stream stopped, discarding")
            pendingChanges.removeAll()
            pendingFirstEventID = 0
            pendingLastEventID = 0
            return
        }

        let changes = pendingChanges
        let firstID = pendingFirstEventID
        let lastID  = pendingLastEventID

        // Clear accumulator before the async delegate call so a new burst can
        // begin accumulating immediately.
        pendingChanges.removeAll()
        pendingFirstEventID = 0
        pendingLastEventID = 0

        let batch = WorkdirChangeBatch(
            changes: changes,
            firstEventID: firstID,
            lastEventID: lastID,
            coalescedAt: Date()
        )

        log.info("WorkdirWatcher: delivering batch of \(changes.count) changes (eventIDs \(firstID)-\(lastID))")

        // Persist the last event ID before the delegate call so that if the
        // delegate call throws / the app crashes, we still don't replay.
        persistEventID(lastID)

        await delegate?.workdirWatcher(self, didDetectBatch: batch)
    }

    // MARK: - Persistence

    private func persistEventID(_ id: UInt64) {
        lastProcessedEventID = id
        defaults.set(id, forKey: Self.eventIDKey)
    }
}

// MARK: - FSEventStream C callback bridge

/// Heap-allocated wrapper so the C callback can reach the watcher.
/// `@unchecked Sendable` because the watcher reference is only accessed
/// via the explicit MainActor hop in `handleFSEventBatch`.
private final class WorkdirWatcherBridge: @unchecked Sendable {
    let watcher: WorkdirWatcher
    init(watcher: WorkdirWatcher) { self.watcher = watcher }
}

/// C-compatible FSEventStream callback.
///
/// Fires on the watcher's private serial DispatchQueue.  Extracts paths,
/// flags, and event IDs from the FSEvents arrays and hands them to the
/// watcher's `handleFSEventBatch` which marshals onto the MainActor.
private func workdirWatcherCallback(
    _ streamRef: ConstFSEventStreamRef,
    _ clientCallBackInfo: UnsafeMutableRawPointer?,
    _ numEvents: Int,
    _ eventPaths: UnsafeMutableRawPointer,
    _ eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    _ eventIDs: UnsafePointer<FSEventStreamEventId>
) {
    guard let info = clientCallBackInfo else { return }
    let bridge = Unmanaged<WorkdirWatcherBridge>.fromOpaque(info).takeUnretainedValue()

    // Extract paths from the CFArray that FSEvents hands us.
    let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
    let pathCount = CFArrayGetCount(cfPaths)
    guard pathCount > 0 else { return }

    var paths = [String]()
    var flags = [FSEventStreamEventFlags]()
    var ids   = [FSEventStreamEventId]()

    paths.reserveCapacity(pathCount)
    flags.reserveCapacity(pathCount)
    ids.reserveCapacity(pathCount)

    for i in 0..<pathCount {
        guard let rawPtr = CFArrayGetValueAtIndex(cfPaths, i) else { continue }
        let cfStr = Unmanaged<CFString>.fromOpaque(rawPtr).takeUnretainedValue()
        // Resolve symlinks (e.g. /var -> /private/var on macOS) so that paths
        // are canonical and match what the rest of the app uses.  This is cheap
        // for an already-resolved path and prevents mismatches where FSEvents
        // returns /private/var/... but callers hold /var/... references.
        let rawPath = cfStr as String
        let canonicalPath = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path
        paths.append(canonicalPath)
        flags.append(eventFlags[i])
        ids.append(eventIDs[i])
    }

    guard !paths.isEmpty else { return }

    bridge.watcher.handleFSEventBatch(rawPaths: paths, rawFlags: flags, rawIDs: ids)
}
