/// Brain/HeartbeatConfigRPC.swift
/// Swift typed wrappers for heartbeat-related RPC methods.
///
/// ## RPC inventory
///
/// `get_heartbeat_config`
///   Returns the parsed heartbeat document: enabled, interval_minutes, quiet_hours,
///   tasks (per-section enable state from the sidecar), and the Settings knobs.
///   If the Python handler is absent (-32601) the ViewModel degrades gracefully
///   (shows the "heartbeat.md not yet loaded" placeholder state).
///
/// `reload_heartbeat`
///   Swift calls this after Settings writes frontmatter changes (interval/quiet hours)
///   to heartbeat.md, so the Python side reloads and re-arms the timer.
///   Returns {enabled, interval_minutes, ok}. Swift uses the returned interval
///   to re-arm its own DispatchSourceTimer via HeartbeatScheduler.updateInterval.
///
/// `set_heartbeat_config`
///   Pushes the brain-relevant config knobs (section enable map, urgency threshold,
///   spend cap, notifications per tick) so the executor reads them per-tick.
///   These are distinct from the timer knobs (enabled/interval/quiet_hours) which
///   are authored in heartbeat.md and applied by the Swift scheduler.
///   Returns {ok}.
///
/// ## Python handler dependency note
///
/// `get_heartbeat_config` and `set_heartbeat_config` require Python-side handlers.
/// Until they are present, all callers catch RPCError.methodNotFound (-32601) and degrade:
///   - get_heartbeat_config missing: HeartbeatViewModel shows empty task list +
///     "heartbeat.md not yet loaded" banner.
///   - set_heartbeat_config missing: settings are still persisted to settings.json
///     and heartbeat-sections.json; the brain reads them per-tick on next reload.
///
/// `reload_heartbeat` should already be present in the Python brain.
/// If absent, the ViewModel logs the miss but does not error the user;
/// the FSEvents watcher covers the same reload path.

import Foundation

// MARK: - get_heartbeat_config

/// Request: empty (Python returns the full parsed state from heartbeat.md +
/// heartbeat-sections.json + settings.json).
struct GetHeartbeatConfigParams: Codable, Sendable {}

/// One task section entry from heartbeat.md (parsed by Python).
struct HeartbeatTaskEntry: Codable, Sendable, Identifiable {
    /// The raw `## ` heading text, e.g. "Every tick", "Hourly (when minute=0)".
    let heading: String
    /// Whether this section is currently enabled (from heartbeat-sections.json sidecar).
    let enabled: Bool

    /// Identifiable conformance: use heading as stable ID.
    var id: String { heading }
}

/// Full heartbeat configuration as seen by the Python brain.
struct GetHeartbeatConfigResult: Codable, Sendable {
    /// Mirror of heartbeat.md frontmatter `enabled`.
    let enabled: Bool
    /// Mirror of heartbeat.md frontmatter `interval_minutes` (clamped [5,1440]).
    let interval_minutes: Int
    /// Mirror of heartbeat.md frontmatter `quiet_hours` ([HH:MM, HH:MM] or nil).
    let quiet_hours: [String]?
    /// All `## ` task sections found in heartbeat.md, with their sidecar enable state.
    let tasks: [HeartbeatTaskEntry]
    /// Whether heartbeat.md was successfully parsed (false → last-known-good / disabled).
    let ok: Bool
    /// Optional short description of a parse error (present when ok=false).
    let error: String?
}

// MARK: - reload_heartbeat

struct ReloadHeartbeatParams: Codable, Sendable {}

struct ReloadHeartbeatResult: Codable, Sendable {
    /// Effective `enabled` after reload (may differ if parse failed → last-known-good).
    let enabled: Bool
    /// Effective `interval_minutes` after reload.
    let interval_minutes: Int
    /// true = parse succeeded; false = last-known-good retained.
    let ok: Bool
}

// MARK: - set_heartbeat_config

/// Pushes the brain-relevant heartbeat knobs from Settings to the Python executor.
/// These values are read by the executor per-tick (from settings.json +
/// heartbeat-sections.json which Python can also read directly, so this RPC is
/// belt-and-suspenders: it ensures the in-memory executor state is fresh without
/// waiting for a full `reload_heartbeat`).
struct SetHeartbeatConfigParams: Codable, Sendable {
    /// Per-section enable map: { heading: Bool }.
    let section_enables: [String: Bool]
    /// Notification urgency threshold ("low" | "normal" | "high").
    let notification_urgency_threshold: String
    /// Maximum notifications to post per tick (1 or 2).
    let notifications_per_tick: Int
    /// Per-tick token spend cap.
    let tick_spend_cap_tokens: Int
}

struct SetHeartbeatConfigResult: Codable, Sendable {
    let ok: Bool
}
