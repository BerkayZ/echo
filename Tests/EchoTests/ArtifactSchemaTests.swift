/// Tests/EchoTests/ArtifactSchemaTests.swift
/// Unit tests for StreamArtifactParams validation in ChatViewModel.handleArtifact.
///
/// Tests the 256 KB size cap, non-empty title requirement, schema_version,
/// mime type, and malformed UUID rejection paths.
///
/// Each failure case asserts the documented action:
///   - drop (no artifact row in messages)
///   - optional system row
///
/// Uses the established ChatViewModel test pattern (real RPCClient, testInject*
/// extension wrappers) consistent with ChatViewModelTests.swift.

import XCTest
@testable import Echo
import Foundation

// MARK: - ArtifactSchemaTests

@MainActor
final class ArtifactSchemaTests: XCTestCase {

    private var rpcClient: RPCClient!
    private var viewModel: ChatViewModel!

    override func setUp() async throws {
        rpcClient = RPCClient()
        viewModel = ChatViewModel(rpcClient: rpcClient)
        await viewModel.registerNotificationHandlers()
        // Pre-activate a request_id so the artifact handler sees an active turn.
        viewModel.testActivateRequestID("req-1")
    }

    override func tearDown() async throws {
        viewModel = nil
        rpcClient = nil
    }

    // MARK: - Helpers

    private func artifactParams(
        requestID: String = "req-1",
        artifactID: String = "550e8400-e29b-41d4-a716-446655440000",
        schemaVersion: Int = 1,
        mime: String = "text/html",
        title: String = "Test Artifact",
        icon: String? = nil,
        html: String = "<html><body>hello</body></html>"
    ) -> AnyCodable {
        var dict: [String: Any] = [
            "request_id":     requestID,
            "artifact_id":    artifactID,
            "schema_version": schemaVersion,
            "mime":           mime,
            "title":          title,
            "html":           html,
        ]
        if let icon { dict["icon"] = icon }
        return AnyCodable(dict)
    }

    private var hasArtifact: Bool {
        viewModel.messages.contains { if case .artifact = $0 { return true }; return false }
    }

    private var systemRows: [String] {
        viewModel.messages.compactMap { msg -> String? in
            if case .system(_, let text, _) = msg { return text }
            return nil
        }
    }

    // MARK: - Valid artifact accepted

    func testValidArtifactIsInserted() async throws {
        await viewModel.testInjectArtifact(artifactParams())
        XCTAssertTrue(hasArtifact, "Valid artifact must be inserted into messages")
        XCTAssertTrue(systemRows.isEmpty, "No system rows expected for a valid artifact")
    }

    // MARK: - F5: 256 KB size cap (enforce at decode boundary)

    /// html > 256 KB must be dropped and emit a system row.
    func testOversizeHTMLDropsAndEmitsSystemRow() async throws {
        // 262145 bytes - one byte over the 262144 (256 KB) limit.
        let oversizeHTML = String(repeating: "X", count: 262_145)
        await viewModel.testInjectArtifact(artifactParams(html: oversizeHTML))

        XCTAssertFalse(hasArtifact, "Oversize artifact must be dropped — not rendered")
        XCTAssertFalse(systemRows.isEmpty, "System row must be emitted for oversize artifact")
        let row = systemRows.first ?? ""
        XCTAssertTrue(row.contains("Artifact too large"), "System row must mention 'Artifact too large'")
        XCTAssertTrue(row.contains("KB"), "System row must include KB size")
    }

    /// html exactly at 256 KB (262144 bytes) must be accepted.
    func testExactly256KBIsAccepted() async throws {
        let boundaryHTML = String(repeating: "X", count: 262_144)
        await viewModel.testInjectArtifact(artifactParams(html: boundaryHTML))
        XCTAssertTrue(hasArtifact, "Artifact at exactly 256 KB must be accepted")
    }

    // MARK: - Wrong MIME type

    func testWrongMimeDropsAndEmitsSystemRow() async throws {
        await viewModel.testInjectArtifact(artifactParams(mime: "application/pdf"))
        XCTAssertFalse(hasArtifact, "Wrong MIME artifact must be dropped")
        let row = systemRows.first ?? ""
        XCTAssertTrue(row.contains("application/pdf"), "System row must mention the rejected MIME type")
    }

    func testMimeCaseSensitive() async throws {
        // "text/HTML" is not "text/html" - must be rejected.
        await viewModel.testInjectArtifact(artifactParams(mime: "text/HTML"))
        XCTAssertFalse(hasArtifact, "MIME type check must be case-sensitive")
        XCTAssertFalse(systemRows.isEmpty, "System row must be emitted for wrong MIME case")
    }

    // MARK: - F9: empty title rejected

    func testEmptyTitleIsDroppedSilently() async throws {
        await viewModel.testInjectArtifact(artifactParams(title: ""))
        XCTAssertFalse(hasArtifact, "Empty-title artifact must be dropped")
        XCTAssertTrue(systemRows.isEmpty, "No system row expected for empty title (brain-side bug)")
    }

    func testWhitespaceOnlyTitleIsDroppedSilently() async throws {
        await viewModel.testInjectArtifact(artifactParams(title: "   \t\n"))
        XCTAssertFalse(hasArtifact, "Whitespace-only title must be rejected")
        XCTAssertTrue(systemRows.isEmpty, "No system row expected for whitespace-only title")
    }

    // MARK: - schema_version != 1

    func testUnsupportedSchemaVersionDropsAndEmitsSystemRow() async throws {
        await viewModel.testInjectArtifact(artifactParams(schemaVersion: 2))
        XCTAssertFalse(hasArtifact, "Unsupported schema version must be dropped")
        let row = systemRows.first ?? ""
        XCTAssertTrue(row.contains("schema version"), "System row must mention schema version")
        XCTAssertTrue(row.contains("2"), "System row must include the received version number")
    }

    func testSchemaVersion0Rejected() async throws {
        await viewModel.testInjectArtifact(artifactParams(schemaVersion: 0))
        XCTAssertFalse(hasArtifact, "schema_version 0 must be dropped")
        XCTAssertFalse(systemRows.isEmpty, "System row expected for schema_version 0")
    }

    // MARK: - Malformed artifact_id (not UUIDv4)

    func testMalformedUUIDDropsSilently() async throws {
        await viewModel.testInjectArtifact(artifactParams(artifactID: "not-a-uuid"))
        XCTAssertFalse(hasArtifact, "Malformed artifact_id must be dropped")
        XCTAssertTrue(systemRows.isEmpty, "No system row expected for malformed UUID")
    }

    /// UUIDv1 (version nibble = 1) must also be rejected.
    func testUUIDv1IsRejected() async throws {
        await viewModel.testInjectArtifact(
            artifactParams(artifactID: "550e8400-e29b-11d4-a716-446655440000")
        )
        XCTAssertFalse(hasArtifact, "Non-v4 UUID (v1) must be rejected")
        XCTAssertTrue(systemRows.isEmpty, "No system row for malformed UUID")
    }

    /// UUIDv4 format with wrong variant (should be 8,9,a,b) must also be rejected.
    func testUUIDv4WithWrongVariantIsRejected() async throws {
        // Variant nibble = 0 (not in [89abAB]).
        await viewModel.testInjectArtifact(
            artifactParams(artifactID: "550e8400-e29b-41d4-0716-446655440000")
        )
        XCTAssertFalse(hasArtifact, "UUID with wrong variant nibble must be rejected")
    }

    // MARK: - Missing required fields (JSONDecoder failure)

    func testMissingHtmlDropsSilently() async throws {
        let badParams = AnyCodable([
            "request_id":     "req-1",
            "artifact_id":    "550e8400-e29b-41d4-a716-446655440000",
            "schema_version": 1,
            "mime":           "text/html",
            "title":          "Missing HTML",
            // "html": intentionally absent
        ] as [String: Any])
        await viewModel.testInjectArtifact(badParams)
        XCTAssertFalse(hasArtifact, "Missing html field must cause silent drop")
        XCTAssertTrue(systemRows.isEmpty, "No system row for decode failure (brain-side bug)")
    }

    func testMissingTitleDropsSilently() async throws {
        let badParams = AnyCodable([
            "request_id":     "req-1",
            "artifact_id":    "550e8400-e29b-41d4-a716-446655440000",
            "schema_version": 1,
            "mime":           "text/html",
            // "title": intentionally absent
            "html":           "<html></html>",
        ] as [String: Any])
        await viewModel.testInjectArtifact(badParams)
        XCTAssertFalse(hasArtifact, "Missing title field must cause silent drop")
        XCTAssertTrue(systemRows.isEmpty, "No system row for decode failure")
    }
}
