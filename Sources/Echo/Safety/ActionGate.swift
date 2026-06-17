/// Safety/ActionGate.swift
/// Connective tissue between every tool call and the OS.
///
/// Every Swift RPC tool handler calls `evaluate(tool:args:turnId:context:)` before
/// doing any OS work. The result is Allow / Confirm / Block. For Confirm tools,
/// the handler awaits `presentConfirmation(...)` which surfaces an NSAlert and
/// returns PostConfirmDecision. After the OS operation, the handler calls
/// `EventLog.append(...)` with the full outcome row.
///
/// ActionGate writes `would_have` rows to EventLog on background-block decisions.
/// This is the ONLY case where ActionGate writes the EventLog directly: a
/// background-blocked tool never reaches its handler, so the row would otherwise
/// be missing from the audit trail. For all other outcomes the tool handler
/// writes the row (it knows the result).
///
/// would_have row fields:
///   outcome        = "would_have"
///   args_summary   = "WOULD_HAVE: <short action description>"
///   user_confirmed = nil (NULL)
///   result_summary = nil (NULL)
///   reason         = "background_no_user"
///   turn_id        = the heartbeat turn id passed in GateContext
///
/// Per-turn state (tier-bump flag, per-turn allow set) lives in TurnState
/// keyed by turnId. State is in-memory only; never written to disk.
/// Tier-bump state is keyed by turn_id and never propagates across turn
/// boundaries. clearTurn() is called from the agent loop's stream.done path.
///
/// AlwaysBlock cannot be overridden by setPolicy; it is a hard floor.
///
/// Policy persistence: tool policies (Allow/Confirm/Block) are stored in the
/// macOS Keychain under service "app.echo.Echo.policies" via KeychainStore.
/// They are never written to settings.json. On init, ActionGate reads any
/// persisted policies from the Keychain. setPolicy() writes through immediately.
///
/// Interpreter precedence: after the destructive-pattern matcher, the
/// interpreter rule (`requiresConfirmDueToInterpreter`) is evaluated for
/// exec.terminal calls. If it returns true, Confirm is forced even when the
/// user previously chose "Always allow exec.terminal". The Always-allow path
/// skips Confirm ONLY when BOTH the destructive matcher returns no-match AND the
/// interpreter rule returns false.

import Foundation
import AppKit
import UserNotifications
import os

// MARK: - Public types

/// Arguments passed to the gate for decision-making.
/// Typed so the destructive-pattern matcher can reach exec.terminal commands.
enum ToolArgs: Sendable {
    /// exec.terminal: the full shell command text.
    case terminal(command: String, cwd: String?)
    /// exec.js: the full JS code text.
    case js(code: String, allowNetwork: Bool)
    /// screen.analyze / screen.get_ax_tree: the target bundle id (nil = frontmost).
    case screenAnalyze(targetBundleId: String?)
    /// files.edit / files.write: the target path and whether it's inside workdir.
    case fileWrite(path: String, insideWorkdir: Bool)
    /// All other tools: no args needed for the gate decision.
    case generic
}

/// Context passed from the tool handler to the gate.
struct GateContext: Sendable {
    /// Whether the call originates from a foreground turn (vs. heartbeat background).
    /// Heartbeat callers pass `.background`; foreground callers pass `.foreground`.
    enum Presentation: Sendable { case foreground, background }
    var presentation: Presentation = .foreground
    /// Echo's own bundle identifier, used for tier-bump detection.
    var echoBundleId: String = "app.echo.Echo"
    /// Optional turn_id from the heartbeat tick (e.g. "heartbeat-20260523T091500Z-0").
    /// Used to populate the events.db would_have row turn_id column.
    var heartbeatTurnId: String? = nil
}

/// The gate's decision for a single tool call.
enum Decision: Sendable {
    case allow
    case confirm(ConfirmPrompt)
    case block(reason: String)
}

/// Payload carried into the confirmation sheet.
struct ConfirmPrompt: Sendable {
    let tool: String
    let actionDescription: String
    let argsSummary: String
    /// True when a destructive-pattern Confirm rule (not AlwaysBlock) matched.
    let isDestructive: Bool
    /// True when the preceding screen.analyze triggered a tier-bump.
    let isTierBumped: Bool
    /// The matched destructive-pattern's custom UI copy (may be nil).
    let destructiveCopy: String?
    /// True when the interpreter rule forced Confirm (overrides Always-allow).
    let isInterpreterForced: Bool
}

/// The user's response to the confirmation sheet.
enum PostConfirmDecision: Sendable {
    case allowOnce
    case allowAlways
    case allowThisTurn
    case cancel
}

// MARK: - ToolPolicy

/// The user-configurable default policy for a tool.
enum ToolPolicy: String, Sendable, Codable {
    case allow
    case confirm
    case block
}

// MARK: - Per-turn state (in-memory)

private struct TurnState: Sendable {
    /// True after a screen.analyze whose target bundle_id is not Echo's own.
    var screenAnalyzedNonEcho: Bool = false
    /// Set of tools that the user said "allow this turn" for.
    var allowedThisTurn: Set<String> = []
}

// MARK: - ActionGate

actor ActionGate {

    private let log = EchoLogger.safety

    // MARK: - State

    /// Persistent per-tool policy overrides (user-configurable via Settings).
    /// Loaded from Keychain at init; written through to Keychain on every change.
    private var policies: [String: ToolPolicy] = [:]

    /// Keychain store for persisting tool policies.
    /// Separate service from Bedrock credentials (never mixed).
    private let keychainStore: KeychainStore

    /// EventLog for writing would_have rows on background blocks.
    /// Optional so existing tests that don't inject an EventLog continue to work.
    private let eventLog: EventLog?

    /// Per-turn transient state.
    ///
    /// Tier-bump state is keyed by turn_id and never propagates across turn
    /// boundaries. Each turn starts with a clean state; clearTurn() is called
    /// from the agent loop's stream.done path.
    private var turnStates: [String: TurnState] = [:]

    // MARK: - Init

    /// Create an ActionGate, loading persisted policies from Keychain.
    ///
    /// - Parameters:
    ///   - keychainStore: A `KeychainStore` configured with the policies service name.
    ///     Defaults to the production store.  Inject a test store in unit tests to
    ///     avoid touching production Keychain entries.
    ///   - eventLog: Optional `EventLog` used to write `would_have` rows when a
    ///     background-block decision fires. If nil, the row is logged via OSLog
    ///     only (no DB write).  Production callers should always inject the live log.
    init(
        keychainStore: KeychainStore = KeychainStore(serviceName: KeychainStore.defaultPoliciesServiceName),
        eventLog: EventLog? = nil
    ) {
        self.keychainStore = keychainStore
        self.eventLog      = eventLog
    }

    /// Load persisted policies from Keychain.  Call this once after init.
    ///
    /// Errors are non-fatal: if Keychain is unavailable, in-memory defaults apply
    /// and a warning is logged.  Tool execution is not blocked.
    func loadPersistedPolicies() async {
        do {
            let saved = try await keychainStore.loadPolicies()
            for (tool, policy) in saved {
                policies[tool] = policy
            }
            log.info("ActionGate: loaded \(saved.count) persisted policies from Keychain")
        } catch {
            log.warning("ActionGate: could not load persisted policies (non-fatal): \(error)")
        }
    }

    // MARK: - Default policy table

    /// Returns the built-in default policy for a given tool name.
    /// Users can override via `setPolicy(tool:policy:)`.
    private static func defaultPolicy(for tool: String) -> ToolPolicy {
        switch tool {
        // Read-only / low-risk: always allow (audit only).
        case "screen.capture",
             "files.read",
             "files.list",
             "screen.analyze",
             "screen.get_ax_tree",
             "ui.notification",
             "ui.set_clipboard":
            return .allow

        // ui.get_clipboard: promoted to Confirm because clipboard may contain
        // passwords, 2FA codes, or other sensitive data that should not be silently
        // exfiltrated by a model-triggered call.
        // ui.set_clipboard stays Allow (write-only; does not exfiltrate data).
        case "ui.get_clipboard":
            return .confirm

        // Confirm by default (configurable).
        case "exec.terminal",
             "exec.js",
             "input.execute_macro",
             "files.write",
             "files.edit":
            return .confirm

        // Hard block: mapped to a structural check above, not policy.
        case "files.delete":
            return .confirm   // Always confirm; AlwaysBlock sub-cases handled elsewhere.

        default:
            return .confirm   // Unknown tools default to Confirm (safe floor).
        }
    }

    /// Tools in this set CANNOT have their policy upgraded to .allow
    /// via `setPolicy`. Block decisions in this set are a hard floor.
    private static let alwaysBlockTools: Set<String> = [
        // files.delete is always-confirm at minimum; AlwaysBlock sub-paths
        // are handled via destructive patterns, not here.
    ]

    // MARK: - Public API

    /// Called by every tool RPC handler before executing any OS work.
    func evaluate(
        tool: String,
        args: ToolArgs,
        turnId: String,
        context: GateContext
    ) async -> Decision {

        // ── 1. Destructive-pattern check for exec.terminal ──────────────────
        if case .terminal(let command, _) = args {
            if let matched = DestructivePatterns.firstMatch(in: command) {
                switch matched.policy {
                case .alwaysBlock:
                    let reason = "pattern:\(matched.id):always_block"
                    log.warning("ActionGate: always_block tool=\(tool) rule=\(matched.id)")
                    return .block(reason: reason)

                case .confirm:
                    // Fall through to the standard Confirm path with isDestructive=true.
                    return buildConfirm(
                        tool: tool,
                        args: args,
                        turnId: turnId,
                        context: context,
                        matchedRule: matched
                    )
                }
            }

            // ── 1b. Interpreter rule, runs after destructive matcher.
            // Forces Confirm even when the user set "Always allow exec.terminal".
            // The Always-allow path skips Confirm ONLY when BOTH the destructive
            // matcher returns no-match AND the interpreter rule returns false.
            if DestructivePatterns.requiresConfirmDueToInterpreter(command: command) {
                log.info("ActionGate: interpreter rule forced Confirm for exec.terminal")
                return buildConfirm(
                    tool: tool,
                    args: args,
                    turnId: turnId,
                    context: context,
                    matchedRule: nil,
                    interpreterOverride: true
                )
            }
        }

        // ── 2. exec.js with allow_network always confirms ─────────────────────
        if case .js(_, let allowNetwork) = args, allowNetwork {
            // Even if user set "always allow exec.js", network forces Confirm.
            return buildConfirm(
                tool: tool,
                args: args,
                turnId: turnId,
                context: context,
                matchedRule: nil,
                networkOverride: true
            )
        }

        // ── 3. Policy lookup ─────────────────────────────────────────────────
        let basePolicy = policies[tool] ?? ActionGate.defaultPolicy(for: tool)

        // ── 4. Per-turn "always allow this turn" shortcut ────────────────────
        // Read the turn state snapshot BEFORE any mutation for this call so the
        // flag reflects only events from PRIOR calls in this turn (tier-bump invariant).
        let turnState = turnStates[turnId] ?? TurnState()
        if turnState.allowedThisTurn.contains(tool) {
            return .allow
        }

        // ── 5. Apply tier-bump: read flag, do NOT write yet ─────────────────
        let effectivePolicy: ToolPolicy
        if turnState.screenAnalyzedNonEcho && basePolicy == .allow {
            // Bump Allow → Confirm for all calls that follow the screen.analyze
            // that set the flag.  The screen.analyze call itself is NOT bumped
            // because the mutation in step 6 happens after this decision.
            effectivePolicy = .confirm
        } else {
            effectivePolicy = basePolicy
        }

        // ── 6. Background-mode blocks ────────────────────────────────────────
        //
        // Ordering is load-bearing:
        //   a. Confirm-class tools are auto-blocked in background.
        //      Use the DEFAULT policy (ignoring always-allow overrides) so that
        //      a foreground "always allow exec.terminal" does NOT leak into background.
        //   b. Write-reversible tools are ALSO blocked in background;
        //      deliberate tightening to avoid clobbering user state unattended.
        //      Affected tools: files.write, files.edit (even inside workdir),
        //      ui.set_clipboard.
        //
        // On background block: write a would_have events.db row.
        // The row is written HERE, not by the tool handler, because the handler
        // is never reached for blocked calls.
        if context.presentation == .background {
            // Use the BUILT-IN default policy to bypass any user always-allow override.
            let builtInPolicy = ActionGate.defaultPolicy(for: tool)
            // Also honour tier-bump: if the current effectivePolicy was bumped to .confirm
            // from .allow, that's still a confirm-class for background purposes.
            let isConfirmClass = (builtInPolicy == .confirm) || (effectivePolicy == .confirm)
            let isWriteReversibleInBackground = isWriteReversibleTool(tool)
            if isConfirmClass || isWriteReversibleInBackground {
                let blockReason = "background_no_user"
                writeWouldHaveRow(
                    tool: tool, args: args,
                    turnId: context.heartbeatTurnId ?? turnId,
                    reason: blockReason
                )
                log.info("ActionGate: background_block tool=\(tool) confirmClass=\(isConfirmClass) writeReversible=\(isWriteReversibleInBackground)")
                return .block(reason: blockReason)
            }
        }

        // ── 7. Branch by effective policy ────────────────────────────────────
        let decision: Decision
        switch effectivePolicy {
        case .allow:
            decision = .allow
        case .confirm:
            decision = buildConfirm(
                tool: tool,
                args: args,
                turnId: turnId,
                context: context,
                matchedRule: nil
            )
        case .block:
            decision = .block(reason: "blocked_by_policy")
        }

        // ── 8. Tier-bump: mutate state AFTER current decision is locked ──────
        // The screen.analyze call that SETS the flag gets the decision computed
        // above (Allow-with-audit). Only SUBSEQUENT calls in the same turn see
        // the bumped policy.
        if case .screenAnalyze(let targetBundleId) = args {
            let isNonEcho = isNonEchoBundleId(targetBundleId, echoBundleId: context.echoBundleId)
            if isNonEcho {
                turnStates[turnId, default: TurnState()].screenAnalyzedNonEcho = true
                log.info("ActionGate: tier-bump flag set for turn=\(turnId) targetBundle=\(targetBundleId ?? "<nil>")")
            }
        }

        return decision
    }

    /// Called after the user responds to the Confirm sheet.
    /// Persists "allow always" or "allow this turn" decisions.
    func record(
        tool: String,
        args: ToolArgs,
        decision: PostConfirmDecision,
        turnId: String
    ) async {
        switch decision {
        case .allowAlways:
            // Never allow "always allow" for exec.js + network; network access always requires per-call confirmation.
            if case .js(_, let allowNetwork) = args, allowNetwork {
                log.warning("ActionGate: ignoring allowAlways for exec.js+network")
                return
            }
            policies[tool] = .allow
            persistPolicy(tool: tool, policy: .allow)
            log.info("ActionGate: policy set to allow-always tool=\(tool)")

        case .allowThisTurn:
            turnStates[turnId, default: TurnState()].allowedThisTurn.insert(tool)
            log.info("ActionGate: allow-this-turn recorded tool=\(tool) turn=\(turnId)")

        case .allowOnce:
            // No persistent state needed.
            log.info("ActionGate: allow-once recorded tool=\(tool)")

        case .cancel:
            log.info("ActionGate: cancel recorded tool=\(tool)")
        }
    }

    /// Clear per-turn state at stream.done or interrupt.
    func clearTurn(_ turnId: String) async {
        turnStates.removeValue(forKey: turnId)
        log.info("ActionGate: cleared turn state turn=\(turnId)")
    }

    /// Persist a policy override for a tool.
    /// AlwaysBlock cannot be overridden; the call is ignored with a warning.
    func setPolicy(tool: String, policy: ToolPolicy) async {
        if ActionGate.alwaysBlockTools.contains(tool) && policy == .allow {
            log.warning("ActionGate: ignoring attempt to set policy=allow for always-block tool=\(tool)")
            return
        }
        policies[tool] = policy
        persistPolicy(tool: tool, policy: policy)
        log.info("ActionGate: policy=\(policy.rawValue) set for tool=\(tool)")
    }

    /// Read the current effective policy for a tool (Settings UI).
    func policy(for tool: String) async -> ToolPolicy {
        policies[tool] ?? ActionGate.defaultPolicy(for: tool)
    }

    // MARK: - Confirmation surfacing (NSAlert)

    /// Present a blocking NSAlert and return the user's PostConfirmDecision.
    ///
    /// Must be called from a Task that can hop to the main thread via
    /// `MainActor.run`. The alert is modal and blocks until the user responds.
    ///
    /// If Echo is not the frontmost app, a dock bounce and a UserNotifications
    /// banner are posted before the alert appears.
    @MainActor
    func presentConfirmation(prompt: ConfirmPrompt) async -> PostConfirmDecision {

        // ── Dock-bounce + notification if Echo is not frontmost ─────────────
        if !NSApp.isActive {
            NSApp.requestUserAttention(.criticalRequest)
            postWaitingNotification(prompt: prompt)
        }

        let alert = NSAlert()
        alert.alertStyle = .warning

        // Title
        alert.messageText = "Confirm: \(humanToolName(prompt.tool))"

        // Body
        var body = prompt.actionDescription
        if !prompt.argsSummary.isEmpty {
            body += "\n\n\(prompt.argsSummary)"
        }
        if prompt.isDestructive {
            if let copy = prompt.destructiveCopy {
                body = "Warning: \(copy)\n\n" + body
            } else {
                body = "Warning: This command appears destructive. Review carefully.\n\n" + body
            }
        }
        if prompt.isInterpreterForced {
            body = "Warning: This command uses an interpreter with an inline code flag (-c/-e/heredoc) and requires explicit approval.\n\n" + body
        }
        if prompt.isTierBumped {
            body = "Notice: This action follows content read from your screen. Confirm before proceeding.\n\n" + body
        }
        alert.informativeText = body

        // Buttons (NSAlert adds buttons right-to-left visually; first button is default)
        alert.addButton(withTitle: "Allow Once")
        alert.addButton(withTitle: "Allow This Turn")
        alert.addButton(withTitle: "Always Allow")
        alert.addButton(withTitle: "Cancel")

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:   return .allowOnce
        case .alertSecondButtonReturn:  return .allowThisTurn
        case .alertThirdButtonReturn:   return .allowAlways
        default:                        return .cancel
        }
    }

    // MARK: - Private helpers

    private func buildConfirm(
        tool: String,
        args: ToolArgs,
        turnId: String,
        context: GateContext,
        matchedRule: DestructiveRule?,
        networkOverride: Bool = false,
        interpreterOverride: Bool = false
    ) -> Decision {
        let isTierBumped = turnStates[turnId]?.screenAnalyzedNonEcho ?? false

        let argsSummary = shortArgsSummary(tool: tool, args: args)
        let actionDescriptionText = actionDescription(tool: tool, args: args)

        let isDestructive = matchedRule != nil || networkOverride
        let destructiveCopy: String?
        if networkOverride {
            // Honest copy: the allow_network flag is a user-confirmation hint.
            // Kernel-level isolation is provided by the sandbox-exec profile.
            destructiveCopy = """
                \u{26A0}\u{FE0F} This script has been requested with network access (allow_network=true). \
                JavaScript can make network requests; review the code carefully.
                """
        } else {
            destructiveCopy = matchedRule?.uiCopy
        }

        let prompt = ConfirmPrompt(
            tool: tool,
            actionDescription: actionDescriptionText,
            argsSummary: argsSummary,
            isDestructive: isDestructive,
            isTierBumped: isTierBumped,
            destructiveCopy: destructiveCopy,
            isInterpreterForced: interpreterOverride
        )
        return .confirm(prompt)
    }

    // MARK: - would_have row writer

    /// Write a `would_have` events.db row when a background block fires.
    ///
    /// Written by ActionGate because the tool handler is never reached for
    /// background-blocked calls. Fields:
    ///   outcome        = "would_have"
    ///   args_summary   = "WOULD_HAVE: <action description>"
    ///   user_confirmed = nil (NULL)
    ///   result_summary = nil (NULL)
    ///   reason         = "background_no_user"
    ///   turn_id        = heartbeat turn id (e.g. "heartbeat-20260523T091500Z-0")
    private func writeWouldHaveRow(
        tool: String,
        args: ToolArgs,
        turnId: String,
        reason: String
    ) {
        guard let eventLog else {
            log.warning("ActionGate: would_have row skipped - no EventLog injected")
            return
        }
        let actionDesc = actionDescription(tool: tool, args: args)
        let argsSummary = "WOULD_HAVE: \(actionDesc)"
        let row = EventRow(
            turnId:        turnId,
            tool:          tool,
            argsSummary:   argsSummary,
            resultSummary: nil,
            userConfirmed: nil,    // NULL for would_have rows
            outcome:       "would_have",
            reason:        reason
        )
        Task { [eventLog, log] in
            do {
                _ = try await eventLog.append(event: row)
                log.info("ActionGate: would_have row written tool=\(tool) turn_id=\(turnId)")
            } catch {
                log.error("ActionGate: failed to write would_have row tool=\(tool): \(error)")
            }
        }
    }

    // MARK: - Write-reversible tools blocked in background

    /// Returns true for tools that are Allow in the foreground but must be
    /// blocked in background to avoid clobbering user state unattended.
    ///
    /// Covers: files.write, files.edit (even inside workdir), ui.set_clipboard.
    private nonisolated func isWriteReversibleTool(_ tool: String) -> Bool {
        switch tool {
        case "files.write", "files.edit", "ui.set_clipboard":
            return true
        default:
            return false
        }
    }

    /// Persist a policy change to Keychain (non-fatal on error).
    private func persistPolicy(tool: String, policy: ToolPolicy) {
        // Fire-and-forget: errors are logged but never fatal.
        Task { [keychainStore, log] in
            do {
                try await keychainStore.savePolicy(tool: tool, policy: policy)
            } catch {
                log.warning("ActionGate: failed to persist policy tool=\(tool): \(error)")
            }
        }
    }

    /// Post a UNUserNotificationCenter banner when Echo needs user attention.
    /// Requires NSUserNotificationUsageDescription in Info.plist (already present).
    @MainActor
    private func postWaitingNotification(prompt: ConfirmPrompt) {
        let content = UNMutableNotificationContent()
        content.title = "Echo is waiting for your approval"
        content.body = "Tap to review: \(humanToolName(prompt.tool))"
        content.sound = .default
        // categoryIdentifier routes notification actions to the chat window
        // (tapping opens the app).
        content.categoryIdentifier = "ECHO_APPROVAL"

        let request = UNNotificationRequest(
            identifier: "echo-approval-\(UUID().uuidString)",
            content: content,
            trigger: nil   // deliver immediately
        )

        UNUserNotificationCenter.current().add(request) { _ in
            // Non-fatal: notification permission may not be granted.
            // The dock bounce still happens regardless.
        }
    }

    /// Check whether the given bundle id is not Echo itself.
    private nonisolated func isNonEchoBundleId(_ bundleId: String?, echoBundleId: String) -> Bool {
        guard let bundleId else {
            // nil bundle_id = frontmost app. Treat as non-Echo to be safe (tier-bump).
            return true
        }
        return bundleId != echoBundleId
    }

    /// Human-readable tool name for the confirmation sheet title.
    private nonisolated func humanToolName(_ tool: String) -> String {
        switch tool {
        case "exec.terminal":        return "Run Terminal Command"
        case "exec.js":              return "Run JavaScript"
        case "input.execute_macro":  return "Execute UI Macro"
        case "files.edit":           return "Edit File"
        case "files.write":          return "Write File"
        case "files.delete":         return "Delete File"
        case "ui.get_clipboard":     return "Read Clipboard"
        default:                     return tool
        }
    }

    /// Short args description for the confirm sheet body.
    private nonisolated func shortArgsSummary(tool: String, args: ToolArgs) -> String {
        switch args {
        case .terminal(let command, let cwd):
            let truncated = command.count > 200
                ? String(command.prefix(200)) + "…"
                : command
            let cwdStr = cwd.map { "cwd: \($0)" } ?? ""
            return cwdStr.isEmpty ? truncated : "\(truncated)\n\(cwdStr)"

        case .js(let code, let allowNetwork):
            let truncated = code.count > 200 ? String(code.prefix(200)) + "…" : code
            return allowNetwork ? "\(truncated)\n[allow_network=true]" : truncated

        case .screenAnalyze(let bundleId):
            return bundleId.map { "target: \($0)" } ?? "frontmost app"

        case .fileWrite(let path, _):
            return path

        case .generic:
            return ""
        }
    }

    /// One-line action description for the confirm sheet.
    private nonisolated func actionDescription(tool: String, args: ToolArgs) -> String {
        switch tool {
        case "exec.terminal":
            if case .terminal(let command, _) = args {
                let truncated = command.count > 80 ? String(command.prefix(80)) + "…" : command
                return "Run terminal command: `\(truncated)`"
            }
        case "exec.js":
            return "Execute JavaScript in a sandboxed Node.js process"
        case "input.execute_macro":
            return "Execute a UI macro sequence"
        case "files.edit":
            if case .fileWrite(let path, _) = args {
                return "Edit file: \(path)"
            }
        case "files.write":
            if case .fileWrite(let path, _) = args {
                return "Write file: \(path)"
            }
        case "files.delete":
            if case .fileWrite(let path, _) = args {
                return "Delete file: \(path)"
            }
        case "ui.get_clipboard":
            return "Read the system clipboard"
        default:
            break
        }
        return humanToolName(tool)
    }
}

// MARK: - Interpreter rule (public, testable)

extension DestructivePatterns {

    /// Returns true when `command` invokes a scripting interpreter with an
    /// inline-code flag, which means arbitrary code can be injected in the
    /// same invocation and should not be silently auto-approved.
    ///
    /// Interpreters checked: python, python3, perl, ruby, node, osascript,
    ///   php, lua, awk, sh, bash, zsh, dash, ksh.
    ///
    /// Trigger conditions (any one):
    ///   - flag `-c ` or `-e ` or `--command` (with trailing space or end-of-string)
    ///   - Ruby-specific: ` -r ` (require)
    ///   - Heredoc marker: `<<` followed by a word token (e.g. `<< EOF`)
    ///
    /// The effective first token is determined by skipping common prefix wrappers
    /// (sudo, env VAR=value, nice, nohup) with or without their own arguments.
    ///
    /// Precedence note: ActionGate calls this AFTER the destructive-pattern
    /// matcher. The Always-allow setting for exec.terminal is respected ONLY when
    /// BOTH this method returns false AND the destructive matcher returns nil.
    static func requiresConfirmDueToInterpreter(command: String) -> Bool {

        let interpreters: Set<String> = [
            "python", "python3", "perl", "ruby", "node",
            "osascript", "php", "lua", "awk",
            "sh", "bash", "zsh", "dash", "ksh",
        ]

        // Tokenise the leading part of the command enough to find the first
        // "real" executable (skipping wrappers).
        let tokens = tokenize(command)
        let interpreter = firstInterpreterToken(from: tokens, interpreters: interpreters)
        guard interpreter != nil else { return false }

        // Check for inline-code flags anywhere in the command string.
        let hasInlineFlag =
            command.contains("-c ") || command.hasSuffix("-c") ||
            command.contains("-e ") || command.hasSuffix("-e") ||
            command.contains("--command") ||
            command.contains(" -r ")   // Ruby require (flanked by spaces to avoid -rf etc.)

        // Check for heredoc marker: << followed by optional whitespace + word.
        let hasHeredoc = _heredocRegex.firstMatch(
            in: command,
            range: NSRange(command.startIndex..., in: command)
        ) != nil

        return hasInlineFlag || hasHeredoc
    }

    /// Regex: `<<\s*\w+` (heredoc marker).
    ///
    /// The force-try is safe: the pattern is a compile-time string literal
    /// and has been validated to be a syntactically correct NSRegularExpression.
    /// It cannot fail at runtime; if it did, the bug would be caught immediately
    /// at app startup on the very first call to requiresConfirmDueToInterpreter.
    /// Hoisted to a static let so the regex is compiled once.
    // swiftlint:disable:next force_try
    private static let _heredocRegex: NSRegularExpression =
        try! NSRegularExpression(pattern: #"<<\s*\w+"#, options: [])

    /// Lex the first ~20 whitespace-separated tokens from `command`.
    private static func tokenize(_ command: String) -> [Substring] {
        command.split(separator: " ", maxSplits: 20, omittingEmptySubsequences: true)
    }

    /// Walk tokens, skipping sudo / env VAR=val / nice / nohup, and return
    /// the basename of the first non-wrapper token if it is an interpreter.
    private static func firstInterpreterToken(
        from tokens: [Substring],
        interpreters: Set<String>
    ) -> String? {
        let wrappers: Set<String> = ["sudo", "nice", "nohup", "env"]

        var idx = 0
        while idx < tokens.count {
            let tok = String(tokens[idx])
            let base = URL(fileURLWithPath: tok).lastPathComponent

            if wrappers.contains(base) {
                // Skip this wrapper token. Also skip any following VAR=value tokens
                // that look like environment assignments.
                idx += 1
                while idx < tokens.count {
                    let next = String(tokens[idx])
                    if next.contains("=") && !next.hasPrefix("-") {
                        idx += 1
                    } else {
                        break
                    }
                }
                continue
            }

            // Non-wrapper token found: check if it's an interpreter.
            if interpreters.contains(base) {
                return base
            }
            // First non-wrapper token is not an interpreter; stop.
            return nil
        }
        return nil
    }
}
