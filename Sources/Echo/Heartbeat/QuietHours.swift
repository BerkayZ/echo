/// Heartbeat/QuietHours.swift
/// Quiet hours check and Focus-mode suppression for the heartbeat scheduler.
///
/// QuietHours: pure, stateless, unit-testable.
/// FocusMode:  best-effort DND detection.
///
/// ## Quiet hours semantics
///
/// Given a [startStr, endStr] pair of "HH:MM" 24-hour strings:
///   - Non-wrap (start <= end, e.g. 09:00-17:00): in-window iff start <= now < end.
///   - Overnight wrap (start > end, e.g. 22:00-08:00): in-window iff now >= start OR now < end.
///   - Equal (start == end): treat as NO quiet window (degenerate case); WARNING logged.
///   - nil: always false (no quiet hours configured).
///
/// ## Focus / DND approach
///
/// macOS Sonoma 14 does NOT expose a public, reliable, synchronous Focus-state API.
/// Available signals evaluated:
///   1. `UNUserNotificationCenter.getNotificationSettings` - returns app authorisation,
///      NOT the current Focus state. Not usable.
///   2. Private plists under ~/Library/DoNotDisturb/ - format changed across point
///      releases, sandbox/FDA-gated, brittle. NOT used.
///   3. NSWorkspace / public Focus query - no such API exists in the public SDK.
///   4. Post the notification and let macOS Focus filtering decide - always available,
///      always correct with respect to the user's personal Focus settings.
///
/// DECISION: Echo does NOT attempt to detect Focus authoritatively.
/// - The tick itself ALWAYS runs regardless of Focus (Focus is not in the eligibility
///   predicate as defined in heartbeat.md).
/// - Notifications are posted to UNUserNotificationCenter and macOS Focus filtering
///   applies automatically. The user's Focus allow/deny list for Echo is honoured by
///   the OS, not second-guessed by Echo.
///
/// DOCUMENTED LIMITATION: Echo cannot guarantee zero notification surface during a
/// Focus mode via its own logic. The OS Focus filter is the authoritative layer.
/// Suppressed notifications become heartbeat-log.md entries when the Python executor
/// receives `posted: false` in the ui.notification result.

import Foundation
import UserNotifications
import os

// MARK: - QuietHours

/// Pure value type; no I/O. Inject `Date()` in callers for testability.
enum QuietHours {

    /// Parse "H:MM" or "HH:MM" (24-hour) to minutes-of-day (0-1439).
    ///
    /// Accepts 1- or 2-digit hours to match Python regex behaviour where "9:00"
    /// is a valid quiet-hours value. Minutes must always be 2 digits.
    /// Range-validated: hours 0-23, minutes 0-59.
    /// Returns nil for any other format.
    static func parseTime(_ s: String) -> Int? {
        let parts = s.split(separator: ":").map { String($0) }
        guard parts.count == 2,
              (parts[0].count == 1 || parts[0].count == 2),
              parts[1].count == 2,
              let h = Int(parts[0]), let m = Int(parts[1]),
              h >= 0, h <= 23, m >= 0, m <= 59 else { return nil }
        return h * 60 + m
    }

    /// Returns true if `date` falls inside the quiet window.
    ///
    /// - Parameters:
    ///   - date:     the moment to test (typically `Date()`).
    ///   - window:   exactly two "HH:MM" strings [start, end], or nil for no quiet hours.
    /// - Returns: false when window is nil, malformed, or degenerate (start == end).
    static func isQuietNow(_ date: Date, window: [String]?) -> Bool {
        guard let window, window.count == 2 else { return false }
        guard let startMin = parseTime(window[0]),
              let endMin   = parseTime(window[1]) else {
            // Malformed: treat as no quiet hours.
            EchoLogger.heartbeat.warning("QuietHours: malformed window \(window) - treating as no quiet hours")
            return false
        }

        if startMin == endMin {
            // Degenerate: zero-length or full-day window; treat as no quiet hours.
            EchoLogger.heartbeat.warning("QuietHours: degenerate window (start == end = \(startMin)) - treating as no quiet hours")
            return false
        }

        let calendar = Calendar.current
        let components = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour   = components.hour,
              let minute = components.minute else { return false }
        let nowMin = hour * 60 + minute

        if startMin < endMin {
            // Non-wrap: 09:00-17:00
            return nowMin >= startMin && nowMin < endMin
        } else {
            // Overnight wrap: 22:00-08:00, in-window if now >= 22:00 OR now < 08:00
            return nowMin >= startMin || nowMin < endMin
        }
    }

    /// Returns the next eligible fire time, advancing past the quiet window if needed.
    ///
    /// If `candidate` falls inside quiet hours, advance to the quiet-hours
    /// end boundary so the first post-quiet tick fires promptly.
    static func nextFireDate(
        from now: Date,
        intervalMinutes: Int,
        window: [String]?
    ) -> Date {
        var candidate = now.addingTimeInterval(TimeInterval(intervalMinutes * 60))
        // If inside quiet hours, jump to the end-of-window boundary.
        if isQuietNow(candidate, window: window), let window, window.count == 2 {
            guard let endMin = parseTime(window[1]) else { return candidate }
            let calendar = Calendar.current
            var comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: candidate)
            // Set time to endMin on the same or next calendar day.
            let endHour = endMin / 60
            let endMinute = endMin % 60
            comps.hour   = endHour
            comps.minute = endMinute
            comps.second = 0
            if let proposed = calendar.date(from: comps) {
                // If the quiet-window end already passed on this day, add one day.
                candidate = proposed > candidate ? proposed : proposed.addingTimeInterval(86400)
            }
        }
        return candidate
    }
}

// MARK: - FocusMode

/// Best-effort Focus / DND detection.
///
/// On Sonoma 14 there is no reliable, public, synchronous Focus-state API.
/// The practical strategy is to POST the notification and let macOS Focus
/// filtering handle suppression. This enum exists so callers have a hook
/// to call and so the approach is clearly documented and auditable.
enum FocusMode {

    /// Returns true if a best-effort signal indicates DND/Focus is active.
    ///
    /// Current implementation: always returns false (no reliable public API on
    /// Sonoma 14). macOS Focus filtering is relied upon at the notification-post
    /// level instead.
    ///
    /// Future improvement: if a reliable signal is identified, implement it here.
    /// The `ui.notification` result's `suppressed_reason` field is the feedback
    /// channel from the OS back to the Python executor.
    static func bestEffortDNDActive() -> Bool {
        // No reliable Sonoma 14 public API. Post-and-let-macOS-filter is
        // the authoritative mechanism. Returns false so ticks always run.
        return false
    }
}
