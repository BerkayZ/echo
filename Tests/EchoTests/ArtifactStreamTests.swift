/// Tests/EchoTests/ArtifactStreamTests.swift
/// Unit tests for ChatViewModel artifact stream handling.
///
/// Covers:
///   - Artifact mid-stream splits the current assistant message.
///   - No leading bubble when artifact arrives before any tokens.
///   - Revision replaces in place (same artifact_id).
///   - Unknown request_id is silently dropped.
///   - Late arrival within 5s is accepted (after stream.done).
///   - Late arrival after new turn is dropped (new turn evicts old ids).
///   - Multiple distinct artifact_ids produce multiple cards.
///
/// Uses the established ChatViewModel test pattern (real RPCClient, testInject*
/// extension wrappers) consistent with ChatViewModelTests.swift.

import XCTest
@testable import Echo
import Foundation

// MARK: - ArtifactStreamTests

@MainActor
final class ArtifactStreamTests: XCTestCase {

    private var rpcClient: RPCClient!
    private var viewModel: ChatViewModel!

    private let validUUID  = "550e8400-e29b-41d4-a716-446655440000"
    private let validUUID2 = "660e8400-e29b-41d4-a716-446655440001"

    override func setUp() async throws {
        rpcClient = RPCClient()
        viewModel = ChatViewModel(rpcClient: rpcClient)
        await viewModel.registerNotificationHandlers()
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
        title: String = "My Chart"
    ) -> AnyCodable {
        AnyCodable([
            "request_id":     requestID,
            "artifact_id":    artifactID,
            "schema_version": 1,
            "mime":           "text/html",
            "title":          title,
            "html":           "<html><body>chart</body></html>",
        ] as [String: Any])
    }

    private func tokenParams(requestID: String = "req-1", delta: String = "Hello") -> AnyCodable {
        AnyCodable(["request_id": requestID, "delta": delta] as [String: Any])
    }

    private func doneParams(requestID: String = "req-1") -> AnyCodable {
        AnyCodable(["request_id": requestID, "final_text": ""] as [String: Any])
    }

    private var artifactMessages: [ChatMessage] {
        viewModel.messages.filter { if case .artifact = $0 { return true }; return false }
    }

    private var hasArtifact: Bool { !artifactMessages.isEmpty }

    // MARK: - A.2.1: split rule mid-stream

    /// When stream.artifact arrives while tokens are flowing, the current
    /// assistant message is frozen and a new continuation is opened.
    func testArtifactMidStreamSplitsAssistantMessage() async throws {
        // Prime: assistant message with text already accumulated.
        viewModel.messages.append(.assistant(id: UUID(), text: "Hello, ", isStreaming: true))
        viewModel.streamingMessageIndex = viewModel.messages.count - 1

        // Inject a token (adds to pendingTokens), then flush to messages.
        await viewModel.testInjectToken(tokenParams(delta: "world"))
        viewModel.testFlushTokens()

        // Inject artifact.
        await viewModel.testInjectArtifact(artifactParams())

        let msgs = viewModel.messages
        XCTAssertGreaterThanOrEqual(msgs.count, 3,
            "After split: should have [frozen-assistant, artifact, continuation-assistant]")

        // The message two before the end should be the frozen assistant.
        let beforeArtifact = msgs[msgs.count - 3]
        if case .assistant(_, let text, let isStreaming) = beforeArtifact {
            XCTAssertFalse(isStreaming, "Pre-artifact assistant must be frozen (isStreaming=false)")
            XCTAssertTrue(text.contains("Hello"),
                "Pre-artifact assistant text must contain accumulated tokens")
        } else {
            XCTFail("Expected frozen assistant message before the artifact card")
        }

        // The message before the end should be the artifact card.
        let artifactMsg = msgs[msgs.count - 2]
        if case .artifact(_, let reqID, let artID, _) = artifactMsg {
            XCTAssertEqual(reqID, "req-1")
            XCTAssertEqual(artID, validUUID)
        } else {
            XCTFail("Expected artifact card as penultimate message")
        }

        // The last message should be the new continuation.
        let continuation = msgs.last!
        if case .assistant(_, _, let isStreaming) = continuation {
            XCTAssertTrue(isStreaming, "Continuation assistant must be streaming")
        } else {
            XCTFail("Expected streaming continuation assistant as last message")
        }
    }

    /// I-1: artifact before any tokens → no leading assistant bubble.
    func testArtifactBeforeAnyTokensCreatesNoLeadingBubble() async throws {
        // No existing messages; no streaming assistant yet.
        // streamingMessageIndex is nil.
        XCTAssertNil(viewModel.streamingMessageIndex)

        await viewModel.testInjectArtifact(artifactParams())

        let msgs = viewModel.messages
        // First message should be the artifact (or continuation assistant).
        // There must be no empty assistant bubble before the artifact.
        let firstIsAssistantWithText = msgs.first.map { msg -> Bool in
            if case .assistant(_, let text, _) = msg, text.isEmpty { return true }
            return false
        } ?? false
        XCTAssertFalse(firstIsAssistantWithText,
            "I-1: No empty leading assistant bubble should be created before artifact")
        XCTAssertTrue(hasArtifact, "Artifact card must be present")
    }

    // MARK: - Revision semantics (same artifact_id → replace in place)

    func testRevisionReplacesArtifactInPlace() async throws {
        await viewModel.testInjectArtifact(artifactParams(title: "Version 1"))

        let revisedParams = AnyCodable([
            "request_id":     "req-1",
            "artifact_id":    validUUID,
            "schema_version": 1,
            "mime":           "text/html",
            "title":          "Version 2",
            "html":           "<html><body>updated</body></html>",
        ] as [String: Any])
        await viewModel.testInjectArtifact(revisedParams)

        // Only one artifact card must exist.
        XCTAssertEqual(artifactMessages.count, 1,
            "Revision must replace existing artifact, not insert a second card")

        if case .artifact(_, _, _, let params) = artifactMessages.first {
            XCTAssertEqual(params.title, "Version 2",
                "Artifact card title must reflect the revision")
        }
    }

    /// Revision does NOT trigger the split rule (position unchanged).
    func testRevisionDoesNotAddMoreMessages() async throws {
        // Prime with one existing message.
        viewModel.messages.append(.assistant(id: UUID(), text: "Intro", isStreaming: false))

        await viewModel.testInjectArtifact(artifactParams(title: "V1"))
        let countAfterInsert = viewModel.messages.count

        await viewModel.testInjectArtifact(artifactParams(title: "V2"))
        let countAfterRevision = viewModel.messages.count

        XCTAssertEqual(countAfterRevision, countAfterInsert,
            "Revision must not add new messages — only replace in place")
    }

    // MARK: - F8: unknown request_id dropped

    func testUnknownRequestIDDroppedSilently() async throws {
        await viewModel.testInjectArtifact(artifactParams(requestID: "req-unknown"))
        XCTAssertFalse(hasArtifact, "Artifact with unknown request_id must be silently dropped")
        let systemRows = viewModel.messages.filter {
            if case .system = $0 { return true }; return false
        }
        XCTAssertTrue(systemRows.isEmpty, "No system row expected for unknown request_id")
    }

    // MARK: - F8: late arrival within 5s is accepted

    /// After stream.done, the request_id stays in activeRequestIDs.
    /// An artifact arriving within the 5-second window must be accepted.
    func testLateArrivalWithin5sAccepted() async throws {
        // Inject done - starts the 5s late-arrival window timer.
        await viewModel.testInjectDone(doneParams())

        // Fire artifact immediately after done (within the window).
        await viewModel.testInjectArtifact(artifactParams())

        XCTAssertTrue(hasArtifact,
            "Artifact arriving within 5s after stream.done must be accepted")
    }

    // MARK: - F8: late arrival after new turn dropped

    /// When a new turn starts, all previous request_ids are evicted.
    /// An artifact for the old turn must be dropped.
    func testLateArrivalAfterNewTurnDropped() async throws {
        // Simulate new turn start: evict old ids and register new one.
        await viewModel.testInjectDone(doneParams(requestID: "req-1"))

        // New turn evicts req-1.
        viewModel.activeRequestIDs.removeAll()
        viewModel.activeRequestIDs.insert("req-2")
        viewModel.activeRequestID = "req-2"

        // Old turn artifact must be rejected.
        await viewModel.testInjectArtifact(artifactParams(requestID: "req-1"))

        XCTAssertFalse(hasArtifact,
            "F8: artifact for prior turn must be dropped after new turn starts")
    }

    // MARK: - I-2: multiple distinct artifacts per turn

    func testMultipleDistinctArtifactsEachGetOwnCard() async throws {
        await viewModel.testInjectArtifact(artifactParams(artifactID: validUUID, title: "Chart 1"))
        await viewModel.testInjectArtifact(artifactParams(artifactID: validUUID2, title: "Chart 2"))

        XCTAssertEqual(artifactMessages.count, 2,
            "I-2: Two artifacts with distinct artifact_ids must produce two independent cards")
    }
}
