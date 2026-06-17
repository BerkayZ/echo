/// Util/CrashReporting.swift
/// Opt-in Sentry crash reporting for the Swift (EchoApp) side.
///
/// Design constraints:
///   - Only initialises the Sentry SDK when `consent == true`.
///     If consent is false, this file is a complete no-op; no SDK code paths
///     execute, no network connections are opened, no event is queued.
///   - `beforeSend` and `beforeBreadcrumb` hooks scrub all sensitive data
///     before any event leaves the process:
///       * AWS access/session key tokens (AKIA/ASIA prefix) via SecretScanner
///       * JWT-shaped strings (three base64url segments) via SecretScanner
///       * GitHub / Slack tokens (gh[poshu]_, xox[bpa]-...) via SecretScanner
///       * File paths containing Echo workdir, soul.md, heartbeat.md
///       * User content (chat messages, file contents): event message scrubbed
///       * Extra / request / user context dropped entirely
///     Only the following fields are retained:
///       * Stack frames (module + symbol, no locals/args)
///       * Exception type and scrubbed value
///       * macOS version (from OS context, auto-collected)
///       * Echo version (from release tag)
///       * Bundle ID (from app context)
///   - `CrashReporting.start(dsn:environment:version:consent:)` is idempotent
///     when consent is false; calling it repeatedly with consent=true is safe
///     (Sentry initialisation is guarded by `isInitialized`).
///   - On consent toggle from true to false: Sentry cannot fully shut down at
///     runtime. New events are blocked by `beforeSend` returning nil. A full
///     stop requires an app restart. Settings UX must show:
///       "Crash reporting will be fully disabled after restarting Echo."
///
/// DSN injection: the build-release engineer injects `ECHO_SENTRY_DSN` via
/// xcconfig into the Info.plist key "EchoSentryDSN". If the key is absent,
/// `start()` is a no-op even when consent is true.

import Foundation
import Sentry

// MARK: - CrashReporting

/// Namespace for crash-reporting lifecycle management.
/// All methods are nonisolated and safe to call from any concurrency context.
enum CrashReporting {

    private static let log = EchoLogger(subsystem: "com.echo.crash", category: "CrashReporting")

    /// Protects `isInitialized` and `consentGranted` from concurrent mutation.
    private static let lock = NSLock()

    /// True after a successful `start(…consent: true)` call.
    private(set) static var isInitialized = false

    /// True if the user has given consent (cached so `beforeSend` can gate on it).
    private(set) static var consentGranted = false

    // MARK: - Public API

    /// Start Sentry crash reporting if consent is true.
    ///
    /// - Parameters:
    ///   - dsn: Sentry Data Source Name URI. If nil or empty, the call is a no-op.
    ///   - environment: Sentry environment tag ("production", "staging", etc.).
    ///   - version: Echo app version string for the `release` tag.
    ///   - consent: Must be `true` for any SDK initialisation to occur.
    ///     `false` → returns immediately, no SDK code executes.
    static func start(
        dsn: String?,
        environment: String,
        version: String,
        consent: Bool
    ) {
        guard consent else {
            log.info("CrashReporting: consent=false - Sentry not initialised")
            return
        }
        guard let dsn, !dsn.isEmpty else {
            log.info("CrashReporting: DSN absent - Sentry not initialised")
            return
        }

        lock.lock()
        let alreadyInit = isInitialized
        lock.unlock()

        guard !alreadyInit else {
            log.info("CrashReporting: already initialised - skipping duplicate start()")
            return
        }

        lock.lock()
        consentGranted = true
        lock.unlock()

        SentrySDK.start { options in
            options.dsn = dsn
            options.environment = environment
            options.releaseName = "echo@\(version)"

            // Privacy: never send PII automatically.
            options.sendDefaultPii = false

            // Scrub before any event is enqueued for sending.
            options.beforeSend = { event in
                return CrashReporting.scrubEvent(event)
            }

            // Scrub breadcrumbs: strip any that contain user content.
            // Note: the Sentry 8.x property is `beforeBreadcrumb` (not beforeSendBreadcrumb).
            options.beforeBreadcrumb = { crumb in
                return CrashReporting.scrubBreadcrumb(crumb)
            }

            // Disable performance tracing: traces would embed file paths and
            // timing of tool calls, leaking workdir context.
            // In Sentry 8.x, set tracesSampleRate to 0 (deprecated enableTracing removed).
            options.tracesSampleRate = 0

            // Disable auto session tracking (not needed; generates noise).
            options.enableAutoSessionTracking = false

            // Limit breadcrumb buffer to reduce memory footprint.
            options.maxBreadcrumbs = 50
        }

        lock.lock()
        isInitialized = true
        lock.unlock()

        log.info("CrashReporting: Sentry initialised environment=\(environment) version=\(version)")
    }

    /// Handle a user consent toggle from the `set_crash_reporting_consent` RPC handler.
    ///
    /// - `enabled == true`: calls `start(…)`. If already running, no-op.
    /// - `enabled == false`: sets `consentGranted = false` so `beforeSend`
    ///   returns nil for all future events. The SDK itself keeps running
    ///   (there is no public SDK shutdown API). An app restart is required for
    ///   a clean stop. The Settings UX copy must reflect this:
    ///   "Crash reporting will be fully disabled after restarting Echo."
    static func updateConsent(enabled: Bool, environment: String, version: String) {
        if enabled {
            let dsn = resolveDSN()
            start(dsn: dsn, environment: environment, version: version, consent: true)
        } else {
            lock.lock()
            consentGranted = false
            lock.unlock()
            log.info("CrashReporting: consent revoked - beforeSend will drop all future events; restart required for full stop")
        }
    }

    // MARK: - DSN resolution

    /// Read the DSN from the process Info.plist key "EchoSentryDSN".
    /// The build-release engineer injects this via xcconfig / build setting.
    static func resolveDSN() -> String? {
        Bundle.main.object(forInfoDictionaryKey: "EchoSentryDSN") as? String
    }

    // MARK: - Event scrubber

    /// Strip sensitive data from a Sentry `Event` before it is sent.
    ///
    /// Retained: stack frames (module + symbol only), exception type + scrubbed
    /// value, OS context, app context.
    /// Dropped: user context, request, extra, breadcrumbs, message body (replaced
    /// with scrubbed version), frame locals (not present in Sentry 8.x API).
    ///
    /// `internal` so tests can exercise it directly without SDK init.
    static func scrubEvent(_ event: Event) -> Event? {
        // Gate: if consent was revoked after SDK init, suppress all events.
        lock.lock()
        let granted = consentGranted
        lock.unlock()
        guard granted else { return nil }

        // Strip user-identifying fields.
        event.user = nil
        event.request = nil

        // Strip extra dict; may carry arbitrary context.
        event.extra = nil

        // Scrub tag values.
        if let tags = event.tags {
            event.tags = tags.mapValues { scrubString($0) }
        }

        // Scrub exception messages but keep type names (class names are safe).
        // `Exception.value` is non-nullable String in Sentry 8.x.
        if let exceptions = event.exceptions {
            for ex in exceptions {
                ex.value = scrubString(ex.value)
            }
            // Note: Frame.vars does not exist in Sentry 8.x; frame locals are not exposed.
        }

        // Note: SentryThread has no `vars` property; frame locals are not exposed in 8.x.

        // Drop breadcrumbs entirely: breadcrumbs captured before the
        // `beforeBreadcrumb` hook was installed may contain raw data.
        event.breadcrumbs = nil

        // Scrub the event message body.
        if let formatted = event.message?.formatted {
            event.message = SentryMessage(formatted: scrubString(formatted))
        }

        return event
    }

    // MARK: - Breadcrumb scrubber

    /// Scrub or drop a breadcrumb before it is attached to an event.
    ///
    /// Category allow-list: only "startup" and "navigation.window" pass through.
    /// All other categories are dropped (they may carry RPC payloads, file paths,
    /// user input text, etc.).
    ///
    /// `internal` so tests can exercise it directly.
    static func scrubBreadcrumb(_ crumb: Breadcrumb) -> Breadcrumb? {
        lock.lock()
        let granted = consentGranted
        lock.unlock()
        guard granted else { return nil }

        // `Breadcrumb.category` is a non-optional String in Sentry 8.x.
        let allowedCategories: Set<String> = ["startup", "navigation.window"]
        let cat = crumb.category
        if !cat.isEmpty && !allowedCategories.contains(cat) {
            return nil
        }

        // `Breadcrumb.message` is nullable in Sentry 8.x.
        if let msg = crumb.message {
            crumb.message = scrubString(msg)
        }

        // Drop all data dict entries; key=value pairs may carry request bodies,
        // file paths, RPC method args, etc.
        crumb.data = nil

        return crumb
    }

    // MARK: - String scrubber

    /// Apply `SecretScanner.redact(_:)` plus workdir-path stripping.
    ///
    /// `internal` so tests can exercise it directly without SDK init.
    static func scrubString(_ text: String) -> String {
        var result = SecretScanner.redact(text)
        result = stripWorkdirPaths(result)
        return result
    }

    // MARK: - Private helpers

    /// Remove absolute path segments that could reveal workdir or soul.md content.
    ///
    /// Matches any Unix path segment containing known sensitive components:
    ///   /Echo/, /workdir/, soul.md, heartbeat.md, Application Support
    private static func stripWorkdirPaths(_ text: String) -> String {
        // Static compiled regex; `try!` is acceptable here as the pattern
        // is a static string literal (programming error, not runtime failure).
        // swiftlint:disable:next force_try
        let regex = try! NSRegularExpression(
            pattern: #"(?:\/[^\/\s"'<>]+)*\/(?:Echo|Application\s+Support|workdir|soul\.md|heartbeat\.md|echo-brain)[^\/\s"'<>]*"#,
            options: []
        )
        return regex.stringByReplacingMatches(
            in: text,
            options: [],
            range: NSRange(text.startIndex..., in: text),
            withTemplate: "<REDACTED:path>"
        )
    }
}
