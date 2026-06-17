/// Brain/BrainHealthMonitor.swift
/// Periodic health-check for the echo-brain subprocess.
///
/// Polls the brain's `get_status` RPC every `pollInterval` seconds.
/// Surfaces `BrainHealth` values through a stream; the menu-bar controller
/// observes this stream to update the status icon.
///
/// Each `get_status` call races against a 10-second deadline. An
/// unresponsive brain emits `BrainHealth.reachable = false` and the
/// poll loop continues rather than hanging.
/// Health-stream continuations are stored in a UUID-keyed dictionary.
/// Each continuation registers an `onTermination` handler that removes
/// its own entry in O(1), preventing unbounded growth.

import Foundation

// MARK: - BrainHealth

/// Snapshot of the brain's self-reported health (from `get_status` RPC).
struct BrainHealth: Sendable {
    let timestamp: Date
    let brainState: String
    let pendingTasks: Int
    let lastError: String?
    /// Whether the RPC call itself succeeded within the poll timeout.
    let reachable: Bool
    /// Mirrors `GetStatusResult.bedrock_configured`: whether the Python side
    /// has accepted credentials. Passed through for the Settings view.
    let bedrockConfigured: Bool

    /// Convenience factory for the "unreachable" case.
    static func unreachable(error: String) -> BrainHealth {
        BrainHealth(
            timestamp: Date(),
            brainState: "unknown",
            pendingTasks: 0,
            lastError: error,
            reachable: false,
            bedrockConfigured: false
        )
    }
}

// MARK: - BrainHealthMonitor

/// Polls `get_status` on a fixed schedule and publishes `BrainHealth` values.
actor BrainHealthMonitor {

    // MARK: - Configuration

    /// How often to poll (seconds).
    let pollInterval: TimeInterval

    /// Maximum time to wait for a single `get_status` response.
    let pollTimeout: TimeInterval

    // MARK: - Private

    private let log = EchoLogger.brain
    private weak var brainProcess: BrainProcess?
    private var pollTask: Task<Void, Never>?

    /// Health-stream observers keyed by UUID for O(1) removal.
    private var observers: [UUID: AsyncStream<BrainHealth>.Continuation] = [:]

    // MARK: - Init

    init(brainProcess: BrainProcess,
         pollInterval: TimeInterval = 30,
         pollTimeout: TimeInterval = 10) {
        self.brainProcess = brainProcess
        self.pollInterval = pollInterval
        self.pollTimeout  = pollTimeout
    }

    // MARK: - Stream

    /// Produces a new `BrainHealth` after each poll.
    /// The returned stream is automatically cleaned up when the caller drops it
    /// (via `onTermination`).
    var healthStream: AsyncStream<BrainHealth> {
        let id = UUID()
        return AsyncStream { [weak self] continuation in
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in await self?.removeObserver(id: id) }
            }
            Task { [weak self] in await self?.addObserver(id: id, continuation: continuation) }
        }
    }

    // MARK: - Observer management

    private func addObserver(id: UUID, continuation: AsyncStream<BrainHealth>.Continuation) {
        observers[id] = continuation
    }

    private func removeObserver(id: UUID) {
        observers.removeValue(forKey: id)
        log.debug("BrainHealthMonitor: removed observer \(id); remaining=\(observers.count)")
    }

    // MARK: - Lifecycle

    /// Begin polling.  Idempotent.
    func start() {
        guard pollTask == nil else { return }
        pollTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.pollLoop()
        }
        log.info("BrainHealthMonitor started (interval: \(pollInterval)s, timeout: \(pollTimeout)s)")
    }

    /// Stop polling and finish all subscriber streams.
    func stop() {
        pollTask?.cancel()
        pollTask = nil
        for cont in observers.values { cont.finish() }
        observers.removeAll()
        log.info("BrainHealthMonitor stopped")
    }

    // MARK: - Poll loop

    private func pollLoop() async {
        while !Task.isCancelled {
            await poll()
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
    }

    /// Issue one `get_status` call with a hard timeout.
    ///
    /// If the RPC does not complete within `pollTimeout` seconds, the call is
    /// cancelled and a `.unreachable` health snapshot is emitted. The poll
    /// loop then continues normally; one unresponsive tick does not stop
    /// monitoring.
    private func poll() async {
        guard let brain = brainProcess else { return }
        let brainState = await brain.state
        guard case .running = brainState else { return }

        let timeout = pollTimeout
        let health: BrainHealth = await withTaskGroup(of: BrainHealth.self) { group in
            // Racing task 1: the actual RPC call.
            group.addTask { [weak brain] in
                guard let brain else {
                    return .unreachable(error: "brain deallocated")
                }
                do {
                    let result: GetStatusResult = try await brain.rpcClient.call(
                        "get_status", params: GetStatusParams())
                    return BrainHealth(
                        timestamp: Date(),
                        brainState: result.state,
                        pendingTasks: result.pending_tasks,
                        lastError: result.last_error,
                        reachable: true,
                        bedrockConfigured: result.bedrock_configured
                    )
                } catch {
                    return .unreachable(error: error.localizedDescription)
                }
            }

            // Racing task 2: deadline.
            group.addTask {
                do {
                    try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                } catch {
                    // Task was cancelled before deadline; just fall through.
                }
                return .unreachable(error: "get_status timed out after \(Int(timeout))s")
            }

            // Take whichever finishes first; cancel the other.
            let first = await group.next() ?? .unreachable(error: "no result")
            group.cancelAll()
            return first
        }

        if health.reachable {
            log.debug("Health poll: state=\(health.brainState) pending=\(health.pendingTasks)")
        } else {
            log.warning("Health poll: unreachable - \(health.lastError ?? "unknown")")
        }

        for cont in observers.values { cont.yield(health) }
    }
}
