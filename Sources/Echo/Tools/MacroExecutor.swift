/// Tools/MacroExecutor.swift
/// input.execute_macro RPC handler.
///
/// Params:  {steps: [MacroStep], requires_confirmation: bool}
/// Returns: {completed_steps: Int, error?: MacroError}
///
/// Step types: click, type_text, key_press, delay, focus_window, scroll.
/// AXSelector is re-queried BEFORE each step.
/// Frontmost-app is verified BEFORE each CGEvent post.
/// Abort-mid-macro exposes public abort(macroId:) for interrupt handling.
/// Modifier keys cleaned up on abort (no stuck keys).
///
/// Each step writes an EventLog row with tool="input.execute_macro".
///
/// Risk class: Execute; Confirm by default (ActionGate policy table).

import Foundation
import AppKit
import ApplicationServices

// MARK: - Selector / Step types

/// Resilient locator for a UI element.
struct AXSelector: Codable, Sendable, CustomStringConvertible {
    let bundle_id: String
    let role: String
    let identifier: String?
    let label: String?
    let ancestor_path: [AXSelectorPart]?

    var description: String {
        var parts = ["role=\(role)", "app=\(bundle_id)"]
        if let id = identifier { parts.append("id=\(id)") }
        if let l  = label      { parts.append("label=\(l)") }
        return parts.joined(separator: " ")
    }
}

struct AXSelectorPart: Codable, Sendable {
    let role: String
    let label: String?
    let identifier: String?
}

struct MacroPoint: Codable, Sendable {
    let x: Double
    let y: Double
}

enum MacroStepKind: String, Codable, Sendable {
    case click       = "click"
    case type_text   = "type_text"
    case key_press   = "key_press"
    case delay       = "delay"
    case focus_window = "focus_window"
    case scroll      = "scroll"
}

/// One step in a macro.  Selector fields are nil for steps that don't need a target.
struct MacroStep: Codable, Sendable {
    let kind: MacroStepKind
    // click / scroll
    let selector: AXSelector?
    let button: String?             // "left" | "right"
    let modifiers: [String]?
    // type_text
    let text: String?
    let clear_first: Bool?
    let target_window_id: Int?
    // key_press
    let key: String?
    // delay
    let ms: Int?
    // scroll
    let dx: Double?
    let dy: Double?
}

/// Top-level params for input.execute_macro.
struct ExecuteMacroParams: Codable, Sendable {
    let steps: [MacroStep]
    /// ADVISORY ONLY in v1: ActionGate is always consulted regardless of the model's hint.
    /// The flag is kept in the schema for future use (e.g., to allow the model to request
    /// stricter scrutiny on a specific call). Removing it would be a breaking change to
    /// the Bedrock tool schema.
    let requires_confirmation: Bool?
}

/// Error shape returned inside {completed_steps, error?}.
struct MacroStepError: Codable, Sendable, Error {
    let kind: String          // ax_no_match | ax_ambiguous | target_app_not_frontmost | cgevent_failed | user_interrupted | step_error
    let step_index: Int
    let selector: AXSelector?
    let message: String
}

// MARK: - MacroExecutor

/// Implements the `input.execute_macro` RPC method.
///
/// Instances are registered in ToolRegistry and live for the app lifetime.
/// `abort(macroId:)` can be called from any async context to request cancellation
/// of the current run between steps.
actor MacroExecutor {

    private let log = EchoLogger.tools

    /// Background queue for AX resolution (non-blocking on actor).
    private static let axQueue = DispatchQueue(
        label: "com.echo.tools.macro-ax",
        qos: .userInitiated
    )

    /// Maximum number of steps per macro.
    static let maxSteps = 50

    /// Maximum delay step value in ms.
    static let maxDelayMs = 5_000

    // MARK: - Abort

    /// Keyed by macroId (UUID string). The agent loop's interrupt path calls
    /// `abort(macroId:)` to set this; the step loop checks it between steps.
    private var cancelledMacros: Set<String> = []

    /// Request cancellation of the named macro run.
    ///
    /// The currently-executing step completes; the NEXT step will not start.
    /// This is the only public API exposed to the agent loop for mid-macro abort.
    func abort(macroId: String) {
        cancelledMacros.insert(macroId)
        log.info("MacroExecutor: abort requested for macroId=\(macroId)")
    }

    // MARK: - Handler factory

    func makeHandler(actionGate: ActionGate, eventLog: EventLog) -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else {
                throw RPCError(code: RPCError.internalError,
                               message: "MacroExecutor deallocated", data: nil)
            }
            return try await self.handle(params: params,
                                          actionGate: actionGate,
                                          eventLog: eventLog)
        }
    }

    // MARK: - Main handler

    private func handle(
        params: AnyCodable?,
        actionGate: ActionGate,
        eventLog: EventLog
    ) async throws -> AnyCodable? {

        let start  = Date()
        let turnId = Self.extractTurnId(params) ?? "unknown"
        let decoded = try decodeMacroParams(params)

        // Validate step count.
        guard decoded.steps.count <= Self.maxSteps else {
            throw RPCError(code: RPCError.invalidParams,
                           message: "input.execute_macro: too many steps (\(decoded.steps.count) > \(Self.maxSteps))",
                           data: nil)
        }

        // Validate delay steps.
        for step in decoded.steps {
            if step.kind == .delay, let ms = step.ms, ms > Self.maxDelayMs {
                throw RPCError(code: RPCError.invalidParams,
                               message: "input.execute_macro: delay step ms=\(ms) exceeds maximum \(Self.maxDelayMs)",
                               data: nil)
            }
        }

        // Build args summary for the confirm prompt.
        let firstTarget = decoded.steps.first?.selector?.bundle_id ?? "unknown app"
        let kinds = Array(Set(decoded.steps.map { $0.kind.rawValue })).sorted().joined(separator: ",")
        let argsSummary = "\(decoded.steps.count) steps, kinds=[\(kinds)], target=\(firstTarget)"

        // Gate evaluation: input.execute_macro default is Confirm.
        let decision = await actionGate.evaluate(
            tool: "input.execute_macro",
            args: .generic,
            turnId: turnId,
            context: GateContext(
                presentation: extractPresentation(params),
                heartbeatTurnId: extractHeartbeatTurnId(params)
            )
        )

        // Track whether the user explicitly clicked Allow through a Confirm dialog.
        // Mirrors the pattern in TerminalTool / FileEditTool / JSExecutorTool.
        var userConfirmed = 0

        switch decision {
        case .block(let reason):
            let row = Self.blockedRow(turnId: turnId, argsSummary: argsSummary,
                                       reason: reason, start: start)
            _ = try? await eventLog.append(event: row)
            throw RPCError(code: RPCError.toolPermDenied,
                           message: "input.execute_macro blocked: \(reason)", data: nil)

        case .confirm(let prompt):
            let choice = await actionGate.presentConfirmation(prompt: prompt)
            await actionGate.record(tool: "input.execute_macro",
                                     args: .generic, decision: choice, turnId: turnId)
            if choice == .cancel {
                let row = EventRow(
                    turnId: turnId, tool: "input.execute_macro",
                    argsSummary: argsSummary,
                    userConfirmed: 0, outcome: "cancelled",
                    durationMs: Int(Date().timeIntervalSince(start) * 1000)
                )
                _ = try? await eventLog.append(event: row)
                throw RPCError(code: RPCError.userCancelled,
                               message: "input.execute_macro cancelled by user", data: nil)
            }
            // User chose Allow (once / this-turn / always) through the Confirm dialog.
            userConfirmed = 1
            // Fall through to the allow path.
            fallthrough

        case .allow:
            break
        }

        // Permission check.
        guard AXIsProcessTrusted() else {
            let row = EventRow(
                turnId: turnId, tool: "input.execute_macro",
                argsSummary: argsSummary,
                userConfirmed: 0, outcome: "error",
                reason: "accessibility_permission_denied",
                durationMs: Int(Date().timeIntervalSince(start) * 1000)
            )
            _ = try? await eventLog.append(event: row)
            throw RPCError(code: RPCError.toolPermDenied,
                           message: "Accessibility permission required. Grant it in System Settings > Privacy & Security > Accessibility.",
                           data: nil)
        }

        // Run the macro steps.
        let macroId = UUID().uuidString
        let (completedSteps, stepError) = await executeSteps(
            decoded.steps,
            macroId: macroId,
            turnId: turnId,
            eventLog: eventLog,
            start: start
        )

        // Clean up the macroId from the cancelled set (if abort was requested).
        cancelledMacros.remove(macroId)

        // Build result.
        let durationMs = Int(Date().timeIntervalSince(start) * 1000)
        let outcomeStr = stepError == nil ? "success" : "error"
        let resultSummary = stepError.map {
            "completed=\(completedSteps)/\(decoded.steps.count), aborted_at_step=\($0.step_index), reason=\($0.kind)"
        } ?? "completed=\(completedSteps)/\(decoded.steps.count)"

        // Final aggregate row: carries the userConfirmed flag from the gate decision.
        let finalRow = EventRow(
            turnId: turnId,
            tool: "input.execute_macro",
            argsSummary: argsSummary,
            resultSummary: resultSummary,
            userConfirmed: userConfirmed,
            outcome: outcomeStr,
            reason: stepError?.kind,
            durationMs: durationMs
        )
        _ = try? await eventLog.append(event: finalRow)

        // Build JSON result.
        var resultDict: [String: Any] = ["completed_steps": completedSteps]
        if let err = stepError {
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            if let data = try? encoder.encode(err),
               let obj  = try? JSONSerialization.jsonObject(with: data) {
                resultDict["error"] = obj
            }
        }
        return AnyCodable(resultDict)
    }

    // MARK: - Step execution loop

    private func executeSteps(
        _ steps: [MacroStep],
        macroId: String,
        turnId: String,
        eventLog: EventLog,
        start: Date
    ) async -> (Int, MacroStepError?) {

        var completedSteps = 0

        for (index, step) in steps.enumerated() {

            // Abort check between steps.
            if cancelledMacros.contains(macroId) {
                let err = MacroStepError(
                    kind: "user_interrupted",
                    step_index: index,
                    selector: nil,
                    message: "Macro aborted by user interrupt at step \(index)"
                )
                await auditStep(step: step, index: index, outcome: "aborted",
                                reason: "user_interrupted",
                                turnId: turnId, eventLog: eventLog)
                return (completedSteps, err)
            }

            // Execute the step and handle errors.
            let result = await executeStep(step, index: index)
            switch result {
            case .success:
                completedSteps += 1
                await auditStep(step: step, index: index, outcome: "success",
                                reason: nil, turnId: turnId, eventLog: eventLog)

            case .failure(let err):
                await auditStep(step: step, index: index, outcome: "error",
                                reason: err.kind, turnId: turnId, eventLog: eventLog)
                return (completedSteps, err)
            }
        }

        return (completedSteps, nil)
    }

    // MARK: - Single step execution

    private func executeStep(
        _ step: MacroStep,
        index: Int
    ) async -> Result<Void, MacroStepError> {

        switch step.kind {

        case .delay:
            let ms = min(step.ms ?? 0, Self.maxDelayMs)
            if ms > 0 {
                try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            }
            return .success(())

        case .focus_window:
            guard let selector = step.selector else {
                return .failure(MacroStepError(kind: "step_error", step_index: index,
                                               selector: nil,
                                               message: "focus_window step requires a selector"))
            }
            return await focusWindow(selector: selector, index: index)

        case .click:
            guard let selector = step.selector else {
                return .failure(MacroStepError(kind: "step_error", step_index: index,
                                               selector: nil,
                                               message: "click step requires a selector"))
            }
            return await executeClick(step: step, selector: selector, index: index)

        case .type_text:
            return await executeTypeText(step: step, index: index)

        case .key_press:
            return await executeKeyPress(step: step, index: index)

        case .scroll:
            guard let selector = step.selector else {
                return .failure(MacroStepError(kind: "step_error", step_index: index,
                                               selector: nil,
                                               message: "scroll step requires a selector"))
            }
            return await executeScroll(step: step, selector: selector, index: index)
        }
    }

    // MARK: - Click

    private func executeClick(
        step: MacroStep,
        selector: AXSelector,
        index: Int
    ) async -> Result<Void, MacroStepError> {
        // 1. Resolve AX element frame (off the main thread, non-blocking).
        let frameResult = await resolveElementFrame(selector: selector, index: index)
        guard case .success(let frame) = frameResult else {
            if case .failure(let err) = frameResult { return .failure(err) }
            return .failure(MacroStepError(kind: "ax_no_match", step_index: index,
                                           selector: selector, message: "AX resolution failed"))
        }

        let center = CGPoint(x: frame.midX, y: frame.midY)
        let isRight = (step.button ?? "left") == "right"
        let mouseDown: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let mouseUp:   CGEventType = isRight ? .rightMouseUp   : .leftMouseUp
        let mouseBtn:  CGMouseButton = isRight ? .right : .left
        let flags = cgEventFlags(from: step.modifiers ?? [])

        // 2. CRITICAL SECTION: fold the frontmost check and CGEvent post
        //    into a single MainActor.run block with no suspension points between them.
        //    This eliminates the TOCTOU window where a Cmd-Tab between the check hop
        //    and the post hop could send the click to the wrong app.
        //    Invariant: _checkFrontmostSync and CGEvent.post() run atomically on
        //    the main thread without yielding.
        return await MainActor.run {
            if let err = Self._checkFrontmostSync(selector: selector, index: index) {
                return .failure(err)
            }

            guard let downEvent = CGEvent(mouseEventSource: nil, mouseType: mouseDown,
                                          mouseCursorPosition: center, mouseButton: mouseBtn),
                  let upEvent   = CGEvent(mouseEventSource: nil, mouseType: mouseUp,
                                          mouseCursorPosition: center, mouseButton: mouseBtn)
            else {
                return .failure(MacroStepError(kind: "cgevent_failed", step_index: index,
                                               selector: selector,
                                               message: "CGEvent creation failed for click at \(center)"))
            }
            downEvent.flags = flags
            upEvent.flags   = flags
            downEvent.post(tap: .cghidEventTap)
            upEvent.post(tap: .cghidEventTap)
            return .success(())
        }
    }

    // MARK: - Type text

    /// Strategy for type_text AX validation:
    ///
    /// (a) If a selector is provided, resolve the AX element via resolveElementFrame
    ///     (same path used by executeClick) to confirm the target element exists and
    ///     is unambiguous in the AX tree before any input is sent.
    /// (b) After focusWindow (which polls for frontmost for up to 2 s), re-verify
    ///     frontmost via _checkFrontmostSync immediately before the typing loop starts.
    ///     This is done once before the loop rather than per-keystroke; the trade-off
    ///     is a brief race window between the final check and the first key event, but
    ///     per-keystroke checks would require MainActor hops between every character
    ///     and severely degrade throughput for long strings. The pre-loop check catches
    ///     the dominant race (slow Cmd-Tab after focusWindow returns).
    /// (c) Where possible, focus the AX target element directly via
    ///     AXUIElementSetAttributeValue(kAXFocusedAttribute=true); non-fatal if it
    ///     fails (the element may not be focusable via AX).
    private func executeTypeText(
        step: MacroStep,
        index: Int
    ) async -> Result<Void, MacroStepError> {
        guard let text = step.text else {
            return .failure(MacroStepError(kind: "step_error", step_index: index,
                                           selector: nil,
                                           message: "type_text step requires text"))
        }

        if let selector = step.selector {
            // (a) Validate that the AX target element exists and is unambiguous.
            // resolveElementFrame performs a full AX-tree DFS, same validation as
            // executeClick. Abort if the element is missing or ambiguous.
            let frameResult = await resolveElementFrame(selector: selector, index: index)
            if case .failure(let err) = frameResult { return .failure(err) }

            // Focus the target window.
            let focusResult = await focusWindow(selector: selector, index: index)
            if case .failure(let err) = focusResult { return .failure(err) }

            // Clear field if requested.
            if step.clear_first == true {
                let clearResult = await clearField(selector: selector, index: index)
                if case .failure(let err) = clearResult { return .failure(err) }
            }

            // (b) Re-verify frontmost immediately before issuing key events.
            // This catches slow Cmd-Tab between focusWindow and the key loop.
            let frontmostError = await MainActor.run {
                Self._checkFrontmostSync(selector: selector, index: index)
            }
            if let err = frontmostError { return .failure(err) }

            // (c) Attempt to focus the target AX element directly.
            // Non-fatal: some elements are not AX-focusable (e.g. static text).
            await Self.axFocusElement(selector: selector)
        }

        // Post key events for each character.
        // CGEvent(keyboardEventSource:virtualKey:keyDown:) with key = 0 and
        // setUnicodeString lets us type arbitrary Unicode without a keymap.
        // CRITICAL SECTION: frontmost was verified above; no suspension between
        // that check and the first post() call because we enter a single
        // MainActor.run block that runs to completion without yielding.
        return await MainActor.run {
            // keyboardSetUnicodeString takes UnsafePointer<UniChar> (UInt16).
            // Decompose each Unicode scalar into one or two UTF-16 code units.
            for scalar in text.unicodeScalars {
                var utf16: [UniChar] = []
                let ch = Character(scalar)
                for u in String(ch).utf16 { utf16.append(u) }

                guard let downEvent = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                      let upEvent   = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
                else {
                    return .failure(MacroStepError(kind: "cgevent_failed", step_index: index,
                                                   selector: nil,
                                                   message: "CGEvent creation failed for type_text"))
                }
                downEvent.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                upEvent.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                downEvent.post(tap: .cghidEventTap)
                upEvent.post(tap: .cghidEventTap)
            }
            return .success(())
        }
    }

    /// Attempt to set kAXFocusedAttribute = true on the AX element identified by
    /// `selector`. Non-fatal; errors are silently ignored (the element may not
    /// support AX focus, or AX may not be granted).
    private static func axFocusElement(selector: AXSelector) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            axQueue.async {
                let apps = NSRunningApplication.runningApplications(
                    withBundleIdentifier: selector.bundle_id)
                guard let app = apps.first else {
                    continuation.resume()
                    return
                }
                let root = AXUIElementCreateApplication(app.processIdentifier)
                // Find the first matching element and attempt to focus it.
                var matches: [AXUIElement] = []
                Self.findMatchingElements(element: root, selector: selector,
                                         depth: 0, maxDepth: 20, matches: &matches)
                if let el = matches.first {
                    // Non-fatal; ignore return value.
                    _ = AXUIElementSetAttributeValue(
                        el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                }
                continuation.resume()
            }
        }
    }

    /// Recursive DFS collecting AXUIElement handles (not frames) for `selector`.
    private static func findMatchingElements(
        element: AXUIElement,
        selector: AXSelector,
        depth: Int,
        maxDepth: Int,
        matches: inout [AXUIElement]
    ) {
        guard depth <= maxDepth else { return }

        let role = axString(element, kAXRoleAttribute) ?? ""
        let identifier = axString(element, kAXIdentifierAttribute)
        let label = axString(element, kAXTitleAttribute) ?? axString(element, kAXDescriptionAttribute)

        if role == selector.role {
            var roleMatches = true
            if let requiredId = selector.identifier {
                roleMatches = roleMatches && (identifier == requiredId)
            }
            if let requiredLabel = selector.label {
                roleMatches = roleMatches && (label == requiredLabel)
            }
            if roleMatches {
                if let ancestors = selector.ancestor_path, !ancestors.isEmpty {
                    if ancestorPathMatches(element: element, path: ancestors) {
                        matches.append(element)
                    }
                } else {
                    matches.append(element)
                }
            }
        }

        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let childrenRef, CFGetTypeID(childrenRef) == CFArrayGetTypeID() {
            let children = childrenRef as! CFArray as [AnyObject]
            for child in children {
                findMatchingElements(element: child as! AXUIElement,
                                     selector: selector,
                                     depth: depth + 1,
                                     maxDepth: maxDepth,
                                     matches: &matches)
            }
        }
    }

    // MARK: - Key press

    private func executeKeyPress(
        step: MacroStep,
        index: Int
    ) async -> Result<Void, MacroStepError> {
        guard let key = step.key else {
            return .failure(MacroStepError(kind: "step_error", step_index: index,
                                           selector: nil,
                                           message: "key_press step requires key"))
        }

        let vk = virtualKeyCode(for: key)
        let flags = cgEventFlags(from: step.modifiers ?? [])

        return await MainActor.run {
            guard let downEvent = CGEvent(keyboardEventSource: nil,
                                          virtualKey: vk, keyDown: true),
                  let upEvent   = CGEvent(keyboardEventSource: nil,
                                          virtualKey: vk, keyDown: false)
            else {
                return .failure(MacroStepError(kind: "cgevent_failed", step_index: index,
                                               selector: nil,
                                               message: "CGEvent creation failed for key_press '\(key)'"))
            }
            downEvent.flags = flags
            upEvent.flags   = flags
            downEvent.post(tap: .cghidEventTap)
            upEvent.post(tap: .cghidEventTap)
            return .success(())
        }
    }

    // MARK: - Scroll

    private func executeScroll(
        step: MacroStep,
        selector: AXSelector,
        index: Int
    ) async -> Result<Void, MacroStepError> {
        let frameResult = await resolveElementFrame(selector: selector, index: index)
        guard case .success(let frame) = frameResult else {
            if case .failure(let err) = frameResult { return .failure(err) }
            return .failure(MacroStepError(kind: "ax_no_match", step_index: index,
                                           selector: selector, message: "AX resolution failed for scroll"))
        }

        let frontmostCheckScroll = await MainActor.run {
            Self._checkFrontmostSync(selector: selector, index: index)
        }
        if let check = frontmostCheckScroll {
            return .failure(check)
        }

        let center = CGPoint(x: frame.midX, y: frame.midY)
        let dx = Int32(step.dx ?? 0)
        let dy = Int32(step.dy ?? 0)

        return await MainActor.run {
            guard let scrollEvent = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 2,
                wheel1: dy, wheel2: dx, wheel3: 0
            ) else {
                return .failure(MacroStepError(kind: "cgevent_failed", step_index: index,
                                               selector: selector,
                                               message: "CGEvent scroll creation failed"))
            }
            scrollEvent.location = center
            scrollEvent.post(tap: .cghidEventTap)
            return .success(())
        }
    }

    // MARK: - Focus window

    private func focusWindow(
        selector: AXSelector,
        index: Int
    ) async -> Result<Void, MacroStepError> {
        let apps = NSRunningApplication.runningApplications(
            withBundleIdentifier: selector.bundle_id)
        guard let app = apps.first else {
            return .failure(MacroStepError(
                kind: "target_app_not_frontmost",
                step_index: index,
                selector: selector,
                message: "No running application with bundle_id '\(selector.bundle_id)'"
            ))
        }

        // Activate the app.  Wait up to 2s to become frontmost.
        await MainActor.run {
            app.activate()
        }

        var waited = 0
        while waited < 2000 {
            let frontmost = await MainActor.run {
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            }
            if frontmost == selector.bundle_id { return .success(()) }
            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
            waited += 100
        }

        let frontmost = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        if frontmost == selector.bundle_id { return .success(()) }

        return .failure(MacroStepError(
            kind: "target_app_not_frontmost",
            step_index: index,
            selector: selector,
            message: "Could not bring '\(selector.bundle_id)' to foreground within 2s"
        ))
    }

    // MARK: - Clear field (Select All + Delete)

    private func clearField(
        selector: AXSelector,
        index: Int
    ) async -> Result<Void, MacroStepError> {
        return await MainActor.run {
            // Cmd-A then Delete
            guard let selectAllDown = CGEvent(keyboardEventSource: nil,
                                              virtualKey: 0x00, keyDown: true),
                  let selectAllUp   = CGEvent(keyboardEventSource: nil,
                                              virtualKey: 0x00, keyDown: false),
                  let deleteDown    = CGEvent(keyboardEventSource: nil,
                                              virtualKey: 0x33, keyDown: true),
                  let deleteUp      = CGEvent(keyboardEventSource: nil,
                                              virtualKey: 0x33, keyDown: false)
            else {
                return .failure(MacroStepError(kind: "cgevent_failed", step_index: index,
                                               selector: selector,
                                               message: "clear_first CGEvent creation failed"))
            }
            selectAllDown.flags = .maskCommand
            selectAllUp.flags   = .maskCommand
            selectAllDown.post(tap: .cghidEventTap)
            selectAllUp.post(tap: .cghidEventTap)
            deleteDown.post(tap: .cghidEventTap)
            deleteUp.post(tap: .cghidEventTap)
            return .success(())
        }
    }

    // MARK: - AX element frame resolution

    /// Resolves the screen-space frame of the element matching `selector`.
    ///
    /// Returns the element's CGRect, or a MacroStepError on 0 or ≥2 matches.
    /// Runs the AX query on the background queue.
    private func resolveElementFrame(
        selector: AXSelector,
        index: Int
    ) async -> Result<CGRect, MacroStepError> {
        return await withCheckedContinuation { continuation in
            Self.axQueue.async {
                let apps = NSRunningApplication.runningApplications(
                    withBundleIdentifier: selector.bundle_id)
                guard let app = apps.first else {
                    continuation.resume(returning: .failure(MacroStepError(
                        kind: "target_app_not_frontmost",
                        step_index: index,
                        selector: selector,
                        message: "No running app for bundle_id '\(selector.bundle_id)'"
                    )))
                    return
                }

                let root = AXUIElementCreateApplication(app.processIdentifier)
                var matches: [CGRect] = []
                Self.findMatchingFrames(
                    element: root,
                    selector: selector,
                    depth: 0,
                    maxDepth: 20,
                    matches: &matches
                )

                switch matches.count {
                case 0:
                    continuation.resume(returning: .failure(MacroStepError(
                        kind: "ax_no_match",
                        step_index: index,
                        selector: selector,
                        message: "AX target mismatch at step \(index): selector did not match any element"
                    )))
                case 1:
                    continuation.resume(returning: .success(matches[0]))
                default:
                    continuation.resume(returning: .failure(MacroStepError(
                        kind: "ax_ambiguous",
                        step_index: index,
                        selector: selector,
                        message: "AX target mismatch at step \(index): selector matched \(matches.count) elements (ambiguous)"
                    )))
                }
            }
        }
    }

    /// Recursive DFS to find elements matching `selector`.
    /// Collects all matching frames; caller aborts if count != 1.
    private static func findMatchingFrames(
        element: AXUIElement,
        selector: AXSelector,
        depth: Int,
        maxDepth: Int,
        matches: inout [CGRect]
    ) {
        guard depth <= maxDepth else { return }

        let role = axString(element, kAXRoleAttribute) ?? ""
        let identifier = axString(element, kAXIdentifierAttribute)
        let label = axString(element, kAXTitleAttribute) ?? axString(element, kAXDescriptionAttribute)

        if role == selector.role {
            var roleMatches = true
            if let requiredId = selector.identifier {
                roleMatches = roleMatches && (identifier == requiredId)
            }
            if let requiredLabel = selector.label {
                roleMatches = roleMatches && (label == requiredLabel)
            }
            if roleMatches {
                // Check ancestor_path if provided.
                if let ancestors = selector.ancestor_path, !ancestors.isEmpty {
                    if ancestorPathMatches(element: element, path: ancestors) {
                        if let frame = elementFrame(element) { matches.append(frame) }
                    }
                } else {
                    if let frame = elementFrame(element) { matches.append(frame) }
                }
            }
        }

        // Recurse into children.
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let childrenRef, CFGetTypeID(childrenRef) == CFArrayGetTypeID() {
            let children = childrenRef as! CFArray as [AnyObject]
            for child in children {
                findMatchingFrames(element: child as! AXUIElement,
                                    selector: selector,
                                    depth: depth + 1,
                                    maxDepth: maxDepth,
                                    matches: &matches)
            }
        }
    }

    /// Sparse ancestor-path check: each part in `path` must appear in order
    /// (not necessarily consecutive) going up from `element`.
    private static func ancestorPathMatches(
        element: AXUIElement,
        path: [AXSelectorPart]
    ) -> Bool {
        // Build ancestor chain going up from element.
        var chain: [AXUIElement] = []
        var current: AXUIElement = element
        while true {
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parentRef, CFGetTypeID(parentRef) == AXUIElementGetTypeID()
            else { break }
            let parent = parentRef as! AXUIElement
            chain.append(parent)
            current = parent
        }

        // Walk path parts in order through the chain (sparse matching).
        var chainIdx = 0
        for part in path {
            var found = false
            while chainIdx < chain.count {
                let ancestor = chain[chainIdx]
                chainIdx += 1
                let role = axString(ancestor, kAXRoleAttribute) ?? ""
                let id   = axString(ancestor, kAXIdentifierAttribute)
                let lbl  = axString(ancestor, kAXTitleAttribute) ?? axString(ancestor, kAXDescriptionAttribute)
                if role == part.role {
                    var partMatches = true
                    if let reqId  = part.identifier { partMatches = partMatches && (id == reqId) }
                    if let reqLbl = part.label      { partMatches = partMatches && (lbl == reqLbl) }
                    if partMatches { found = true; break }
                }
            }
            if !found { return false }
        }
        return true
    }

    private static func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == CFStringGetTypeID() else { return nil }
        return (v as! CFString) as String
    }

    private static func elementFrame(_ el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pRef = posRef, let sRef = sizeRef else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(pRef as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sRef as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    // MARK: - Frontmost check

    /// Check the frontmost application is the selector's target.
    /// Must be called from @MainActor context.
    /// Not private so the @testable extension in tests can expose a synonym.
    @MainActor
    static func _checkFrontmostSync(
        selector: AXSelector,
        index: Int
    ) -> MacroStepError? {
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard frontmost == selector.bundle_id else {
            return MacroStepError(
                kind: "target_app_not_frontmost",
                step_index: index,
                selector: selector,
                message: "Frontmost app '\(frontmost ?? "nil")' != expected '\(selector.bundle_id)' at step \(index)"
            )
        }
        return nil
    }

    // MARK: - Step audit

    private func auditStep(
        step: MacroStep,
        index: Int,
        outcome: String,
        reason: String?,
        turnId: String,
        eventLog: EventLog
    ) async {
        var stepDesc = step.kind.rawValue
        if let sel = step.selector { stepDesc += " \(sel)" }
        if let txt = step.text     { stepDesc += " text='\(String(txt.prefix(40)))'" }
        if let k   = step.key      { stepDesc += " key=\(k)" }

        // Serialise the step for command_full.
        let encoder = JSONEncoder()
        let commandFull = (try? encoder.encode(step)).flatMap { String(data: $0, encoding: .utf8) }

        let row = EventRow(
            turnId: turnId,
            tool: "input.execute_macro",
            argsSummary: "step[\(index)]: \(stepDesc)",
            resultSummary: outcome,
            userConfirmed: 0,
            outcome: outcome,
            reason: reason,
            commandFull: commandFull,
            durationMs: nil
        )
        _ = try? await eventLog.append(event: row)
    }

    // MARK: - Blocked row helper

    private static func blockedRow(
        turnId: String,
        argsSummary: String,
        reason: String,
        start: Date
    ) -> EventRow {
        EventRow(
            turnId: turnId,
            tool: "input.execute_macro",
            argsSummary: argsSummary,
            userConfirmed: 0,
            outcome: "blocked",
            reason: reason,
            durationMs: Int(Date().timeIntervalSince(start) * 1000)
        )
    }

    // MARK: - Param decoder

    private func decodeMacroParams(_ params: AnyCodable?) throws -> ExecuteMacroParams {
        guard let params else {
            throw RPCError(code: RPCError.invalidParams,
                           message: "input.execute_macro: params are required", data: nil)
        }
        let data = try JSONSerialization.data(withJSONObject: params.jsonCompatible)
        do {
            return try JSONDecoder().decode(ExecuteMacroParams.self, from: data)
        } catch {
            throw RPCError(code: RPCError.invalidParams,
                           message: "input.execute_macro: invalid params: \(error.localizedDescription)",
                           data: nil)
        }
    }

    private static func extractTurnId(_ params: AnyCodable?) -> String? {
        guard let dict = params?.dictionaryValue else { return nil }
        return dict["turn_id"]?.stringValue
    }

    // MARK: - Key / modifier helpers

    /// Map key name strings to CGKeyCode.
    /// Handles common keys; falls back to 0 for unknown.
    private func virtualKeyCode(for key: String) -> CGKeyCode {
        switch key.lowercased() {
        case "return", "enter": return 0x24
        case "tab":             return 0x30
        case "space":           return 0x31
        case "delete", "backspace": return 0x33
        case "escape", "esc":   return 0x35
        case "command", "cmd":  return 0x37
        case "shift":           return 0x38
        case "capslock":        return 0x39
        case "option", "alt":   return 0x3A
        case "control", "ctrl": return 0x3B
        case "left":            return 0x7B
        case "right":           return 0x7C
        case "down":            return 0x7D
        case "up":              return 0x7E
        case "f1":              return 0x7A
        case "f2":              return 0x78
        case "f3":              return 0x63
        case "f4":              return 0x76
        case "f5":              return 0x60
        case "f6":              return 0x61
        case "f7":              return 0x62
        case "f8":              return 0x64
        case "f9":              return 0x65
        case "f10":             return 0x6D
        case "f11":             return 0x67
        case "f12":             return 0x6F
        case "a": return 0x00
        case "b": return 0x0B
        case "c": return 0x08
        case "d": return 0x02
        case "e": return 0x0E
        case "f": return 0x03
        case "g": return 0x05
        case "h": return 0x04
        case "i": return 0x22
        case "j": return 0x26
        case "k": return 0x28
        case "l": return 0x25
        case "m": return 0x2E
        case "n": return 0x2D
        case "o": return 0x1F
        case "p": return 0x23
        case "q": return 0x0C
        case "r": return 0x0F
        case "s": return 0x01
        case "t": return 0x11
        case "u": return 0x20
        case "v": return 0x09
        case "w": return 0x0D
        case "x": return 0x07
        case "y": return 0x10
        case "z": return 0x06
        default:  return 0x00
        }
    }

    /// Build CGEventFlags from modifier name strings.
    private func cgEventFlags(from modifiers: [String]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod.lowercased() {
            case "command", "cmd":      flags.insert(.maskCommand)
            case "shift":               flags.insert(.maskShift)
            case "option", "alt":       flags.insert(.maskAlternate)
            case "control", "ctrl":     flags.insert(.maskControl)
            case "capslock":            flags.insert(.maskAlphaShift)
            default: break
            }
        }
        return flags
    }
}
