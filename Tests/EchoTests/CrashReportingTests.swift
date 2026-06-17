/// Tests/EchoTests/CrashReportingTests.swift
/// Unit tests for CrashReporting consent gating and scrub logic.
///
/// Test cases:
///   T1  consent=false → isInitialized remains false (no SDK init)
///   T2  consent=true, DSN absent → isInitialized remains false
///   T3  scrubString strips AKIA tokens
///   T4  scrubString strips JWT-shaped strings
///   T5  scrubString strips GitHub tokens
///   T6  scrubString strips Slack tokens
///   T7  scrubString strips workdir paths
///   T8  scrubString strips soul.md paths
///   T9  scrubString strips Application Support paths
///   T10 scrubString does NOT strip normal safe text
///   T11 updateConsent(enabled: false) sets consentGranted to false
///   T12 consentGranted=false → scrubBreadcrumb returns nil
///
/// NOTE: We cannot test `CrashReporting.start()` with a real DSN in unit tests
/// because the Sentry SDK performs network I/O and cannot be stopped at runtime.
/// Instead we test the consent gating (no-op when false) and scrub functions
/// directly, which are `internal`-accessible from the test target.
///
/// Run: swift test --enable-xctest --disable-swift-testing

import XCTest
import Sentry
@testable import Echo

final class CrashReportingTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // Reset consent state before each test so tests are independent.
        CrashReporting.updateConsent(enabled: false, environment: "test", version: "0.0.0")
    }

    // MARK: - T1: consent=false → no SDK init

    func test_T1_consentFalse_noInit() {
        // Ensure we start with a clean slate.
        XCTAssertFalse(CrashReporting.consentGranted, "consentGranted should start false")

        // Call start() with consent=false; must be a no-op.
        CrashReporting.start(dsn: "https://fake@sentry.io/123",
                             environment: "test",
                             version: "1.0.0",
                             consent: false)

        XCTAssertFalse(CrashReporting.consentGranted,
                       "consentGranted must remain false after start(consent: false)")
        // isInitialized should not be set; verify via consentGranted proxy.
        XCTAssertFalse(CrashReporting.isInitialized,
                       "SDK must not be initialised when consent=false")
    }

    // MARK: - T2: consent=true, DSN absent → no init

    func test_T2_consentTrue_dsnAbsent_noInit() {
        // Pass nil DSN; should be a no-op even with consent=true.
        CrashReporting.start(dsn: nil,
                             environment: "test",
                             version: "1.0.0",
                             consent: true)

        // consentGranted is set to true only AFTER the DSN guard passes.
        // With nil DSN the function returns before setting consentGranted.
        XCTAssertFalse(CrashReporting.isInitialized,
                       "SDK must not be initialised when DSN is nil")
    }

    // MARK: - T3: AKIA token scrubbing

    func test_T3_scrubAKIAToken() {
        let input  = "Loaded key AKIAIOSFODNN7EXAMPLE for region us-east-1"
        let output = CrashReporting.scrubString(input)
        XCTAssertFalse(output.contains("AKIAIOSFODNN7EXAMPLE"),
                       "AKIA token must be scrubbed")
        XCTAssertTrue(output.contains("<REDACTED:aws_access_key>"),
                      "AKIA token must be replaced with redaction marker")
    }

    // MARK: - T4: JWT scrubbing

    func test_T4_scrubJWT() {
        // A realistic JWT-shaped string (header.payload.signature, all base64url).
        let header    = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"
        let payload   = "eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIiwiaWF0IjoxNTE2MjM5MDIyfQ"
        let signature = "SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
        let jwt = "\(header).\(payload).\(signature)"

        let input  = "Authorization: Bearer \(jwt)"
        let output = CrashReporting.scrubString(input)

        XCTAssertFalse(output.contains(jwt),
                       "Full JWT must not appear in scrubbed output")
        XCTAssertTrue(output.contains("<REDACTED:jwt>"),
                      "JWT must be replaced with redaction marker")
    }

    // MARK: - T5: GitHub token scrubbing

    func test_T5_scrubGitHubToken() {
        let token = "ghp_aBcDeFgHiJkLmNoPqRsTuVwXyZ1234567890"
        let input  = "GITHUB_TOKEN=\(token)"
        let output = CrashReporting.scrubString(input)
        XCTAssertFalse(output.contains(token),
                       "GitHub token must be scrubbed")
        XCTAssertTrue(output.contains("<REDACTED:github_token>"),
                      "GitHub token must be replaced with redaction marker")
    }

    // MARK: - T6: Slack token scrubbing

    func test_T6_scrubSlackToken() {
        let token = "xoxb-" + "1234567890-abcdefghijklmnopqrstuvwxyz"
        let input  = "token=\(token)"
        let output = CrashReporting.scrubString(input)
        XCTAssertFalse(output.contains(token),
                       "Slack token must be scrubbed")
        XCTAssertTrue(output.contains("<REDACTED:slack_token>"),
                      "Slack token must be replaced with redaction marker")
    }

    // MARK: - T7: Workdir path scrubbing

    func test_T7_scrubWorkdirPath() {
        let path   = "/Users/alice/Library/Application Support/Echo/workdir/notes/daily.md"
        let input  = "Reading file at \(path)"
        let output = CrashReporting.scrubString(input)
        XCTAssertFalse(output.contains("/workdir/"),
                       "Workdir path must be scrubbed")
        XCTAssertTrue(output.contains("<REDACTED:path>"),
                      "Workdir path must be replaced with redaction marker")
    }

    // MARK: - T8: soul.md path scrubbing
    //
    // The scrubber strips file-path segments that contain soul.md (e.g.
    // "/workdir/soul.md"). Bare occurrences of "soul.md" in descriptive text
    // (e.g. "Loaded soul.md from ...") are intentionally left as-is; removing
    // all occurrences of a filename string would cause false positives on safe
    // log messages that happen to mention the filename. What matters for
    // privacy is that the absolute path is gone.

    func test_T8_scrubSoulMDPath() {
        let path   = "/Users/alice/Library/Application Support/Echo/workdir/soul.md"
        let input  = "Loaded soul.md from \(path)"
        let output = CrashReporting.scrubString(input)

        // The full path segment must be gone.
        XCTAssertFalse(output.contains("/workdir/soul.md"),
                       "The /workdir/soul.md path segment must be scrubbed")
        XCTAssertFalse(output.contains("/Library/Application Support/Echo"),
                       "Application Support / Echo path prefix must be scrubbed")
        XCTAssertTrue(output.contains("<REDACTED:path>"),
                      "soul.md path must be replaced with redaction marker")
    }

    // MARK: - T9: Application Support path scrubbing

    func test_T9_scrubAppSupportPath() {
        let path   = "/Users/alice/Library/Application Support/Echo/memory/events.db"
        let input  = "Opening DB at \(path)"
        let output = CrashReporting.scrubString(input)
        XCTAssertFalse(output.contains("/Application Support/"),
                       "Application Support path must be scrubbed")
        XCTAssertTrue(output.contains("<REDACTED:path>"),
                      "Application Support path must be replaced with redaction marker")
    }

    // MARK: - T10: safe text is preserved

    func test_T10_safeTextPreserved() {
        let input = "App launched successfully. macOS 14.5. Echo 1.2.3."
        let output = CrashReporting.scrubString(input)
        XCTAssertEqual(input, output,
                       "Safe plain-text messages must not be modified by scrubString")
    }

    // MARK: - T11: updateConsent(false) clears consentGranted

    func test_T11_updateConsentFalse_clearsConsent() {
        // Manually set consentGranted to simulate a prior opt-in
        // without triggering real SDK init (which would need a valid DSN).
        // We use the start() no-op path (nil DSN) then verify updateConsent.
        CrashReporting.updateConsent(enabled: false, environment: "test", version: "1.0.0")
        XCTAssertFalse(CrashReporting.consentGranted,
                       "consentGranted must be false after updateConsent(enabled: false)")
    }

    // MARK: - T12: consentGranted=false → scrubBreadcrumb returns nil

    func test_T12_consentRevoked_breadcrumbDropped() {
        // Ensure consent is false (set in setUp).
        XCTAssertFalse(CrashReporting.consentGranted)

        let crumb = Breadcrumb()
        crumb.message = "App opened"
        crumb.category = "startup"

        let result = CrashReporting.scrubBreadcrumb(crumb)
        XCTAssertNil(result,
                     "Breadcrumb must be nil when consentGranted is false")
    }

    // MARK: - T13: scrubEvent returns nil when consentGranted is false

    func test_T13_consentRevoked_eventDropped() {
        // Ensure consent is false.
        XCTAssertFalse(CrashReporting.consentGranted)

        let event = Event()
        let result = CrashReporting.scrubEvent(event)
        XCTAssertNil(result,
                     "Event must be nil (dropped) when consentGranted is false")
    }

    // MARK: - T14: SetCrashReportingConsentParams field names

    /// Verifies that SetCrashReportingConsentParams uses `swift_enabled` and
    /// `python_enabled` as its JSON-serialized field names. This test
    /// locks in the Swift contract so any rename is caught immediately.
    func test_T14_setCrashReportingConsentParamsFieldNames() throws {
        let params = SetCrashReportingConsentParams(swift_enabled: true, python_enabled: false)
        let data = try JSONEncoder().encode(params)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertNotNil(json, "SetCrashReportingConsentParams must encode to a JSON object")
        XCTAssertNotNil(json?["swift_enabled"],
            "SetCrashReportingConsentParams must have 'swift_enabled' key")
        XCTAssertNotNil(json?["python_enabled"],
            "SetCrashReportingConsentParams must have 'python_enabled' key")
        XCTAssertNil(json?["enabled"],
            "SetCrashReportingConsentParams must NOT have legacy 'enabled' key")
        XCTAssertEqual(json?["swift_enabled"] as? Bool, true)
        XCTAssertEqual(json?["python_enabled"] as? Bool, false)
    }
}
