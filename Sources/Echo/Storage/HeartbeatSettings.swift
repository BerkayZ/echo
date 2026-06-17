/// Storage/HeartbeatSettings.swift
/// Persistence layer for heartbeat Settings UI knobs.
///
/// ## Settings split
///
/// | Knob                             | Written by UI to              |
/// |----------------------------------|-------------------------------|
/// | enabled                          | heartbeat.md frontmatter*     |
/// | interval_minutes                 | heartbeat.md frontmatter*     |
/// | quiet_hours                      | heartbeat.md frontmatter*     |
/// | per-section enable toggles       | heartbeat-sections.json       |
/// | notificationUrgencyThreshold     | settings.json                 |
/// | notificationsPerTick             | settings.json                 |
/// | tickSpendCapTokens               | settings.json                 |
///
/// * enabled/interval/quiet_hours are written to settings.json by this actor
///   AND the ViewModel calls reload_heartbeat so the Python brain repopulates
///   heartbeat.md. The Swift scheduler reads these keys from settings.json on
///   startup (AppDelegate.loadHeartbeatConfig) and is updated in-process by
///   HeartbeatScheduler.setEnabled / updateInterval.
///
/// ## heartbeat-sections.json
///
/// Lives at `config/heartbeat-sections.json`.
/// Format: { "<section_heading>": <bool> }
/// Swift-owned. Python reads it when flattening task sections per-tick.
/// A heading present in heartbeat.md but absent from the sidecar defaults to
/// enabled; the sidecar only records explicit disable decisions.
///
/// ## Thread safety
///
/// HeartbeatSettings is an actor. All reads and writes are async and serialize
/// naturally. The view model calls these methods from @MainActor tasks.

import Foundation

// MARK: - HeartbeatUrgencyThreshold

/// Maps to the `notificationUrgencyThreshold` setting key.
/// Only outputs at or above this level surface as notifications; below → log only.
/// Default: .high (most conservative; user opts in to lower thresholds).
enum HeartbeatUrgencyThreshold: String, CaseIterable, Codable, Sendable {
    case low    = "low"
    case normal = "normal"
    case high   = "high"

    var displayName: String {
        switch self {
        case .low:    return "Low"
        case .normal: return "Normal"
        case .high:   return "High (default)"
        }
    }
}

// MARK: - HeartbeatSettingsSnapshot

/// Value-type snapshot of all settings-owned heartbeat knobs.
/// Used to hand a consistent read to the ViewModel without repeated actor hops.
struct HeartbeatSettingsSnapshot: Sendable {
    var enabled: Bool
    var intervalMinutes: Int
    var quietHoursWindow: [String]?
    var urgencyThreshold: HeartbeatUrgencyThreshold
    var notificationsPerTick: Int
    var tickSpendCapTokens: Int

    /// Conservative defaults.
    ///   enabled=false               - user opts in; heartbeat is autonomous.
    ///   interval=30 min             - default heartbeat.md frontmatter.
    ///   quiet_hours=["22:00","08:00"] - default heartbeat.md frontmatter.
    ///   urgency=high                - most conservative; below-high outputs go to log only.
    ///   notificationsPerTick=1      - default 1, max 2.
    ///   tickSpendCapTokens=15000    - approx. cost of 3 small Sonnet calls.
    static let defaults = HeartbeatSettingsSnapshot(
        enabled: false,
        intervalMinutes: 30,
        quietHoursWindow: ["22:00", "08:00"],
        urgencyThreshold: .high,
        notificationsPerTick: 1,
        tickSpendCapTokens: 15_000
    )
}

// MARK: - HeartbeatSettings

actor HeartbeatSettings {

    // MARK: - Paths

    private let settingsURL: URL
    private let sectionsURL: URL

    // MARK: - Init

    init(
        settingsURL: URL = EchoAppPaths.settingsURL,
        sectionsURL: URL = EchoAppPaths.configURL.appendingPathComponent("heartbeat-sections.json")
    ) {
        self.settingsURL = settingsURL
        self.sectionsURL = sectionsURL
    }

    // MARK: - Read

    /// Load a snapshot of all heartbeat-relevant knobs from settings.json.
    /// Falls back to `HeartbeatSettingsSnapshot.defaults` on any error.
    func loadSnapshot() -> HeartbeatSettingsSnapshot {
        guard let data = try? Data(contentsOf: settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return .defaults
        }

        let enabled = json["heartbeat_enabled"] as? Bool ?? false
        let interval = clampInterval(json["heartbeat_interval_minutes"] as? Int ?? 30)
        let quietHours = json["heartbeat_quiet_hours"] as? [String]

        let urgencyRaw = json["heartbeat_urgency_threshold"] as? String ?? "high"
        let urgency = HeartbeatUrgencyThreshold(rawValue: urgencyRaw) ?? .high

        let notifPerTick = clampNotificationsPerTick(json["heartbeat_notifications_per_tick"] as? Int ?? 1)
        let spendCap = max(1000, json["heartbeat_tick_spend_cap_tokens"] as? Int ?? 15_000)

        return HeartbeatSettingsSnapshot(
            enabled: enabled,
            intervalMinutes: interval,
            quietHoursWindow: quietHours,
            urgencyThreshold: urgency,
            notificationsPerTick: notifPerTick,
            tickSpendCapTokens: spendCap
        )
    }

    /// Load the per-section enable map from heartbeat-sections.json.
    /// Returns an empty dictionary if the file does not exist.
    func loadSectionEnables() -> [String: Bool] {
        guard let data = try? Data(contentsOf: sectionsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Bool]
        else { return [:] }
        return json
    }

    // MARK: - Write (individual knob setters, atomic merge into settings.json)

    func setEnabled(_ value: Bool) throws {
        try mergeSettings(["heartbeat_enabled": value])
    }

    func setIntervalMinutes(_ value: Int) throws {
        try mergeSettings(["heartbeat_interval_minutes": clampInterval(value)])
    }

    func setQuietHours(_ window: [String]?) throws {
        var update: [String: Any] = [:]
        if let window {
            update["heartbeat_quiet_hours"] = window
        } else {
            // Write null explicitly so the brain sees "no quiet hours".
            update["heartbeat_quiet_hours"] = NSNull()
        }
        try mergeSettings(update)
    }

    func setUrgencyThreshold(_ value: HeartbeatUrgencyThreshold) throws {
        try mergeSettings(["heartbeat_urgency_threshold": value.rawValue])
    }

    func setNotificationsPerTick(_ value: Int) throws {
        try mergeSettings(["heartbeat_notifications_per_tick": clampNotificationsPerTick(value)])
    }

    func setTickSpendCapTokens(_ value: Int) throws {
        try mergeSettings(["heartbeat_tick_spend_cap_tokens": max(1000, value)])
    }

    /// Persist the per-section enable map to heartbeat-sections.json.
    func saveSectionEnables(_ enables: [String: Bool]) throws {
        let data = try JSONSerialization.data(withJSONObject: enables, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: sectionsURL, options: .atomic)
    }

    // MARK: - Private helpers

    /// Read-modify-write settings.json, merging `update` into the existing dictionary.
    /// Creates the file if absent. Writes atomically.
    private func mergeSettings(_ update: [String: Any]) throws {
        var existing: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            existing = json
        }
        for (key, value) in update {
            existing[key] = value
        }
        let data = try JSONSerialization.data(withJSONObject: existing, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: settingsURL, options: .atomic)
    }

    private func clampInterval(_ v: Int) -> Int {
        max(5, min(1440, v))
    }

    private func clampNotificationsPerTick(_ v: Int) -> Int {
        max(1, min(2, v))
    }
}
