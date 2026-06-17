/// Tests/EchoTests/KeychainStoreTests.swift
/// Unit tests for KeychainStore.
///
/// Tests:
///   - save → load round-trip (no session token)
///   - save → load round-trip (with session token)
///   - clear removes credentials
///   - clear on empty is idempotent (no error)
///   - overwrite (second save replaces first)
///   - description/debugDescription redact all sensitive fields
///   - Error.osStatus has a non-empty description
///
/// NOTE: These tests write to the real macOS Keychain under a
/// test-only service name ("app.echo.Echo.bedrock.test") to avoid
/// contaminating production entries.  Each test cleans up in tearDown.
///
/// If Keychain is unavailable (e.g., some CI sandbox configs), the tests
/// will fail with an OSStatus error rather than silently skip - that is
/// intentional so CI reports a real problem rather than a false pass.

import XCTest
@testable import Echo

// MARK: - KeychainStoreTests

final class KeychainStoreTests: XCTestCase {

    // A fresh actor per test so test-specific state doesn't leak.
    private var store: KeychainStore!

    override func setUp() async throws {
        store = KeychainStore(serviceName: "app.echo.Echo.bedrock.test")
        // Clean slate: remove any leftover entry from a previous crashed test.
        try await store.clearBedrockCredentials()
    }

    override func tearDown() async throws {
        // Always clean up so we don't leave test data in the Keychain.
        try await store.clearBedrockCredentials()
        store = nil
    }

    // MARK: - Round-trip tests

    func testSaveAndLoadWithoutSessionToken() async throws {
        try await store.saveBedrockCredentials(
            accessKey:    "AKIATEST1234567890AB",
            secretKey:    "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            region:       "us-east-1",
            sessionToken: nil
        )
        let loaded = try await store.loadBedrockCredentials()
        XCTAssertNotNil(loaded, "Credentials should be present after save")
        XCTAssertEqual(loaded?.accessKeyID.value,     "AKIATEST1234567890AB")
        XCTAssertEqual(loaded?.secretAccessKey.value, "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")
        XCTAssertEqual(loaded?.region,                "us-east-1")
        XCTAssertNil(loaded?.sessionToken,            "Session token should be nil")
    }

    func testSaveAndLoadWithSessionToken() async throws {
        try await store.saveBedrockCredentials(
            accessKey:    "ASIATEMP123456ABCDEF",
            secretKey:    "verysecretkey+withSlash/andPlus=",
            region:       "us-west-2",
            sessionToken: "FwoGZXIvYXdzEJr//some/temporary/session/token"
        )
        let loaded = try await store.loadBedrockCredentials()
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.accessKeyID.value,     "ASIATEMP123456ABCDEF")
        XCTAssertEqual(loaded?.secretAccessKey.value, "verysecretkey+withSlash/andPlus=")
        XCTAssertEqual(loaded?.region,                "us-west-2")
        XCTAssertEqual(loaded?.sessionToken?.value,   "FwoGZXIvYXdzEJr//some/temporary/session/token")
    }

    // MARK: - Clear tests

    func testLoadReturnsNilWhenEmpty() async throws {
        // Nothing saved yet (tearDown from setUp ensures clean slate).
        let loaded = try await store.loadBedrockCredentials()
        XCTAssertNil(loaded, "Should return nil when no credentials saved")
    }

    func testClearRemovesCredentials() async throws {
        try await store.saveBedrockCredentials(
            accessKey: "AKIATEST0000000000AB",
            secretKey: "secret",
            region:    "eu-west-1",
            sessionToken: nil
        )
        // Confirm save worked
        let before = try await store.loadBedrockCredentials()
        XCTAssertNotNil(before)

        try await store.clearBedrockCredentials()
        let after = try await store.loadBedrockCredentials()
        XCTAssertNil(after, "Credentials should be nil after clear")
    }

    func testClearOnEmptyIsIdempotent() async throws {
        // Should not throw when there is nothing to clear.
        // Note: XCTAssertNoThrow does not support async autoclosures; use do-catch.
        do { try await store.clearBedrockCredentials() } catch { XCTFail("Unexpected throw: \(error)") }
        do { try await store.clearBedrockCredentials() } catch { XCTFail("Unexpected throw: \(error)") }
    }

    // MARK: - Overwrite test

    func testOverwriteReplacesCredentials() async throws {
        try await store.saveBedrockCredentials(
            accessKey: "FIRSTKEY000000000000",
            secretKey: "firstsecret",
            region:    "us-east-1",
            sessionToken: nil
        )
        // Overwrite with new credentials.
        try await store.saveBedrockCredentials(
            accessKey: "SECONDKEY00000000001",
            secretKey: "secondsecret",
            region:    "ap-southeast-1",
            sessionToken: "newtoken"
        )
        let loaded = try await store.loadBedrockCredentials()
        XCTAssertEqual(loaded?.accessKeyID.value,  "SECONDKEY00000000001", "Should reflect the most recent save")
        XCTAssertEqual(loaded?.region,             "ap-southeast-1")
        XCTAssertEqual(loaded?.sessionToken?.value, "newtoken")
    }

    // MARK: - Redaction tests

    func testDescriptionRedactsAllSensitiveFields() {
        let creds = BedrockCredentials(
            accessKeyID:     "AKIAREALKEY",
            secretAccessKey: "REALSECRET",
            region:          "us-east-1",
            sessionToken:    "REALTOKEN"
        )
        let desc = creds.description
        XCTAssertFalse(desc.contains("AKIAREALKEY"),  "accessKeyID must be redacted in description")
        XCTAssertFalse(desc.contains("REALSECRET"),   "secretAccessKey must be redacted in description")
        XCTAssertFalse(desc.contains("REALTOKEN"),    "sessionToken must be redacted in description")
        XCTAssertTrue(desc.contains("us-east-1"),     "region is not a secret and may appear")
        XCTAssertTrue(desc.contains("[REDACTED]"),    "description should contain [REDACTED] placeholder")
    }

    func testDebugDescriptionMatchesDescription() {
        let creds = BedrockCredentials(
            accessKeyID:     "AKIAREALKEY",
            secretAccessKey: "REALSECRET",
            region:          "eu-west-1",
            sessionToken:    nil
        )
        XCTAssertEqual(creds.description, creds.debugDescription,
                       "debugDescription should equal description to avoid accidental leaks in debug builds")
    }

    func testDescriptionWithNilSessionToken() {
        let creds = BedrockCredentials(
            accessKeyID:     "AKIATEST",
            secretAccessKey: "SECRET",
            region:          "us-west-2",
            sessionToken:    nil
        )
        let desc = creds.description
        XCTAssertTrue(desc.contains("nil"),       "nil session token should appear as nil in description")
        XCTAssertFalse(desc.contains("AKIATEST"), "accessKeyID must be redacted")
    }

    /// Security-audit finding: `String(reflecting:)` (Mirror-based reflection)
    /// must NOT expose raw secret values.  This catches debugging tools, Xcode
    /// variable inspector, and crash reporters that walk the object graph.
    ///
    /// `BedrockCredentials` wraps secret fields in `Redacted<String>` whose
    /// `customMirror` returns only `"<redacted>"` - this test verifies that
    /// contract is upheld.
    func testMirrorReflectionRedactsSecretFields() {
        let creds = BedrockCredentials(
            accessKeyID:     "AKIAMIRRORTEST00001",
            secretAccessKey: "MIRRORSECRET",
            region:          "us-east-1",
            sessionToken:    "MIRRORTOKEN"
        )
        let reflected = String(reflecting: creds)
        XCTAssertFalse(reflected.contains("AKIAMIRRORTEST00001"),
                       "accessKeyID raw value must not appear in Mirror reflection")
        XCTAssertFalse(reflected.contains("MIRRORSECRET"),
                       "secretAccessKey raw value must not appear in Mirror reflection")
        XCTAssertFalse(reflected.contains("MIRRORTOKEN"),
                       "sessionToken raw value must not appear in Mirror reflection")
        XCTAssertTrue(reflected.contains("<redacted>"),
                      "Mirror reflection should contain the redacted placeholder")
    }

    // MARK: - Error mapping

    func testErrorOSStatusDescription() {
        let err = KeychainStore.Error.osStatus(-25300)
        XCTAssertTrue(err.description.contains("-25300"),
                      "OSStatus value should appear in the error description")
    }

    func testErrorNotFoundDescription() {
        let err = KeychainStore.Error.notFound
        XCTAssertFalse(err.description.isEmpty)
    }

    // MARK: - Policy persistence tests

    /// A separate store under a unique test service name to avoid cross-test pollution.
    private var policyStore: KeychainStore!

    /// Override setUp to also create a fresh policyStore.
    /// NOTE: Using the SAME store is fine since serviceName scopes both Bedrock and
    /// policies accounts.  We use the same test service name here for simplicity.
    private func makePolicyStore() -> KeychainStore {
        KeychainStore(serviceName: "app.echo.Echo.policies.test")
    }

    func testPolicySaveAndLoadRoundtrip() async throws {
        let ps = makePolicyStore()
        defer { Task { try? await ps.clearPolicies() } }
        // Clean slate
        try await ps.clearPolicies()

        try await ps.savePolicy(tool: "exec.terminal", policy: .allow)
        try await ps.savePolicy(tool: "files.delete",  policy: .block)

        let loaded = try await ps.loadPolicies()
        XCTAssertEqual(loaded["exec.terminal"], .allow)
        XCTAssertEqual(loaded["files.delete"],  .block)
    }

    func testPolicyDefaultEmpty() async throws {
        let ps = makePolicyStore()
        // Ensure no left-over data.
        try await ps.clearPolicies()

        let loaded = try await ps.loadPolicies()
        XCTAssertTrue(loaded.isEmpty, "loadPolicies on empty Keychain should return empty dict")
    }

    func testPolicyClear() async throws {
        let ps = makePolicyStore()
        try await ps.clearPolicies() // ensure clean
        try await ps.savePolicy(tool: "exec.js", policy: .confirm)

        let before = try await ps.loadPolicies()
        XCTAssertEqual(before.count, 1)

        try await ps.clearPolicies()
        let after = try await ps.loadPolicies()
        XCTAssertTrue(after.isEmpty, "Policies should be empty after clearPolicies()")
    }

    func testPolicyClearIdempotent() async throws {
        let ps = makePolicyStore()
        try await ps.clearPolicies()
        // Should not throw.
        do { try await ps.clearPolicies() } catch { XCTFail("clearPolicies() threw on empty: \(error)") }
    }

    func testPolicyOverwriteExisting() async throws {
        let ps = makePolicyStore()
        try await ps.clearPolicies()

        try await ps.savePolicy(tool: "exec.terminal", policy: .confirm)
        try await ps.savePolicy(tool: "exec.terminal", policy: .allow)

        let loaded = try await ps.loadPolicies()
        XCTAssertEqual(loaded["exec.terminal"], .allow, "Second save should overwrite first")
    }

    // MARK: - Validation: empty key rejected

    func testSaveRejectsEmptyAccessKey() async throws {
        do {
            try await store.saveBedrockCredentials(
                accessKey: "",
                secretKey: "secret",
                region:    "us-east-1",
                sessionToken: nil
            )
            XCTFail("Expected error for empty accessKey")
        } catch KeychainStore.Error.invalidData {
            // Expected
        }
    }

    func testSaveRejectsEmptySecretKey() async throws {
        do {
            try await store.saveBedrockCredentials(
                accessKey: "AKIATEST",
                secretKey: "",
                region:    "us-east-1",
                sessionToken: nil
            )
            XCTFail("Expected error for empty secretKey")
        } catch KeychainStore.Error.invalidData {
            // Expected
        }
    }

    func testSaveRejectsEmptyRegion() async throws {
        do {
            try await store.saveBedrockCredentials(
                accessKey: "AKIATEST",
                secretKey: "secret",
                region:    "",
                sessionToken: nil
            )
            XCTFail("Expected error for empty region")
        } catch KeychainStore.Error.invalidData {
            // Expected
        }
    }
}
