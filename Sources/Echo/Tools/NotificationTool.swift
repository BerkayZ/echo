/// Tools/NotificationTool.swift
/// `ui.notification` RPC handler.
///
/// ## Params  { title: String, body: String, urgency: "low"|"normal"|"high" }
/// ## Returns { posted: Bool, suppressed_reason?: String }
///
/// Urgency to UNNotificationInterruptionLevel mapping:
///   high   - .timeSensitive (requires the time-sensitive entitlement; falls back to .active)
///   normal - .active
///   low    - .passive
///
/// ## Focus / DND
/// Notifications are posted to UNUserNotificationCenter and macOS Focus/DND
/// filtering decides whether to surface them. This is the reliable baseline
/// (see QuietHours.swift / FocusMode for the documented limitation).
/// The `bestEffortDNDActive()` hook is called first; if it returns true the
/// notification is NOT posted and `suppressed_reason = "focus"` is returned
/// so the Python executor can write a `[would-notify]` heartbeat-log entry.
/// Currently `bestEffortDNDActive()` always returns false, so all
/// notifications reach the OS filter.
///
/// ## Per-tick notification cap
/// The Python executor enforces the primary per-tick cap (default 1, max 2).
/// Swift enforces a hard secondary cap: at most `hardCapPerWindow` notifications
/// within `capWindowSeconds`. This prevents a rogue caller from spamming
/// regardless of executor policy. Default: 2 notifications in 90 seconds.
///
/// ## Risk class
/// Write reversible: Allow by default; audited via EventLog.
///
/// ## ActionGate
/// ActionGate default policy for "ui.notification" is .allow (write-reversible).
/// In background presentation, ui.notification is executor-controlled
/// in heartbeat (NOT a model tool in heartbeat), so ActionGate background-block
/// does NOT apply to the executor's call. For foreground model tool-calls the
/// normal gate applies.

import Foundation
import UserNotifications
import os

// MARK: - NotificationToolError

enum NotificationToolError: Error {
    case permissionDenied
    case rateLimited
}

// MARK: - NotificationTool

final class NotificationTool: @unchecked Sendable {

    // MARK: - Configuration

    /// Hard secondary cap (Swift-enforced): max notifications per window.
    static let hardCapPerWindow: Int = 2
    /// Sliding window duration in seconds for the hard cap.
    static let capWindowSeconds: TimeInterval = 90

    // MARK: - State

    private var recentPostTimes: [Date] = []
    private let lock = NSLock()

    private let log = EchoLogger.tools

    // MARK: - Init

    init() {}

    // MARK: - RPC handler factory

    func makeHandler(actionGate: ActionGate, eventLog: EventLog) -> RPCRequestHandler {
        return { [weak self] params -> AnyCodable? in
            guard let self else { throw NotificationToolError.permissionDenied }
            return try await self.handle(params: params, actionGate: actionGate, eventLog: eventLog)
        }
    }

    // MARK: - Core handler

    private func handle(
        params: AnyCodable?,
        actionGate: ActionGate,
        eventLog: EventLog
    ) async throws -> AnyCodable? {
        // 1. Parse params.
        let (title, body, urgency) = try parseParams(params)

        // Extract turn_id so heartbeat notification posts are filterable
        // via `turn_id LIKE 'heartbeat-%'` in events.db.
        let turnId: String? = {
            guard let dict = params?.jsonCompatible as? [String: Any],
                  let t = dict["turn_id"] as? String, !t.isEmpty else { return nil }
            return t
        }()

        // 2. Focus/DND best-effort check.
        if FocusMode.bestEffortDNDActive() {
            log.info("NotificationTool: DND best-effort active - suppressing notification title=\(title)")
            let row = EventRow(
                turnId: turnId,
                tool: "ui.notification",
                argsSummary: "title=\(title.prefix(80)); urgency=\(urgency); suppressed=focus",
                resultSummary: nil,
                userConfirmed: 0,
                outcome: "blocked",
                reason: "focus_dnd_active"
            )
            _ = try? await eventLog.append(event: row)
            return AnyCodable(["posted": false, "suppressed_reason": "focus"] as [String: Any])
        }

        // 3. Hard per-window cap (Swift secondary enforcement).
        let capped = lock.withLock { () -> Bool in
            let now = Date()
            recentPostTimes = recentPostTimes.filter { now.timeIntervalSince($0) < Self.capWindowSeconds }
            if recentPostTimes.count >= Self.hardCapPerWindow {
                return true
            }
            recentPostTimes.append(now)
            return false
        }
        if capped {
            log.warning("NotificationTool: hard cap reached (\(Self.hardCapPerWindow)/\(Int(Self.capWindowSeconds))s) - dropping notification title=\(title)")
            let row = EventRow(
                turnId: turnId,
                tool: "ui.notification",
                argsSummary: "title=\(title.prefix(80)); urgency=\(urgency); capped=true",
                resultSummary: nil,
                userConfirmed: 0,
                outcome: "blocked",
                reason: "rate_limited"
            )
            _ = try? await eventLog.append(event: row)
            return AnyCodable(["posted": false, "suppressed_reason": "rate_limited"] as [String: Any])
        }

        // 4. Build notification content.
        let content = UNMutableNotificationContent()
        content.title = title
        content.body  = body
        content.sound = .default
        content.interruptionLevel = interruptionLevel(for: urgency)
        content.categoryIdentifier = "ECHO_HEARTBEAT"

        // 5. Post via UNUserNotificationCenter.
        let posted = await postNotification(content: content, title: title)

        // 6. Audit row (turn_id makes heartbeat posts filterable).
        let outcome = posted ? "success" : "error"
        let row = EventRow(
            turnId: turnId,
            tool: "ui.notification",
            argsSummary: "title=\(title.prefix(80)); urgency=\(urgency)",
            resultSummary: posted ? "posted" : "post_failed",
            userConfirmed: 0,
            outcome: outcome
        )
        _ = try? await eventLog.append(event: row)

        log.info("NotificationTool: posted=\(posted) title=\(title) urgency=\(urgency)")
        if posted {
            return AnyCodable(["posted": true] as [String: Any])
        } else {
            return AnyCodable(["posted": false, "suppressed_reason": "os_error"] as [String: Any])
        }
    }

    // MARK: - Helpers

    private func parseParams(_ params: AnyCodable?) throws -> (String, String, String) {
        guard let dict = params?.dictionaryValue else {
            throw RPCClientError.parseError("ui.notification: params must be an object")
        }
        let title   = dict["title"]?.stringValue   ?? ""
        let body    = dict["body"]?.stringValue     ?? ""
        let urgency = dict["urgency"]?.stringValue  ?? "normal"
        guard !title.isEmpty else {
            throw RPCClientError.parseError("ui.notification: title is required")
        }
        return (title, body, urgency)
    }

    private func interruptionLevel(for urgency: String) -> UNNotificationInterruptionLevel {
        switch urgency {
        case "high":
            // .timeSensitive requires the time-sensitive notifications entitlement.
            // Falls back to .active if the entitlement is absent (macOS rejects silently).
            if #available(macOS 12.0, *) {
                return .timeSensitive
            }
            return .active
        case "low":
            if #available(macOS 12.0, *) {
                return .passive
            }
            return .active
        default:  // "normal"
            return .active
        }
    }

    @discardableResult
    private func postNotification(content: UNMutableNotificationContent, title: String) async -> Bool {
        // UNUserNotificationCenter.current() requires a running NSApplication / UNAppContext.
        // In headless test environments (swift test, xctest CLI) this throws
        // NSInternalInconsistencyException: "bundleProxyForCurrentProcess is nil".
        // Detect the test environment by checking for the XCTest framework.
        let isTestEnvironment = NSClassFromString("XCTestCase") != nil
        guard !isTestEnvironment else {
            log.warning("NotificationTool: test environment detected - skipping UNC post")
            return false
        }

        let center = UNUserNotificationCenter.current()

        // Check authorization first (non-blocking path).
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized else {
            log.warning("NotificationTool: notifications not authorized - skipping post")
            return false
        }

        let request = UNNotificationRequest(
            identifier: "echo-heartbeat-\(UUID().uuidString)",
            content: content,
            trigger: nil   // deliver immediately
        )

        return await withCheckedContinuation { cont in
            center.add(request) { error in
                if let error {
                    EchoLogger.tools.error("NotificationTool: UNNotificationRequest failed: \(error.localizedDescription)")
                    cont.resume(returning: false)
                } else {
                    cont.resume(returning: true)
                }
            }
        }
    }
}
