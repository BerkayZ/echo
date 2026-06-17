/// UI/Settings/HeartbeatViewModel.swift
/// ViewModel for the Heartbeat Settings pane.
///
/// Holds all mutable state for the Heartbeat pane and bridges between:
/// - HeartbeatSettings (actor) - persistence to settings.json + heartbeat-sections.json
/// - HeartbeatScheduler - live timer control (start/stop/updateInterval)
/// - RPCClient - get_heartbeat_config / set_heartbeat_config / reload_heartbeat RPCs
/// - UserNotifications - notification permission nudge
///
/// Settings split:
///   Timer knobs (enabled, intervalMinutes, quietHoursWindow):
///     Persisted to settings.json. HeartbeatScheduler is driven directly in-process.
///     reload_heartbeat RPC is also called so the Python brain learns the new values.
///   Brain config knobs (sectionEnables, urgencyThreshold, notificationsPerTick, tickSpendCapTokens):
///     Persisted to settings.json / heartbeat-sections.json via HeartbeatSettings.
///     Pushed to the brain via set_heartbeat_config RPC for in-memory freshness.
///
/// RPC graceful degrade:
///   If get_heartbeat_config / set_heartbeat_config are not yet on the Python side
///   (RPCError -32601 method-not-found), the VM:
/// - Shows a "heartbeat.md not yet loaded" state for the task list.
/// - Still persists local knobs to disk (brain reads them per-tick).
/// - Does NOT surface an error to the user for the task-list absence.

import Foundation
import SwiftUI
import UserNotifications

// MARK: - HeartbeatTask (view model representation of a task section)

struct HeartbeatTask: Identifiable, Sendable {
    /// The raw `## ` heading text - used as the sidecar key.
    let heading: String
    /// Current enable state (from sidecar or default true).
    var isEnabled: Bool

    var id: String { heading }

    /// Human-readable label: strip timing parenthetical for display
    /// (e.g. "Hourly (when minute=0)" → "Hourly").
    var displayName: String {
        if let parenIdx = heading.firstIndex(of: "(") {
            return String(heading[heading.startIndex..<parenIdx]).trimmingCharacters(in: .whitespaces)
        }
        return heading
    }
}

// MARK: - NotificationPermissionStatus

enum NotificationPermissionStatus: Sendable {
    case unknown
    case granted
    case denied
    case notDetermined
}

// MARK: - HeartbeatViewModel

@MainActor
final class HeartbeatViewModel: ObservableObject {

    // MARK: - Published state

    /// Master enable/disable toggle. Default OFF - user must consciously opt in.
    @Published var enabled: Bool = false

    /// Interval in minutes. Clamped [5,1440].
    @Published var intervalMinutes: Int = 30

    /// Quiet hours start time ("HH:MM") or nil for no quiet hours.
    @Published var quietStart: String? = "22:00"

    /// Quiet hours end time ("HH:MM") or nil for no quiet hours.
    @Published var quietEnd: String? = "08:00"

    /// Whether quiet hours are enabled (drives quietStart/quietEnd visibility).
    @Published var quietHoursEnabled: Bool = true

    /// Per-section task toggles (loaded from get_heartbeat_config or sidecar).
    @Published var tasks: [HeartbeatTask] = []

    /// Notification urgency threshold. Default .high (most conservative).
    @Published var urgencyThreshold: HeartbeatUrgencyThreshold = .high

    /// Max notifications per tick (1 or 2). Default 1.
    @Published var notificationsPerTick: Int = 1

    /// Per-tick token spend cap. Default 15,000 (~3 small Sonnet calls).
    @Published var tickSpendCapTokens: Int = 15_000

    /// True while loading config from RPC / disk.
    @Published var isLoading: Bool = false

    /// Non-nil when a user-visible error has occurred.
    @Published var errorMessage: String? = nil

    /// True when the task list is unavailable (Python handler not yet present).
    @Published var tasksUnavailable: Bool = false

    /// UserNotifications authorization status - for the permission nudge.
    @Published var notificationPermissionStatus: NotificationPermissionStatus = .unknown

    // MARK: - Dependencies

    private let heartbeatSettings: HeartbeatSettings
    private let scheduler: HeartbeatScheduler
    private let rpcClient: RPCClient?

    // MARK: - Init

    init(
        heartbeatSettings: HeartbeatSettings,
        scheduler: HeartbeatScheduler,
        rpcClient: RPCClient?
    ) {
        self.heartbeatSettings = heartbeatSettings
        self.scheduler = scheduler
        self.rpcClient = rpcClient
    }

    // MARK: - Load

    /// Populate view state from settings.json (fast, synchronous) and then from
    /// the get_heartbeat_config RPC (async, for the task list).
    ///
    /// Should be called from `.task {}` on the pane's appearance.
    func load() async {
        isLoading = true
        errorMessage = nil

        // 1. Load local knobs from settings.json (fast path - no RPC).
        await loadFromSettings()

        // 2. Load task list from RPC (may fail gracefully).
        await loadTasksFromRPC()

        // 3. Check notification permission status.
        await refreshNotificationPermission()

        isLoading = false
    }

    // MARK: - Setters (each persist + drive live state)

    /// Toggle the master enable switch.
    /// Persists to settings.json and drives HeartbeatScheduler.setEnabled.
    func setEnabled(_ value: Bool) {
        enabled = value
        scheduler.setEnabled(value)
        persistAsync { try await $0.setEnabled(value) }
        // Also push to brain via reload_heartbeat so Python learns the new value.
        Task { await self.callReloadHeartbeat() }
    }

    /// Change the interval.
    /// Persists to settings.json and re-arms the scheduler.
    func setIntervalMinutes(_ value: Int) {
        let clamped = max(5, min(1440, value))
        intervalMinutes = clamped
        scheduler.updateInterval(clamped, quietHoursWindow: currentQuietWindow())
        persistAsync { try await $0.setIntervalMinutes(clamped) }
        Task { await self.callReloadHeartbeat() }
    }

    /// Update quiet hours (called when either picker changes or the toggle changes).
    func setQuietHours(enabled: Bool, start: String?, end: String?) {
        quietHoursEnabled = enabled
        quietStart = start
        quietEnd = end
        let window = effectiveQuietWindow(enabled: enabled, start: start, end: end)
        scheduler.updateInterval(intervalMinutes, quietHoursWindow: window)
        persistAsync { try await $0.setQuietHours(window) }
        Task { await self.callReloadHeartbeat() }
    }

    /// Toggle a per-section task enable.
    func toggleTask(id: String) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[idx].isEnabled.toggle()
        saveSectionEnablesAndPushToBrain()
    }

    /// Change the notification urgency threshold.
    func setUrgencyThreshold(_ value: HeartbeatUrgencyThreshold) {
        urgencyThreshold = value
        persistAsync { try await $0.setUrgencyThreshold(value) }
        pushBrainConfig()
    }

    /// Change the notifications-per-tick cap (1 or 2).
    func setNotificationsPerTick(_ value: Int) {
        let clamped = max(1, min(2, value))
        notificationsPerTick = clamped
        persistAsync { try await $0.setNotificationsPerTick(clamped) }
        pushBrainConfig()
    }

    /// Change the per-tick token spend cap.
    func setTickSpendCapTokens(_ value: Int) {
        let clamped = max(1000, value)
        tickSpendCapTokens = clamped
        persistAsync { try await $0.setTickSpendCapTokens(clamped) }
        pushBrainConfig()
    }

    // MARK: - Notification permission nudge

    /// Request notification authorization.
    /// Called from the in-pane nudge button.
    func requestNotificationPermission() {
        Task {
            let center = UNUserNotificationCenter.current()
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
                await MainActor.run {
                    self.notificationPermissionStatus = granted ? .granted : .denied
                }
            } catch {
                await MainActor.run {
                    self.notificationPermissionStatus = .denied
                }
            }
        }
    }

    /// Open system notification settings for this app.
    func openNotificationSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Open file buttons

    func openHeartbeatMD() {
        NSWorkspace.shared.open(EchoAppPaths.heartbeatMDURL)
    }

    func openHeartbeatLogMD() {
        NSWorkspace.shared.open(EchoAppPaths.heartbeatLogURL)
    }

    // MARK: - Private: load helpers

    private func loadFromSettings() async {
        let snapshot = await heartbeatSettings.loadSnapshot()
        let sections = await heartbeatSettings.loadSectionEnables()

        enabled = snapshot.enabled
        intervalMinutes = snapshot.intervalMinutes

        if let window = snapshot.quietHoursWindow, window.count == 2 {
            quietHoursEnabled = true
            quietStart = window[0]
            quietEnd = window[1]
        } else {
            quietHoursEnabled = false
            quietStart = nil
            quietEnd = nil
        }

        urgencyThreshold = snapshot.urgencyThreshold
        notificationsPerTick = snapshot.notificationsPerTick
        tickSpendCapTokens = snapshot.tickSpendCapTokens

        // Apply saved section enables to the existing task list (if any).
        if !tasks.isEmpty {
            applyLocalSectionEnables(sections)
        }
        // Store sections for later merge when tasks arrive from RPC.
        _localSectionEnables = sections
    }

    /// Cached section enables loaded from disk - used to reconcile against the
    /// RPC-sourced task list.
    private var _localSectionEnables: [String: Bool] = [:]

    private func applyLocalSectionEnables(_ enables: [String: Bool]) {
        for idx in tasks.indices {
            if let override = enables[tasks[idx].heading] {
                tasks[idx].isEnabled = override
            }
        }
    }

    private func loadTasksFromRPC() async {
        guard let client = rpcClient else {
            tasksUnavailable = true
            return
        }
        do {
            let result: GetHeartbeatConfigResult = try await client.call(
                "get_heartbeat_config",
                params: GetHeartbeatConfigParams()
            )
            let loaded = result.tasks.map { entry in
                // Apply local sidecar override if present; otherwise use RPC value.
                let isEnabled = _localSectionEnables[entry.heading] ?? entry.enabled
                return HeartbeatTask(heading: entry.heading, isEnabled: isEnabled)
            }
            // If RPC returned 0 tasks but ok=true, show empty list (not unavailable).
            tasks = loaded
            tasksUnavailable = false
        } catch let rpcErr as RPCClientError {
            if case .remoteError(let code, _) = rpcErr, code == RPCError.methodNotFound {
                // Python handler not yet present - degrade gracefully.
                tasksUnavailable = true
            } else {
                // Other RPC errors - show unavailable, don't surface error text.
                tasksUnavailable = true
            }
        } catch {
            tasksUnavailable = true
        }
    }

    // MARK: - Private: RPC callers

    private func callReloadHeartbeat() async {
        guard let client = rpcClient else { return }
        do {
            let _: ReloadHeartbeatResult = try await client.call(
                "reload_heartbeat",
                params: ReloadHeartbeatParams()
            )
        } catch {
            // Non-fatal: the FSEvents watcher covers the same reload path.
            // Only log; do not set errorMessage (would confuse user on save).
        }
    }

    private func pushBrainConfig() {
        Task { await self.callSetHeartbeatConfig() }
    }

    private func callSetHeartbeatConfig() async {
        guard let client = rpcClient else { return }
        let sectionEnables = Dictionary(uniqueKeysWithValues: tasks.map { ($0.heading, $0.isEnabled) })
        let params = SetHeartbeatConfigParams(
            section_enables: sectionEnables,
            notification_urgency_threshold: urgencyThreshold.rawValue,
            notifications_per_tick: notificationsPerTick,
            tick_spend_cap_tokens: tickSpendCapTokens
        )
        do {
            let _: SetHeartbeatConfigResult = try await client.call(
                "set_heartbeat_config", params: params
            )
        } catch let rpcErr as RPCClientError {
            if case .remoteError(let code, _) = rpcErr, code == RPCError.methodNotFound {
                // Python handler not yet present - settings are on disk; brain reads them per-tick.
                return
            }
            // Other errors - non-fatal, settings persisted to disk.
        } catch {}
    }

    private func saveSectionEnablesAndPushToBrain() {
        let enables = Dictionary(uniqueKeysWithValues: tasks.map { ($0.heading, $0.isEnabled) })
        persistAsync { try await $0.saveSectionEnables(enables) }
        pushBrainConfig()
    }

    // MARK: - Private: persist helpers

    /// Fire-and-forget settings write. Errors are logged; non-fatal.
    private func persistAsync(_ write: @escaping @Sendable (HeartbeatSettings) async throws -> Void) {
        let settings = heartbeatSettings
        Task {
            do {
                try await write(settings)
            } catch {
                // Settings write failure is non-fatal for the live session;
                // the in-memory values are already applied.
                await MainActor.run {
                    // Surface only if there's no other error showing.
                    if self.errorMessage == nil {
                        self.errorMessage = "Settings could not be saved: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    // MARK: - Private: quiet window

    private func currentQuietWindow() -> [String]? {
        effectiveQuietWindow(enabled: quietHoursEnabled, start: quietStart, end: quietEnd)
    }

    private func effectiveQuietWindow(enabled: Bool, start: String?, end: String?) -> [String]? {
        guard enabled, let s = start, let e = end else { return nil }
        return [s, e]
    }

    // MARK: - Private: notification permission

    private func refreshNotificationPermission() async {
        // UNUserNotificationCenter.current() crashes in unit-test environments
        // (no bundle / no runloop). Guard against that with a check for the app
        // bundle identifier - tests typically run under the test harness bundle.
        guard Bundle.main.bundleIdentifier?.hasPrefix("com.echo") == true ||
              Bundle.main.bundleIdentifier?.contains("Echo") == true
        else {
            // Running under test harness - leave status as .unknown (no nudge shown).
            notificationPermissionStatus = .unknown
            return
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            notificationPermissionStatus = .granted
        case .denied:
            notificationPermissionStatus = .denied
        case .notDetermined:
            notificationPermissionStatus = .notDetermined
        @unknown default:
            notificationPermissionStatus = .unknown
        }
    }
}
