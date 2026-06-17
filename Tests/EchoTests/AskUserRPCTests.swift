/// Tests/EchoTests/AskUserRPCTests.swift
/// Swift-side tests for the ui.ask_user RPC.
///
/// Test inventory:
///
///   testValidTextParams
///     UIAskUserParams with kind="text" decodes cleanly and passes validate().
///
///   testValidMultilineParams
///     UIAskUserParams with kind="multiline" decodes cleanly and passes validate().
///
///   testValidChoiceParams
///     UIAskUserParams with kind="choice" and valid choices passes validate().
///
///   testMalformedKindRejected
///     UIAskUserParams.validate() throws ValidationError.invalidKind for an
///     unrecognised kind value.
///
///   testChoiceMissingChoices_Rejected
///     kind="choice" with choices=nil throws choicesRequiredForChoice (-32602).
///
///   testChoiceTooFew_Rejected
///     choices with only 1 entry throws choicesCountOutOfRange.
///
///   testChoiceTooMany_Rejected
///     choices with 7 entries throws choicesCountOutOfRange.
///
///   testChoiceWithDuplicates_Rejected
///     Duplicate entries in choices throws choicesDuplicates.
///
///   testNonChoiceWithChoices_Rejected
///     kind="text" with non-nil choices throws choicesForbiddenForKind.
///
///   testDefaultNotInChoices_Rejected
///     kind="choice" where default is not in choices throws defaultNotInChoices.
///
///   testDefaultInChoices_Accepted
///     kind="choice" where default is in choices passes validate().
///
///   testPromptTooLong_Rejected
///     prompt with 2001 characters throws promptTooLong.
///
///   testChoiceEntryTooLong_Rejected
///     A choice entry exceeding 120 characters throws choiceEntryTooLong.
///
///   testMultipleInflightRejected
///     Calling ask() a second time while a first is pending throws RPCError(-32603).
///
///   testBrainDiedCancelsCoordinator
///     cancelOnBrainDied() resumes the pending ask() with an error and clears pending.
///
///   testSubmitResolvesAsk
///     submit(_:) resumes the pending ask() with the submitted value.

import XCTest
@testable import Echo
import Foundation

// MARK: - UIAskUserParams validation tests

final class UIAskUserParamsValidationTests: XCTestCase {

    func testValidTextParams() throws {
        let p = UIAskUserParams(
            prompt: "What is your name?",
            kind: "text",
            choices: nil,
            placeholder: "Enter your name",
            default: nil
        )
        XCTAssertNoThrow(try p.validate())
    }

    func testValidMultilineParams() throws {
        let p = UIAskUserParams(
            prompt: "Describe your issue",
            kind: "multiline",
            choices: nil,
            placeholder: "Type here…",
            default: "Previous input"
        )
        XCTAssertNoThrow(try p.validate())
    }

    func testValidChoiceParams() throws {
        let p = UIAskUserParams(
            prompt: "Choose an option",
            kind: "choice",
            choices: ["Option A", "Option B", "Option C"],
            placeholder: nil,
            default: "Option A"
        )
        XCTAssertNoThrow(try p.validate())
    }

    func testMalformedKindRejected() {
        let p = UIAskUserParams(
            prompt: "What?",
            kind: "dropdown",  // invalid
            choices: nil,
            placeholder: nil,
            default: nil
        )
        XCTAssertThrowsError(try p.validate()) { error in
            guard case UIAskUserParams.ValidationError.invalidKind = error else {
                XCTFail("Expected invalidKind, got \(error)")
                return
            }
        }
    }

    func testChoiceMissingChoices_Rejected() {
        let p = UIAskUserParams(
            prompt: "Pick one",
            kind: "choice",
            choices: nil,  // required for choice kind
            placeholder: nil,
            default: nil
        )
        XCTAssertThrowsError(try p.validate()) { error in
            guard case UIAskUserParams.ValidationError.choicesRequiredForChoice = error else {
                XCTFail("Expected choicesRequiredForChoice, got \(error)")
                return
            }
        }
    }

    func testChoiceTooFew_Rejected() {
        let p = UIAskUserParams(
            prompt: "Only one option?",
            kind: "choice",
            choices: ["Lonely Option"],  // must have at least 2
            placeholder: nil,
            default: nil
        )
        XCTAssertThrowsError(try p.validate()) { error in
            guard case UIAskUserParams.ValidationError.choicesCountOutOfRange(let count) = error else {
                XCTFail("Expected choicesCountOutOfRange, got \(error)")
                return
            }
            XCTAssertEqual(count, 1)
        }
    }

    func testChoiceTooMany_Rejected() {
        let p = UIAskUserParams(
            prompt: "Too many",
            kind: "choice",
            choices: ["A", "B", "C", "D", "E", "F", "G"],  // 7 - max is 6
            placeholder: nil,
            default: nil
        )
        XCTAssertThrowsError(try p.validate()) { error in
            guard case UIAskUserParams.ValidationError.choicesCountOutOfRange(let count) = error else {
                XCTFail("Expected choicesCountOutOfRange, got \(error)")
                return
            }
            XCTAssertEqual(count, 7)
        }
    }

    func testChoiceWithDuplicates_Rejected() {
        let p = UIAskUserParams(
            prompt: "Duplicates",
            kind: "choice",
            choices: ["Yes", "No", "Yes"],  // duplicate "Yes"
            placeholder: nil,
            default: nil
        )
        XCTAssertThrowsError(try p.validate()) { error in
            guard case UIAskUserParams.ValidationError.choicesDuplicates = error else {
                XCTFail("Expected choicesDuplicates, got \(error)")
                return
            }
        }
    }

    func testNonChoiceWithChoices_Rejected() {
        let p = UIAskUserParams(
            prompt: "Text with choices",
            kind: "text",
            choices: ["A", "B"],  // forbidden for text kind
            placeholder: nil,
            default: nil
        )
        XCTAssertThrowsError(try p.validate()) { error in
            guard case UIAskUserParams.ValidationError.choicesForbiddenForKind = error else {
                XCTFail("Expected choicesForbiddenForKind, got \(error)")
                return
            }
        }
    }

    func testDefaultNotInChoices_Rejected() {
        let p = UIAskUserParams(
            prompt: "Pick one",
            kind: "choice",
            choices: ["A", "B"],
            placeholder: nil,
            default: "C"  // not in choices
        )
        XCTAssertThrowsError(try p.validate()) { error in
            guard case UIAskUserParams.ValidationError.defaultNotInChoices = error else {
                XCTFail("Expected defaultNotInChoices, got \(error)")
                return
            }
        }
    }

    func testDefaultInChoices_Accepted() throws {
        let p = UIAskUserParams(
            prompt: "Pick one",
            kind: "choice",
            choices: ["A", "B", "C"],
            placeholder: nil,
            default: "B"
        )
        XCTAssertNoThrow(try p.validate())
    }

    func testPromptTooLong_Rejected() {
        let longPrompt = String(repeating: "x", count: 2001)
        let p = UIAskUserParams(
            prompt: longPrompt,
            kind: "text",
            choices: nil,
            placeholder: nil,
            default: nil
        )
        XCTAssertThrowsError(try p.validate()) { error in
            guard case UIAskUserParams.ValidationError.promptTooLong(let count) = error else {
                XCTFail("Expected promptTooLong, got \(error)")
                return
            }
            XCTAssertEqual(count, 2001)
        }
    }

    func testChoiceEntryTooLong_Rejected() {
        let longEntry = String(repeating: "y", count: 121)
        let p = UIAskUserParams(
            prompt: "Pick one",
            kind: "choice",
            choices: ["OK", longEntry],
            placeholder: nil,
            default: nil
        )
        XCTAssertThrowsError(try p.validate()) { error in
            guard case UIAskUserParams.ValidationError.choiceEntryTooLong = error else {
                XCTFail("Expected choiceEntryTooLong, got \(error)")
                return
            }
        }
    }
}

// MARK: - AskUserCoordinator concurrency tests

@MainActor
final class AskUserCoordinatorTests: XCTestCase {

    func testSubmitResolvesAsk() async throws {
        let coordinator = AskUserCoordinator()
        let params = UIAskUserParams(
            prompt: "What is 2+2?",
            kind: "text",
            choices: nil,
            placeholder: nil,
            default: nil
        )

        // Start ask() in a background task.
        let askTask = Task { @MainActor in
            try await coordinator.ask(params: params, requestID: "req-1")
        }

        // Yield to allow ask() to suspend and publish pending.
        await Task.yield()

        XCTAssertNotNil(coordinator.pending, "pending must be non-nil after ask() suspends")

        // Simulate user submitting "4".
        coordinator.submit("4")

        let result = try await askTask.value
        XCTAssertEqual(result.value, "4")
        XCTAssertFalse(result.cancelled)
        XCTAssertNil(coordinator.pending, "pending must be nil after submit()")
    }

    func testBrainDiedCancelsCoordinator() async {
        let coordinator = AskUserCoordinator()
        let params = UIAskUserParams(
            prompt: "Are you there?",
            kind: "text",
            choices: nil,
            placeholder: nil,
            default: nil
        )

        let askTask = Task { @MainActor in
            try await coordinator.ask(params: params, requestID: "req-2")
        }

        await Task.yield()
        XCTAssertNotNil(coordinator.pending)

        // Simulate brain dying.
        coordinator.cancelOnBrainDied()

        do {
            _ = try await askTask.value
            XCTFail("ask() should have thrown after cancelOnBrainDied()")
        } catch RPCClientError.connectionClosed {
            // Expected: RPCClientError.connectionClosed (brain closed the pipe).
            XCTAssertNil(coordinator.pending, "pending must be nil after cancelOnBrainDied()")
        } catch {
            // Any other error is also acceptable (future: may be a typed brain-unhealthy error).
            XCTAssertNil(coordinator.pending, "pending must be nil after cancelOnBrainDied()")
        }
    }

    func testMultipleInflightRejected() async {
        let coordinator = AskUserCoordinator()
        let params = UIAskUserParams(
            prompt: "First question",
            kind: "text",
            choices: nil,
            placeholder: nil,
            default: nil
        )

        // Start the first ask (never resolved - it will hang until cleanup).
        let firstAskTask = Task { @MainActor in
            try await coordinator.ask(params: params, requestID: "req-3")
        }

        await Task.yield()
        XCTAssertNotNil(coordinator.pending)

        // Second ask while first is in-flight must throw -32603.
        let secondParams = UIAskUserParams(
            prompt: "Second question",
            kind: "text",
            choices: nil,
            placeholder: nil,
            default: nil
        )
        do {
            _ = try await coordinator.ask(params: secondParams, requestID: "req-4")
            XCTFail("Second concurrent ask() must throw")
        } catch let rpcError as RPCError {
            XCTAssertEqual(rpcError.code, RPCError.internalError,
                           "Expected -32603, got \(rpcError.code)")
        } catch {
            XCTFail("Expected RPCError, got \(error)")
        }

        // Clean up the first hanging task.
        firstAskTask.cancel()
        coordinator.cancelOnBrainDied()
    }

    func testCancelOnBrainDiedIsNoopWhenIdle() {
        let coordinator = AskUserCoordinator()
        // No ask() in flight - should be a no-op, not crash.
        XCTAssertNoThrow(coordinator.cancelOnBrainDied())
        XCTAssertNil(coordinator.pending)
    }
}
