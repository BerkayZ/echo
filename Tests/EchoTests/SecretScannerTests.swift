/// Tests/EchoTests/SecretScannerTests.swift
/// Unit tests for SecretScanner.
///
/// Tests:
///   - AWS access key (AKIA) replaced
///   - AWS temporary key (ASIA) replaced
///   - GitHub tokens (ghp_, gho_, ghs_, ghu_) replaced
///   - Slack tokens (xoxb-, xoxp-, xoxa-) replaced
///   - JWT-shaped string replaced
///   - Multiple patterns in one string - all replaced
///   - Non-secret text passes through unchanged
///   - AWS key inside a sentence - only key replaced, surrounding text intact
///
/// Run:  swift test --enable-xctest --disable-swift-testing

import XCTest
@testable import Echo

final class SecretScannerTests: XCTestCase {

    // MARK: - AWS access key

    func test_awsAccessKeyAKIA_redacted() {
        let input = "AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE"
        let output = SecretScanner.redact(input)
        XCTAssertFalse(output.contains("AKIAIOSFODNN7EXAMPLE"),
                       "AWS AKIA key must be redacted")
        XCTAssertTrue(output.contains("<REDACTED:aws_access_key>"),
                      "Must contain <REDACTED:aws_access_key>")
    }

    func test_awsAccessKeyASIA_redacted() {
        // ASIA + exactly 16 uppercase alphanumeric chars = 20 chars total.
        let token = "ASIA" + "QCLSCVEXAMPLE123"  // 4 + 16 = 20 chars
        let input = "Session key: \(token)"
        let output = SecretScanner.redact(input)
        XCTAssertFalse(output.contains(token),
                       "AWS ASIA key must be redacted")
        XCTAssertTrue(output.contains("<REDACTED:aws_access_key>"))
    }

    func test_awsKeyPartialWordNotRedacted() {
        // "NOTAKIA" followed by 16 chars; no word boundary before AKIA.
        // The regex uses negative lookbehind (?<![A-Za-z0-9]).
        // "NOTAKIA..." has lookbehind that sees 'T' which is [A-Za-z0-9], so no match.
        let input = "NOTAKIAIOSFODNN7EXAMPLE_suffix"
        let output = SecretScanner.redact(input)
        XCTAssertEqual(output, input, "Substring of larger identifier must NOT be redacted")
    }

    // MARK: - GitHub tokens

    func test_githubPersonalToken_redacted() {
        let token = "ghp_" + String(repeating: "a", count: 36)
        let input = "token=\(token)"
        let output = SecretScanner.redact(input)
        XCTAssertFalse(output.contains(token), "GitHub ghp_ token must be redacted")
        XCTAssertTrue(output.contains("<REDACTED:github_token>"))
    }

    func test_githubOAuthToken_redacted() {
        let token = "gho_" + String(repeating: "B", count: 40)
        let output = SecretScanner.redact(token)
        XCTAssertFalse(output.contains(token))
        XCTAssertTrue(output.contains("<REDACTED:github_token>"))
    }

    func test_githubServerToken_redacted() {
        let token = "ghs_" + String(repeating: "C", count: 36)
        let output = SecretScanner.redact(token)
        XCTAssertTrue(output.contains("<REDACTED:github_token>"))
    }

    func test_githubUserToken_redacted() {
        let token = "ghu_" + String(repeating: "D", count: 36)
        let output = SecretScanner.redact(token)
        XCTAssertTrue(output.contains("<REDACTED:github_token>"))
    }

    // MARK: - Slack tokens

    func test_slackBotToken_redacted() {
        let token = "xoxb-" + "1234567890-abcdefghijklmnop"
        let output = SecretScanner.redact("Bearer \(token)")
        XCTAssertFalse(output.contains(token), "Slack xoxb token must be redacted")
        XCTAssertTrue(output.contains("<REDACTED:slack_token>"))
    }

    func test_slackUserToken_redacted() {
        let token = "xoxp-" + "9876543210-zyxwvutsrqponmlk"
        let output = SecretScanner.redact(token)
        XCTAssertTrue(output.contains("<REDACTED:slack_token>"))
    }

    func test_slackAppToken_redacted() {
        let token = "xoxa-" + "2-abcd1234-efgh5678-ijklmnopqrstuv"
        let output = SecretScanner.redact(token)
        XCTAssertTrue(output.contains("<REDACTED:slack_token>"))
    }

    // MARK: - JWT shape

    func test_jwtShaped_redacted() {
        // A realistic JWT (header.payload.signature; all base64url encoded).
        let header  = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"
        let payload = "eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIiwiaWF0IjoxNTE2MjM5MDIyfQ"
        let sig     = "SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
        let jwt = "\(header).\(payload).\(sig)"
        let output = SecretScanner.redact("Authorization: Bearer \(jwt)")
        XCTAssertFalse(output.contains(jwt), "JWT must be redacted")
        XCTAssertTrue(output.contains("<REDACTED:jwt>"))
    }

    func test_jwtShapedShortSegments_notRedacted() {
        // Version string "1.2.3"; too short for all segment guards.
        let output = SecretScanner.redact("version: 1.2.3")
        XCTAssertEqual(output, "version: 1.2.3",
                       "Short dotted strings (version numbers) must not be treated as JWTs")
    }

    // MARK: - Multiple patterns

    func test_multipleSecrets_allRedacted() {
        let awsKey = "AKIAIOSFODNN7EXAMPLE"
        let ghToken = "ghp_" + String(repeating: "x", count: 36)
        let input = "key=\(awsKey) token=\(ghToken)"
        let output = SecretScanner.redact(input)
        XCTAssertFalse(output.contains(awsKey), "AWS key in multi-secret string must be redacted")
        XCTAssertFalse(output.contains(ghToken), "GitHub token in multi-secret string must be redacted")
    }

    // MARK: - Non-secret text passes through

    func test_plainText_passThrough() {
        let input = "Hello, world! The quick brown fox jumps over the lazy dog."
        let output = SecretScanner.redact(input)
        XCTAssertEqual(output, input, "Plain text must pass through unchanged")
    }

    func test_programOutput_passThrough() {
        let input = """
        Build succeeded.
        Tests: 188 passed, 0 failed.
        Duration: 12.4s
        """
        let output = SecretScanner.redact(input)
        XCTAssertEqual(output, input, "Normal program output must pass through unchanged")
    }

    func test_awsKeyInSentence_onlyKeyRedacted() {
        let key = "AKIAIOSFODNN7EXAMPLE"
        let input = "The access key \(key) was rotated yesterday."
        let output = SecretScanner.redact(input)
        XCTAssertTrue(output.contains("The access key"),
                      "Text around the key must be preserved")
        XCTAssertTrue(output.contains("was rotated yesterday."),
                      "Text after the key must be preserved")
        XCTAssertFalse(output.contains(key),
                       "The key itself must be redacted")
    }
}
