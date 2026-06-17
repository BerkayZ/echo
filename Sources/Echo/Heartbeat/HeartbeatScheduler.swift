/// Heartbeat/HeartbeatScheduler.swift
/// DispatchSourceTimer-based heartbeat scheduler.
///
/// ## Design summary
///
/// - One-shot re-arm: each fire recomputes `nextEligibleFire` from scratch via
///   `QuietHours.nextFireDate`. This makes sleep/wake recovery, quiet-hours
///   advancement, and interval changes trivially correct.
/// - QoS: `.utility` (background work; OS coalesces wakeups for power).
/// - Leeway: `min(interval/10, 60s)` (power-friendly; heartbeat is not latency-sensitive).
/// - No overlapping ticks: `isTickRunning` flag; skip + log if still running.
/// - Sleep/wake: observe willSleep/didWake. On wake, re-arm from `now`;
///   do NOT replay missed ticks; log the gap to events.db.
/// - heartbeat-state.json: persists `lastTickStartedAt`,
///   `lastTickCompletedAt`, `lastArmedDeadline`. Used for best-effort
///   interruption detection on reboot.
///
/// ## RPC timeout
/// `run_heartbeat_tick` blocks until the whole tick completes. Ceiling:
///   max tasks x 60s = up to 5 tasks x 60s = 300s; +30s watchdog = 330s.
/// Swift RPC timeout = 330s. The `isTickRunning` watchdog clears the flag
/// after `tickWallClockCeiling + 30s` if the RPC never returned.
///
/// ## heartbeat.md FSEvents
/// Python reloads heartbeat.md per-tick, so a dedicated FSEvents watcher
/// for task-content changes is not built.
/// For interval changes (user edits heartbeat.md or Settings changes interval),
/// call `updateInterval(_:quietHoursWindow:)` to re-arm the timer.
///
/// ## Focus mode
/// Focus is NOT in the eligibility predicate. Ticks run during Focus; only
/// notification surfacing is affected (handled by NotificationTool / Python
/// executor, not here).

import Foundation
import AppKit
import os

// MARK: - HeartbeatStateJSON

/// Persisted state written to `config/heartbeat-state.json`.
/// Best-effort: written on tick start/complete and arm; read on boot for gap detection.
private struct HeartbeatStateJSON: Codable {
    var lastTickStartedAt:   String?   // ISO-8601
    var lastTickCompletedAt: String?   // ISO-8601
    var lastArmedDeadline:   String?   // ISO-8601
}

// MARK: - HeartbeatScheduler

/// `DispatchSourceTimer`-based scheduler. Start with `start()`, stop with `stop()`.
///
/// Thread-safety: all mutable state is guarded by the `scheduler` serial
/// DispatchQueue. Public API (`start`, `stop`, `updateInterval`, `handleSleep`,
/// `handleWake`) is safe to call from any thread.
final class HeartbeatScheduler: @unchecked Sendable {

    // MARK: - Configuration

    struct Config {
        /// Minimum 5, maximum 1440 (clamped).
        var intervalMinutes: Int
        /// Two "HH:MM" strings or nil for no quiet hours.
        var quietHoursWindow: [String]?
        /// Whether heartbeat is enabled at all.
        var enabled: Bool

        static let defaultConfig = Config(intervalMinutes: 30, quietHoursWindow: nil, enabled: false)
    }

    // MARK: - Tick wall-clock ceiling
    // 5 tasks × 60s per task = 300s tick ceiling + 30s RPC buffer = 330s.
    static let tickWallClockCeiling: TimeInterval = 300
    static let rpcTimeout: TimeInterval = tickWallClockCeiling + 30   // 330s

    // MARK: - Dependencies

    private let rpcClient: RPCClient
    private let eventLog: EventLog
    private let log = EchoLogger.heartbeat

    // MARK: - Mutable state (all guarded by `schedulerQueue`)

    private let schedulerQueue = DispatchQueue(
        label: "app.echo.heartbeat",
        qos: .utility
    )

    private var timer: DispatchSourceTimer?
    private var config: Config = .defaultConfig

    /// False between willSleepNotification and didWakeNotification.
    private var machineAwake: Bool = true
    /// Set when a tick RPC is in-flight; cleared on response (or watchdog timeout).
    private var isTickRunning: Bool = false
    /// Watchdog Task that clears `isTickRunning` after the tick ceiling.
    private var watchdogTask: Task<Void, Never>?
    /// Wall-clock when the machine went to sleep (for gap logging).
    private var sleepStartedAt: Date?
    /// True after `start()`, false after `stop()`.
    private var running: Bool = false

    // MARK: - Init

    init(rpcClient: RPCClient, eventLog: EventLog) {
        self.rpcClient = rpcClient
        self.eventLog  = eventLog
    }

    // MARK: - Lifecycle

    /// Start the scheduler with the given config. No-op if `config.enabled == false`.
    func start(with cfg: Config) {
        let clamped = clampConfig(cfg)
        schedulerQueue.async { [weak self] in
            guard let self else { return }
            self.config  = clamped
            self.running = true
            if clamped.enabled {
                self.armTimer(from: Date())
            } else {
                self.log.info("HeartbeatScheduler: start() called but enabled=false - timer not armed")
            }
        }
        observeSleepWake()
        log.info("HeartbeatScheduler: start() called intervalMinutes=\(clamped.intervalMinutes) enabled=\(clamped.enabled)")
    }

    /// Stop the scheduler; cancel any in-flight watchdog.
    func stop() {
        schedulerQueue.async { [weak self] in
            guard let self else { return }
            self.running = false
            self.cancelTimer()
            self.log.info("HeartbeatScheduler: stopped")
        }
        watchdogTask?.cancel()
        watchdogTask = nil
        removeWorkspaceObservers()
    }

    /// Update the interval or quiet-hours window (e.g. after heartbeat.md reload).
    /// Re-arms the timer from `now` if enabled and running.
    func updateInterval(_ intervalMinutes: Int, quietHoursWindow: [String]? = nil) {
        schedulerQueue.async { [weak self] in
            guard let self else { return }
            let newInterval = max(5, min(1440, intervalMinutes))
            self.config.intervalMinutes  = newInterval
            self.config.quietHoursWindow = quietHoursWindow
            if self.running && self.config.enabled {
                self.cancelTimer()
                self.armTimer(from: Date())
                self.log.info("HeartbeatScheduler: re-armed after interval update intervalMinutes=\(newInterval)")
            }
        }
    }

    /// Update the enabled flag. Arms or disarms the timer accordingly.
    func setEnabled(_ enabled: Bool) {
        schedulerQueue.async { [weak self] in
            guard let self else { return }
            self.config.enabled = enabled
            if self.running {
                if enabled {
                    self.armTimer(from: Date())
                } else {
                    self.cancelTimer()
                    self.log.info("HeartbeatScheduler: disabled - timer cancelled")
                }
            }
        }
    }

    // MARK: - Sleep / Wake

    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver:  NSObjectProtocol?

    private func observeSleepWake() {
        let nc = NSWorkspace.shared.notificationCenter
        sleepObserver = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleSleep()
        }
        wakeObserver = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleWake()
        }
    }

    private func removeWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        if let obs = sleepObserver { nc.removeObserver(obs); sleepObserver = nil }
        if let obs = wakeObserver  { nc.removeObserver(obs); wakeObserver  = nil }
    }

    /// Called on `willSleepNotification`. Cancels the one-shot timer to prevent
    /// it from firing immediately on wake (the key no-replay mechanism).
    func handleSleep() {
        schedulerQueue.async { [weak self] in
            guard let self else { return }
            self.machineAwake   = false
            self.sleepStartedAt = Date()
            // Explicitly cancel the pending one-shot. A suspended DispatchSourceTimer
            // can fire immediately on resume; cancelling avoids that replay.
            self.cancelTimer()
            self.log.info("HeartbeatScheduler: machine going to sleep - timer cancelled")
        }
    }

    /// Called on `didWakeNotification`. Re-arms from `now`; logs the sleep gap.
    func handleWake() {
        schedulerQueue.async { [weak self] in
            guard let self else { return }
            let wakeTime = Date()
            self.machineAwake = true

            // Log the gap; no replay.
            if let slept = self.sleepStartedAt {
                let duration = wakeTime.timeIntervalSince(slept)
                let missed   = Int(duration / Double(self.config.intervalMinutes * 60))
                self.log.info("HeartbeatScheduler: wake after \(Int(duration))s asleep; ~\(missed) tick(s) skipped (no replay)")
                Task { [weak self] in
                    guard let self else { return }
                    await self.writeGapRow(sleepStart: slept, wakeTime: wakeTime, missedCount: missed)
                }
            }
            self.sleepStartedAt = nil

            // Re-arm from now if enabled.
            if self.running && self.config.enabled {
                self.armTimer(from: wakeTime)
            }
        }
    }

    // MARK: - Timer management (called on schedulerQueue)

    private func armTimer(from now: Date) {
        cancelTimer()

        let nextFire = QuietHours.nextFireDate(
            from: now,
            intervalMinutes: config.intervalMinutes,
            window: config.quietHoursWindow
        )
        let delay = max(nextFire.timeIntervalSinceNow, 1)
        let leeway = TimeInterval(max(1, min(config.intervalMinutes * 6, 60)))  // min(interval/10, 60)s

        let t = DispatchSource.makeTimerSource(queue: schedulerQueue)
        t.schedule(
            deadline: .now() + delay,
            repeating: .never,
            leeway: .seconds(Int(leeway))
        )
        t.setEventHandler { [weak self] in
            self?.timerFired()
        }
        t.resume()
        timer = t

        let fireDate = now.addingTimeInterval(delay)
        persistState { state in
            state.lastArmedDeadline = ISO8601DateFormatter().string(from: fireDate)
        }
        log.info("HeartbeatScheduler: armed for \(Int(delay))s (next fire ~\(ISO8601DateFormatter().string(from: fireDate)))")
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
    }

    // MARK: - Tick dispatch (called on schedulerQueue)

    private func timerFired() {
        let now = Date()

        // Eligibility check.
        guard config.enabled else {
            log.info("HeartbeatScheduler: fire skipped - enabled=false")
            armTimer(from: now)
            return
        }
        guard machineAwake else {
            log.info("HeartbeatScheduler: fire skipped - machineAwake=false")
            armTimer(from: now)
            return
        }
        guard !QuietHours.isQuietNow(now, window: config.quietHoursWindow) else {
            log.info("HeartbeatScheduler: fire skipped - inside quiet hours")
            armTimer(from: now)
            return
        }
        guard !isTickRunning else {
            log.info("HeartbeatScheduler: fire skipped - previous tick still running")
            armTimer(from: now)
            return
        }

        // Mark tick as running and re-arm immediately (for next interval after this tick).
        isTickRunning = true
        armTimer(from: now)

        let tickTs = ISO8601DateFormatter().string(from: now)
        log.info("HeartbeatScheduler: firing tick ts=\(tickTs)")
        persistState { state in
            state.lastTickStartedAt = tickTs
        }

        // Start watchdog that clears `isTickRunning` if the RPC never returns.
        let ceiling = Self.rpcTimeout + 5   // extra buffer beyond the RPC timeout
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(ceiling * 1_000_000_000))
            } catch {
                return   // Task was cancelled; tick completed normally.
            }
            // Watchdog fired: RPC never returned within the ceiling.
            self.schedulerQueue.async { [weak self] in
                guard let self else { return }
                if self.isTickRunning {
                    self.isTickRunning = false
                    self.log.warning("HeartbeatScheduler: [watchdog] isTickRunning cleared after \(Int(ceiling))s - RPC may have hung")
                }
            }
        }

        // Dispatch the tick RPC off the schedulerQueue so it doesn't block.
        Task { [weak self] in
            guard let self else { return }
            await self.runTick(timestamp: tickTs)
        }
    }

    // MARK: - RPC call (off schedulerQueue)

    private func runTick(timestamp: String) async {
        defer {
            schedulerQueue.async { [weak self] in
                guard let self else { return }
                self.isTickRunning = false
                self.watchdogTask?.cancel()
                self.watchdogTask = nil
                self.log.info("HeartbeatScheduler: tick completed ts=\(timestamp)")
                // persistState writes to disk; dispatch on schedulerQueue so it
                // runs in the correct serial-queue context (not in the Task context
                // from which runTick is called).
                self.persistState { state in
                    state.lastTickCompletedAt = ISO8601DateFormatter().string(from: Date())
                }
            }
        }

        do {
            // Block until the whole tick completes; timeout = tickWallClockCeiling + 30s.
            let _: RunHeartbeatTickResult = try await withTimeout(seconds: Self.rpcTimeout) {
                try await self.rpcClient.call(
                    "run_heartbeat_tick",
                    params: RunHeartbeatTickParams(timestamp: timestamp)
                )
            }
            log.info("HeartbeatScheduler: run_heartbeat_tick RPC ok ts=\(timestamp)")
        } catch {
            log.error("HeartbeatScheduler: run_heartbeat_tick failed ts=\(timestamp) error=\(error)")
        }
    }

    // MARK: - Gap row (events.db)

    private func writeGapRow(sleepStart: Date, wakeTime: Date, missedCount: Int) async {
        let iso = ISO8601DateFormatter()
        let wakeStr  = iso.string(from: wakeTime)
        let duration = Int(wakeTime.timeIntervalSince(sleepStart))
        let row = EventRow(
            turnId:     "heartbeat-\(wakeStr)-gap",
            tool:       "heartbeat.gap",
            argsSummary: "asleep=\(duration)s; missed\u{2248}\(missedCount)",
            resultSummary: nil,
            userConfirmed: nil,
            outcome:    "success",
            reason:     nil
        )
        do {
            _ = try await eventLog.append(event: row)
        } catch {
            log.error("HeartbeatScheduler: failed to write gap row: \(error)")
        }
    }

    // MARK: - heartbeat-state.json persistence

    private let stateURL: URL = EchoAppPaths.configURL
        .appendingPathComponent("heartbeat-state.json")

    private func persistState(_ mutate: (inout HeartbeatStateJSON) -> Void) {
        var state = readState()
        mutate(&state)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    private func readState() -> HeartbeatStateJSON {
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(HeartbeatStateJSON.self, from: data)
        else { return HeartbeatStateJSON() }
        return state
    }

    // MARK: - Config clamping

    private func clampConfig(_ cfg: Config) -> Config {
        var c = cfg
        c.intervalMinutes = max(5, min(1440, cfg.intervalMinutes))
        return c
    }
}

// MARK: - Logger extension

extension EchoLogger {
    static let heartbeat = EchoLogger(subsystem: "com.echo.heartbeat", category: "Heartbeat")
}

// MARK: - Timeout helper

private struct HeartbeatTimeoutError: Error {}

/// Run `work` and throw `HeartbeatTimeoutError` if it exceeds `seconds`.
/// Uses structured concurrency; cancels the losing task automatically.
private func withTimeout<T: Sendable>(seconds: TimeInterval, work: @escaping @Sendable () async throws -> T) async throws -> T {
    return try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await work() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw HeartbeatTimeoutError()
        }
        defer { group.cancelAll() }
        let result = try await group.next()!
        return result
    }
}
