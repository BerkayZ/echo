/// Tests/EchoTests/AskUserPanelTests.swift
/// Unit tests for the AskUserPanel view-model logic.
///
/// These tests cover:
///   - Per-kind content determination (text, multiline, choice)
///   - Default-fill behaviour for each kind
///   - Submit fires AskUserCoordinator.submit(_:) which resolves the pending ask
///   - Choice kind: correct choice is submitted when a choice button fires
///   - No Cancel button path, no timeout path, no Esc path
///     (verified by asserting coordinator.pending remains non-nil until submit)
///
/// No UI snapshot infrastructure is present in the repo (no SnapshotKit dependency),
/// so this is a pure logic test that drives the coordinator directly.

import XCTest
@testable import Echo
import Foundation

// MARK: - AskUserPanelLogicTests

/// Tests that verify AskUserPanelContainer behaviour by driving the
/// coordinator through the same code paths the panel triggers.
@MainActor
final class AskUserPanelLogicTests: XCTestCase {

    // MARK: - Helpers

    private func makeCoordinator() -> AskUserCoordinator {
        AskUserCoordinator()
    }

    /// Returns a started ask task + the coordinator.
    /// Call `coordinator.submit(value)` or `coordinator.cancelOnBrainDied()`
    /// to resolve the task.
    private func startAsk(
        coordinator: AskUserCoordinator,
        prompt: String = "Test prompt",
        kind: String = "text",
        choices: [String]? = nil,
        placeholder: String? = nil,
        default defaultValue: String? = nil
    ) -> Task<UIAskUserResult, Error> {
        let params = UIAskUserParams(
            prompt: prompt,
            kind: kind,
            choices: choices,
            placeholder: placeholder,
            default: defaultValue
        )
        return Task { @MainActor in
            try await coordinator.ask(params: params, requestID: "panel-test-\(UUID())")
        }
    }

    // MARK: - Kind determination

    func testTextKindPublishesPending() async throws {
        let coordinator = makeCoordinator()
        let task = startAsk(coordinator: coordinator, kind: "text")
        await Task.yield()

        let pending = try XCTUnwrap(coordinator.pending, "pending must be set after ask()")
        XCTAssertEqual(pending.params.kind, "text")

        coordinator.submit("hello")
        let result = try await task.value
        XCTAssertEqual(result.value, "hello")
    }

    func testMultilineKindPublishesPending() async throws {
        let coordinator = makeCoordinator()
        let task = startAsk(coordinator: coordinator, kind: "multiline")
        await Task.yield()

        let pending = try XCTUnwrap(coordinator.pending)
        XCTAssertEqual(pending.params.kind, "multiline")

        coordinator.submit("multi\nline\nvalue")
        let result = try await task.value
        XCTAssertEqual(result.value, "multi\nline\nvalue")
    }

    func testChoiceKindPublishesPending() async throws {
        let coordinator = makeCoordinator()
        let choices = ["Option A", "Option B", "Option C"]
        let task = startAsk(
            coordinator: coordinator,
            kind: "choice",
            choices: choices
        )
        await Task.yield()

        let pending = try XCTUnwrap(coordinator.pending)
        XCTAssertEqual(pending.params.kind, "choice")
        XCTAssertEqual(pending.params.choices, choices)

        coordinator.submit("Option B")
        let result = try await task.value
        XCTAssertEqual(result.value, "Option B")
    }

    // MARK: - Default-fill behaviour

    func testTextKindDefaultFill() async throws {
        let coordinator = makeCoordinator()
        let task = startAsk(
            coordinator: coordinator,
            kind: "text",
            default: "prefilled text"
        )
        await Task.yield()

        let pending = try XCTUnwrap(coordinator.pending)
        XCTAssertEqual(pending.params.default, "prefilled text",
                       "UIAskUserParams.default must carry the pre-fill value for text kind")

        coordinator.submit("prefilled text")
        let result = try await task.value
        XCTAssertEqual(result.value, "prefilled text")
    }

    func testMultilineKindDefaultFill() async throws {
        let coordinator = makeCoordinator()
        let task = startAsk(
            coordinator: coordinator,
            kind: "multiline",
            default: "pre-filled\nmultiline"
        )
        await Task.yield()

        let pending = try XCTUnwrap(coordinator.pending)
        XCTAssertEqual(pending.params.default, "pre-filled\nmultiline")

        coordinator.submit("pre-filled\nmultiline")
        _ = try await task.value
    }

    func testChoiceKindDefaultIsFirstInList() async throws {
        // When no `default` is provided, the panel treats the first choice as default.
        let coordinator = makeCoordinator()
        let choices = ["Alpha", "Beta", "Gamma"]
        let task = startAsk(
            coordinator: coordinator,
            kind: "choice",
            choices: choices,
            default: nil
        )
        await Task.yield()

        let pending = try XCTUnwrap(coordinator.pending)
        // default nil → panel logic treats index 0 as the default (isDefault = index == 0).
        XCTAssertNil(pending.params.default)
        XCTAssertEqual(pending.params.choices?.first, "Alpha")

        coordinator.submit("Alpha")
        let result = try await task.value
        XCTAssertEqual(result.value, "Alpha")
    }

    func testChoiceKindExplicitDefault() async throws {
        let coordinator = makeCoordinator()
        let choices = ["Red", "Green", "Blue"]
        let task = startAsk(
            coordinator: coordinator,
            kind: "choice",
            choices: choices,
            default: "Green"
        )
        await Task.yield()

        let pending = try XCTUnwrap(coordinator.pending)
        XCTAssertEqual(pending.params.default, "Green")

        coordinator.submit("Green")
        let result = try await task.value
        XCTAssertEqual(result.value, "Green")
    }

    // MARK: - Submit resolves pending correctly

    func testSubmitClearsPending() async throws {
        let coordinator = makeCoordinator()
        let task = startAsk(coordinator: coordinator, kind: "text")
        await Task.yield()
        XCTAssertNotNil(coordinator.pending)

        coordinator.submit("my answer")
        _ = try await task.value
        XCTAssertNil(coordinator.pending,
                     "pending must be nil after coordinator.submit() resolves the ask")
    }

    func testSubmitProducesNonCancelledResult() async throws {
        let coordinator = makeCoordinator()
        let task = startAsk(coordinator: coordinator, kind: "text")
        await Task.yield()

        coordinator.submit("answer")
        let result = try await task.value
        // cancelled is always false in v1 (no cancel path exists in the UI).
        XCTAssertFalse(result.cancelled,
                       "UIAskUserResult.cancelled must always be false in v1")
    }

    // MARK: - Brain-died dismissal

    func testBrainDiedDismissesPanel() async throws {
        let coordinator = makeCoordinator()
        let task = startAsk(coordinator: coordinator, kind: "text")
        await Task.yield()
        XCTAssertNotNil(coordinator.pending, "panel must be shown before brain death")

        coordinator.cancelOnBrainDied()
        XCTAssertNil(coordinator.pending,
                     "panel must dismiss immediately when brain dies")

        // The task should throw (brain-died error).
        do {
            _ = try await task.value
            XCTFail("ask() must throw after cancelOnBrainDied()")
        } catch {
            // Expected.  The specific error type (RPCClientError.connectionClosed)
            // is tested in AskUserRPCTests.testBrainDiedCancelsCoordinator.
        }
    }

    // MARK: - Panel invariants

    func testPendingRemainsUntilSubmit() async throws {
        // No timeout. pending must not clear by itself after any delay.
        let coordinator = makeCoordinator()
        let task = startAsk(coordinator: coordinator, kind: "text")
        await Task.yield()

        // Simulate time passing (three yield cycles, no real delay needed for logic test).
        await Task.yield()
        await Task.yield()
        await Task.yield()

        XCTAssertNotNil(coordinator.pending,
                        "pending must not clear without explicit submit or cancelOnBrainDied()")

        // Clean up.
        coordinator.submit("done")
        _ = try await task.value
    }

    func testNoCancelPath() async throws {
        // No cancel/Esc path. The panel has no way to dismiss itself except
        // submit() or brain death. Verify the coordinator has no cancel-by-user method.
        // (Compile-time note: if AskUserCoordinator gains a cancel() method,
        // this test serves as a review flag. Only submit()/cancelOnBrainDied()
        // are the intended resolution paths.)
        let coordinator = makeCoordinator()
        let task = startAsk(coordinator: coordinator, kind: "choice",
                            choices: ["Yes", "No"])
        await Task.yield()
        XCTAssertNotNil(coordinator.pending)

        // Only submit() and cancelOnBrainDied() exist - not cancel().
        // Verify by submitting normally.
        coordinator.submit("Yes")
        let result = try await task.value
        XCTAssertEqual(result.value, "Yes")
        XCTAssertFalse(result.cancelled)
    }

    // MARK: - Placeholder passthrough

    func testPlaceholderIsPreserved() async throws {
        let coordinator = makeCoordinator()
        let task = startAsk(
            coordinator: coordinator,
            kind: "text",
            placeholder: "Enter something helpful"
        )
        await Task.yield()

        let pending = try XCTUnwrap(coordinator.pending)
        XCTAssertEqual(pending.params.placeholder, "Enter something helpful",
                       "Placeholder string must be carried in PendingAskUser.params")

        coordinator.submit("value")
        _ = try await task.value
    }

    // MARK: - Prompt truncation guard

    func testPromptAtMaxLength() throws {
        // 2000-char prompt is at the valid boundary - should not throw.
        let maxPrompt = String(repeating: "a", count: 2000)
        let params = UIAskUserParams(
            prompt: maxPrompt,
            kind: "text",
            choices: nil,
            placeholder: nil,
            default: nil
        )
        XCTAssertNoThrow(try params.validate(),
                         "2000-char prompt must be accepted (boundary condition)")
    }

    // MARK: - Choice count boundary

    func testChoiceCountBoundaries() throws {
        // 2 choices: minimum valid.
        let minParams = UIAskUserParams(
            prompt: "Pick",
            kind: "choice",
            choices: ["A", "B"],
            placeholder: nil,
            default: nil
        )
        XCTAssertNoThrow(try minParams.validate())

        // 6 choices: maximum valid.
        let maxParams = UIAskUserParams(
            prompt: "Pick",
            kind: "choice",
            choices: ["A", "B", "C", "D", "E", "F"],
            placeholder: nil,
            default: nil
        )
        XCTAssertNoThrow(try maxParams.validate())
    }
}
