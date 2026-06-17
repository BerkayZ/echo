/// UI/ChatWindow/AskUserCoordinator.swift
/// Bridges the ``ui.ask_user`` RPC to the slide-up panel and handles
/// crash-recovery tear-down.
///
/// ``ui.ask_user`` is a fully-idle blocking RPC. When the brain calls it:
/// 1. The RPC handler calls ``ask(params:requestID:)``.
/// 2. ``ask()`` stores a ``CheckedContinuation`` in ``pending`` and publishes
///    ``pending`` so the panel appears.
/// 3. The call suspends until the panel calls ``submit(_:)``.
/// 4. ``submit()`` resumes the continuation; ``pending`` is cleared; the panel
///    dismisses itself (observing ``pending == nil``).
///
/// Crash recovery:
/// - Brain crashes mid-wait: ``BrainProcess`` supervisor calls
///     ``cancelOnBrainDied()``, which resumes the continuation with
///     ``RPCClientError.connectionClosed`` and clears ``pending``.
///     The user sees the standard "brain connection lost" banner.
/// - Swift crashes mid-wait: Echo is dead; no in-process recovery needed.
///
/// Concurrency: if ``ask()`` is called while ``pending != nil``, it throws
/// ``RPCError(code: -32603)`` rather than overwriting the existing continuation.

import Foundation
import SwiftUI

// MARK: - PendingAskUser

/// Represents an in-flight ``ui.ask_user`` request waiting for user input.
/// The panel view observes ``AskUserCoordinator.pending`` and shows the
/// slide-up panel whenever this is non-nil.
struct PendingAskUser: Identifiable, Sendable {
    /// Stable identifier for the SwiftUI `.sheet` / `.overlay` binding.
    let id: UUID
    /// The RPC request id from the caller.  Used by ``cancelOnBrainDied()``
    /// to correlate which in-flight request to cancel.
    let requestID: String
    /// The validated params sent by the brain.
    let params: UIAskUserParams
    /// Called by the panel view when the user submits a value.
    let completion: @MainActor @Sendable (UIAskUserResult) -> Void
}

// MARK: - AskUserCoordinator

/// Coordinates the ``ui.ask_user`` RPC with the slide-up panel.
///
/// Thread safety: ``@MainActor`` - all mutations run on the main thread.
/// Lifetime: one shared instance per app session, held by ``AppDelegate``
/// and injected into the environment for the panel view and the RPC handler.
@MainActor
final class AskUserCoordinator: ObservableObject {

    // MARK: Published state (observed by the panel view)

    /// Non-nil while a ``ui.ask_user`` request is in flight.
    /// The panel shows when this is non-nil and dismisses when it returns to nil.
    @Published var pending: PendingAskUser?

    // MARK: Private

    /// The stored continuation for the currently in-flight ask.
    /// Guarded by the ``@MainActor`` isolation - only one task accesses it.
    private var continuation: CheckedContinuation<UIAskUserResult, Error>?

    // MARK: - API: RPC handler entry point

    /// Called by the ``ui.ask_user`` RPC handler.
    ///
    /// Suspends until the panel calls ``submit(_:)`` or until
    /// ``cancelOnBrainDied()`` is called by the brain supervisor.
    ///
    /// - Parameters:
    /// - params:    The validated ``UIAskUserParams`` from the brain.
    /// - requestID: The RPC request id (used for cancellation correlation).
    /// - Returns:     A ``UIAskUserResult`` with the user's answer.
    /// - Throws:      ``RPCError`` (code -32603) if another ask is already
    ///                in flight. ``RPCClientError.connectionClosed`` if the
    ///                brain died while the panel was showing.
    func ask(params: UIAskUserParams, requestID: String) async throws -> UIAskUserResult {
        // Defensive guard: turns are serialized so this should rarely fire.
        // Return -32603 rather than overwriting the existing continuation
        // (which would leak and never resume).
        guard pending == nil else {
            throw RPCError(
                code: RPCError.internalError,
                message: "ask_user already in flight",
                data: nil
            )
        }

        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation

            // Build the pending record and publish it; the panel view
            // observes this and presents itself.
            let record = PendingAskUser(
                id: UUID(),
                requestID: requestID,
                params: params,
                completion: { [weak self] result in
                    self?.complete(result)
                }
            )
            self.pending = record
        }
    }

    // MARK: - API: panel submission point

    /// Called by the panel view when the user submits a value.
    ///
    /// - Parameter value: The user-entered string (or chosen option).
    func submit(_ value: String) {
        complete(UIAskUserResult(value: value, cancelled: false))
    }

    // MARK: - API: brain-died cancellation

    /// Called by the brain supervisor when the brain process dies.
    ///
    /// Resumes the pending continuation with ``RPCClientError.connectionClosed``
    /// so the in-flight RPC rejects cleanly. Clears ``pending`` so the panel
    /// dismisses. Safe to call when no ask is in flight (no-op).
    func cancelOnBrainDied() {
        guard let cont = continuation else { return }
        pending = nil
        continuation = nil
        cont.resume(throwing: RPCClientError.connectionClosed)
    }

    // MARK: - Private completion

    private func complete(_ result: UIAskUserResult) {
        guard let cont = continuation else { return }
        pending = nil
        continuation = nil
        cont.resume(returning: result)
    }
}
