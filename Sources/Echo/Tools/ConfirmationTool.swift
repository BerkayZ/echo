/// Tools/ConfirmationTool.swift
/// Swift-side handler for the ``ui.ask_user`` RPC.
///
/// ``ui.confirm`` is handled by ActionGate.
/// ``ui.ask_user`` is handled here, routed through ``AskUserCoordinator``.
///
/// ## Handler behaviour
/// 1. Decode and validate ``UIAskUserParams``; return -32602 on any violation.
/// 2. Dispatch to ``AskUserCoordinator.ask(params:requestID:)`` and await its result.
/// 3. Encode and return ``UIAskUserResult``.
///
/// ## Coordinator lifetime
/// The ``AskUserCoordinator`` is a ``@MainActor`` singleton held by ``AppDelegate``.
/// The handler captures a weak reference to avoid a retain cycle.
/// If the coordinator is nil (e.g., in tests that do not inject one), the handler
/// returns -32603 "no coordinator".

import Foundation

// MARK: - ConfirmationTool

final class ConfirmationTool: @unchecked Sendable {

    // MARK: - Dependencies

    /// Weak reference to the coordinator so the handler does not extend its
    /// lifetime beyond the app session.
    private weak var coordinator: AskUserCoordinator?

    // MARK: - Init

    init(coordinator: AskUserCoordinator? = nil) {
        self.coordinator = coordinator
    }

    // MARK: - Handler factory

    /// Build the ``RPCRequestHandler`` for ``ui.ask_user``.
    ///
    /// Wire this into ``ToolRegistry`` via:
    /// ``client.onRequest("ui.ask_user", handler: confirmationTool.makeAskUserHandler(actionGate: …, eventLog: …))``.
    ///
    /// Every tool invocation is logged to events.db. ActionGate is wired through
    /// for signature symmetry; the actionGate parameter is reserved for future
    /// per-turn-cap enforcement without a further breaking change.
    func makeAskUserHandler(
        actionGate: ActionGate,
        eventLog: EventLog
    ) -> RPCRequestHandler {
        // Capture coordinator weakly so the closure does not extend its lifetime.
        let weakCoordinator = coordinator
        return { [weak self] params -> AnyCodable? in
            guard let self else {
                throw RPCError(code: RPCError.internalError, message: "ConfirmationTool deallocated", data: nil)
            }
            return try await self.handleAskUser(
                params: params,
                coordinator: weakCoordinator,
                actionGate: actionGate,
                eventLog: eventLog
            )
        }
    }

    // MARK: - Private handler body

    private func handleAskUser(
        params rawParams: AnyCodable?,
        coordinator: AskUserCoordinator?,
        actionGate: ActionGate,
        eventLog: EventLog
    ) async throws -> AnyCodable? {
        // --- Decode params ---
        guard let dict = rawParams?.dictionaryValue else {
            throw RPCError(
                code: RPCError.invalidParams,
                message: "ui.ask_user: params must be an object",
                data: nil
            )
        }

        // Extract required fields.
        guard let prompt = dict["prompt"]?.stringValue, !prompt.isEmpty else {
            throw RPCError(
                code: RPCError.invalidParams,
                message: "ui.ask_user: missing or empty 'prompt' field",
                data: nil
            )
        }
        guard let kind = dict["kind"]?.stringValue else {
            throw RPCError(
                code: RPCError.invalidParams,
                message: "ui.ask_user: missing 'kind' field",
                data: nil
            )
        }

        // Extract optional fields.
        let choicesAny = dict["choices"]
        var choices: [String]? = nil
        if let arr = choicesAny?.value as? [AnyCodable] {
            choices = arr.compactMap { $0.stringValue }
        } else if let arr = choicesAny?.value as? [String] {
            choices = arr
        }

        let placeholder = dict["placeholder"]?.stringValue
        let defaultValue = dict["default"]?.stringValue

        // Build typed struct and validate.
        let askParams = UIAskUserParams(
            prompt: prompt,
            kind: kind,
            choices: choices,
            placeholder: placeholder,
            default: defaultValue
        )

        do {
            try askParams.validate()
        } catch {
            throw RPCError(
                code: RPCError.invalidParams,
                message: "ui.ask_user: invalid params: \(error)",
                data: nil
            )
        }

        // --- Coordinator check ---
        guard let coord = coordinator else {
            throw RPCError(
                code: RPCError.internalError,
                message: "ui.ask_user: no AskUserCoordinator available",
                data: nil
            )
        }

        // Extract the RPC request id for correlation.
        // The id is not available from inside the handler closure directly;
        // a best-effort string is used for logging. The real request_id from
        // the RPC frame is the coordinator's ``requestID`` field.
        let requestID = dict["_rpc_request_id"]?.stringValue ?? "unknown"

        // Extract turn_id for audit-row correlation.
        let turnId: String? = {
            guard let t = dict["turn_id"]?.stringValue, !t.isEmpty else { return nil }
            return t
        }()

        // Build a short, redaction-safe args summary for the audit row.
        // Do not log the user's answer body; it may contain sensitive
        // input (passwords, codes). Log the kind + truncated prompt only;
        // the result row records the answer LENGTH, never the content.
        let promptSummary = prompt.prefix(120)
        let argsSummary = "kind=\(kind); prompt=\(promptSummary)"

        // --- Dispatch to coordinator ---
        let result: UIAskUserResult
        do {
            result = try await coord.ask(params: askParams, requestID: requestID)
        } catch let rpcErr as RPCError {
            // Audit the failure row before re-throwing.
            let errRow = EventRow(
                turnId: turnId,
                tool: "ui.ask_user",
                argsSummary: argsSummary,
                resultSummary: nil,
                userConfirmed: 0,
                outcome: "error",
                reason: "rpc_error_\(rpcErr.code)"
            )
            _ = try? await eventLog.append(event: errRow)
            throw rpcErr
        } catch {
            // Transport errors (RPCClientError.brainUnhealthy or similar).
            let errRow = EventRow(
                turnId: turnId,
                tool: "ui.ask_user",
                argsSummary: argsSummary,
                resultSummary: nil,
                userConfirmed: 0,
                outcome: "error",
                reason: "coordinator_error"
            )
            _ = try? await eventLog.append(event: errRow)
            throw RPCError(
                code: RPCError.internalError,
                message: "ui.ask_user: coordinator error: \(error)",
                data: nil
            )
        }

        // Audit success row.
        // resultSummary records only the answer LENGTH, never the content,
        // since the user's input may be sensitive. `userConfirmed=1` because
        // the user actively answered (the act of submitting is consent).
        let successRow = EventRow(
            turnId: turnId,
            tool: "ui.ask_user",
            argsSummary: argsSummary,
            resultSummary: "answered: \(result.value.count) chars",
            userConfirmed: 1,
            outcome: result.cancelled ? "cancelled" : "success"
        )
        _ = try? await eventLog.append(event: successRow)

        // actionGate parameter is currently unused; reserved for future
        // per-turn-cap enforcement via ActionGate.
        _ = actionGate

        // --- Encode result ---
        let resultDict: [String: Any] = [
            "value": result.value,
            "cancelled": result.cancelled
        ]
        return AnyCodable(resultDict)
    }
}
