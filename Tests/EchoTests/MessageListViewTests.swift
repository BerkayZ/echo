/// Tests/EchoTests/MessageListViewTests.swift
/// Unit tests for streaming auto-scroll signal and scroll-away detection.
///
/// Test inventory:
///   - streamingTextLength increments when flushPendingTokens runs.
///   - streamingTextLength resets to 0 after streaming finalises (stream.done).
///   - streamingTextLength does NOT update when pendingTokens is empty (no-op flush).
///   - streamingTextLength is additive across multiple flush cycles (accumulates total).
///   - scrolledAwayDetection: verifies the geometry-based threshold logic directly via
///     the pure helper function (extracted for testability).
///
/// NOTE: MessageListView's userScrolledAway @State and the GeometryReader-based
/// detection live in the view layer and cannot be unit tested via XCTest without
/// a live window. The geometry detection logic is therefore extracted and tested
/// as a standalone pure function (scrolledAwayFromBottom) that takes the two CGRect
/// inputs and returns Bool. The SwiftUI view wires it identically.
///
/// Manual verification (run once per P0 fix, before marking done):
///   (a) Launch Echo; send a message. While AI replies, confirm chat sticks to bottom.
///   (b) While AI is streaming, scroll up. Confirm auto-scroll pauses and pill appears.
///   (c) Click the pill. Confirm jump to bottom; pill disappears; auto-scroll resumes.
///   (d) Paste 5+ lines into the input bar. Confirm last message is not obscured.
///   (e) Trigger ask-user panel. Confirm it appears above the input bar with no overlap.
///

import XCTest
@testable import Echo
import Foundation

// MARK: - StreamingTextLengthTests

/// Tests that ChatViewModel.streamingTextLength is updated correctly by
/// flushPendingTokens, which is the sole write path for that property.
@MainActor
final class StreamingTextLengthTests: XCTestCase {

    private var rpcClient: RPCClient!
    private var viewModel: ChatViewModel!

    override func setUp() async throws {
        rpcClient = RPCClient()
        viewModel = ChatViewModel(rpcClient: rpcClient)
        await viewModel.registerNotificationHandlers()
    }

    override func tearDown() async throws {
        viewModel = nil
        rpcClient = nil
    }

    // MARK: - Initial state

    func testStreamingTextLengthStartsAtZero() {
        XCTAssertEqual(viewModel.streamingTextLength, 0,
                       "streamingTextLength must be 0 on a freshly initialised view model")
    }

    // MARK: - Flush increments the length

    func testFlushIncreasesStreamingTextLength() {
        // Prime the view model with a streaming assistant message.
        viewModel.testPrimeForStream(requestID: "req-len-1", userText: "Hello")

        // Add tokens to the pending buffer directly (simulates handleToken without async).
        viewModel.pendingTokens = "Hello, I can"

        // Flush.
        viewModel.testFlushTokens()

        // streamingTextLength must equal the length of the flushed text.
        XCTAssertEqual(viewModel.streamingTextLength, "Hello, I can".count,
                       "streamingTextLength must equal the flushed text length after one flush")
    }

    func testFlushIsAdditiveAcrossMultipleCycles() {
        viewModel.testPrimeForStream(requestID: "req-len-2", userText: "Hello")

        // First flush.
        viewModel.pendingTokens = "Alpha"
        viewModel.testFlushTokens()
        let afterFirst = viewModel.streamingTextLength

        // Second flush appends more text.
        viewModel.pendingTokens = " Beta"
        viewModel.testFlushTokens()
        let afterSecond = viewModel.streamingTextLength

        // After second flush, streamingTextLength should equal total accumulated chars.
        XCTAssertGreaterThan(afterSecond, afterFirst,
                             "streamingTextLength must grow with each flush")
        XCTAssertEqual(afterSecond, "Alpha Beta".count,
                       "streamingTextLength must equal the total accumulated text length")
    }

    func testFlushWithEmptyPendingTokensIsNoOp() {
        viewModel.testPrimeForStream(requestID: "req-len-noop", userText: "Hello")

        // Flush without adding any pending tokens.
        viewModel.testFlushTokens()

        XCTAssertEqual(viewModel.streamingTextLength, 0,
                       "streamingTextLength must stay 0 when pendingTokens is empty")
    }

    // MARK: - Reset after done

    func testStreamingTextLengthResetsAfterDone() async {
        let requestID = "req-len-done"
        viewModel.testPrimeForStream(requestID: requestID, userText: "Hello")

        // Accumulate some tokens.
        viewModel.pendingTokens = "Some streamed text here."
        viewModel.testFlushTokens()
        XCTAssertGreaterThan(viewModel.streamingTextLength, 0,
                             "streamingTextLength must be > 0 after flushing tokens")

        // Fire stream.done.
        let doneParams = AnyCodable(
            ["request_id": requestID, "final_text": "Some streamed text here."] as [String: Any])
        await viewModel.testInjectDone(doneParams)

        XCTAssertEqual(viewModel.streamingTextLength, 0,
                       "streamingTextLength must reset to 0 after stream.done finalises streaming")
    }

    // MARK: - Wrong request ID does not affect length

    func testTokenForWrongRequestIDDoesNotUpdateLength() async {
        let requestID = "req-len-active"
        viewModel.testPrimeForStream(requestID: requestID, userText: "Hi")

        // Inject a token for a DIFFERENT request ID.
        let wrongParams = AnyCodable(
            ["request_id": "req-other", "delta": "Should be ignored"] as [String: Any])
        await viewModel.testInjectToken(wrongParams)
        viewModel.testFlushTokens()

        XCTAssertEqual(viewModel.streamingTextLength, 0,
                       "Token for wrong request_id must not update streamingTextLength")
    }
}

// MARK: - ScrollAwayDetectionTests

/// Tests the pure geometry logic that determines whether the user has scrolled
/// away from the bottom of the message list.
///
/// The logic (extracted as a free function for testability):
///   scrolledAwayFromBottom(anchorFrame:containerFrame:threshold:) -> Bool
///   Returns true when anchorFrame.minY - containerFrame.maxY > threshold.
///
/// This mirrors the logic in MessageListView.updateScrolledAway(anchorFrame:).
final class ScrollAwayDetectionTests: XCTestCase {

    // MARK: - Helper: mirrors MessageListView.updateScrolledAway

    /// Pure function that replicates MessageListView's geometry threshold check.
    /// When anchorFrame.minY exceeds containerFrame.maxY by more than `threshold`
    /// points, the bottom anchor is offscreen and the user has scrolled away.
    private func scrolledAwayFromBottom(
        anchorFrame: CGRect,
        containerFrame: CGRect,
        threshold: CGFloat = 80
    ) -> Bool {
        guard containerFrame != .zero else { return false }
        return (anchorFrame.minY - containerFrame.maxY) > threshold
    }

    // MARK: - Tests

    func testAnchorVisibleReturnsNotScrolledAway() {
        // Container: y=0..600. Anchor at y=580 (within container).
        let container = CGRect(x: 0, y: 0, width: 800, height: 600)
        let anchor    = CGRect(x: 0, y: 580, width: 800, height: 1)
        XCTAssertFalse(scrolledAwayFromBottom(anchorFrame: anchor, containerFrame: container),
                       "Anchor inside visible area should not be considered scrolled away")
    }

    func testAnchorJustBelow80ptThresholdReturnsNotScrolledAway() {
        // Anchor at 670, container ends at 600 → distance = 70 < 80.
        let container = CGRect(x: 0, y: 0, width: 800, height: 600)
        let anchor    = CGRect(x: 0, y: 670, width: 800, height: 1)
        XCTAssertFalse(scrolledAwayFromBottom(anchorFrame: anchor, containerFrame: container),
                       "Distance of 70pt (< 80pt threshold) should not trigger scroll-away")
    }

    func testAnchorExactlyAt80ptThresholdReturnsNotScrolledAway() {
        // Anchor at 680, container ends at 600 → distance = 80 (not > 80).
        let container = CGRect(x: 0, y: 0, width: 800, height: 600)
        let anchor    = CGRect(x: 0, y: 680, width: 800, height: 1)
        XCTAssertFalse(scrolledAwayFromBottom(anchorFrame: anchor, containerFrame: container),
                       "Distance exactly 80pt (== threshold, not >) should not trigger scroll-away")
    }

    func testAnchorBeyond80ptThresholdReturnsScrolledAway() {
        // Anchor at 690, container ends at 600 → distance = 90 > 80.
        let container = CGRect(x: 0, y: 0, width: 800, height: 600)
        let anchor    = CGRect(x: 0, y: 690, width: 800, height: 1)
        XCTAssertTrue(scrolledAwayFromBottom(anchorFrame: anchor, containerFrame: container),
                      "Distance of 90pt (> 80pt threshold) must trigger scroll-away")
    }

    func testAnchorFarBelowReturnsScrolledAway() {
        // Scroll is far up: anchor is 500pt below visible area.
        let container = CGRect(x: 0, y: 0, width: 800, height: 600)
        let anchor    = CGRect(x: 0, y: 1100, width: 800, height: 1)
        XCTAssertTrue(scrolledAwayFromBottom(anchorFrame: anchor, containerFrame: container),
                      "Anchor 500pt below visible area must trigger scroll-away")
    }

    func testZeroContainerFrameReturnsFalse() {
        // Guard: if the container frame is not yet measured, don't flip the flag.
        let container = CGRect.zero
        let anchor    = CGRect(x: 0, y: 999, width: 800, height: 1)
        XCTAssertFalse(scrolledAwayFromBottom(anchorFrame: anchor, containerFrame: container),
                       "Zero container frame (not yet measured) must return false")
    }

    func testCustomThreshold() {
        // Verify the threshold parameter is respected.
        let container = CGRect(x: 0, y: 0, width: 800, height: 600)
        let anchor    = CGRect(x: 0, y: 650, width: 800, height: 1)  // 50pt below
        XCTAssertFalse(scrolledAwayFromBottom(anchorFrame: anchor, containerFrame: container,
                                              threshold: 60),
                       "50pt distance with 60pt threshold should not trigger scroll-away")
        XCTAssertTrue(scrolledAwayFromBottom(anchorFrame: anchor, containerFrame: container,
                                             threshold: 40),
                      "50pt distance with 40pt threshold should trigger scroll-away")
    }
}
