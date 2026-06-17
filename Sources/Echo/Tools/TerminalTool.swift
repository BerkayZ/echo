/// Tools/TerminalTool.swift
/// exec.terminal RPC handler.
///
/// Params:  { command, cwd?, env?, timeout_ms, requires_confirmation, turn_id? }
/// Returns: { stdout, stderr, exit_code, duration_ms }
///
/// Pre-flight order (all before Process.run()):
///   1. DestructivePatterns.firstMatch: AlwaysBlock -> -32000; Confirm-tier -> force Confirm.
///   2. DestructivePatterns.requiresConfirmDueToInterpreter: force Confirm (categorical).
///   3. ActionGate.evaluate: Allow / Confirm / Block.
///   4. On Confirm: presentConfirmation; user pick drives proceed / -32001.
///
/// Process environment (does NOT inherit parent env):
///   Allow-list:
///     HOME, LANG, USER, LOGNAME, TMPDIR, TERM  (from parent if present)
///     PATH = <bundled-bin>:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
///   Caller env dict merged on top after stripping credential-shaped keys.
///
/// Timeout: min(timeout_ms, 60_000). On expiry: SIGTERM -> 500ms -> SIGKILL.
///   exit_code = -9, stderr appended with "\n[TIMEOUT after Xs]".
///
/// Secret redaction: stdout + stderr scrubbed by SecretScanner before
///   returning the RPC result and before writing events.db result_summary.
///   command_full is NOT scrubbed (user's verbatim command).

import Foundation
import os

// MARK: - Param / Result types

struct ExecTerminalParams: Codable, Sendable {
    let command: String
    let cwd: String?
    let env: [String: String]?
    let timeout_ms: Int?
    /// ADVISORY ONLY in v1: ActionGate is always consulted regardless of the model's hint.
    /// The flag is kept in the schema for future use (e.g., to allow the model to request
    /// stricter scrutiny on a specific call). Removing it would be a breaking change to
    /// the Bedrock tool schema.
    let requires_confirmation: Bool?
    let turn_id: String?
}

struct ExecTerminalResult: Codable, Sendable {
    let stdout: String
    let stderr: String
    let exit_code: Int32
    let duration_ms: Int
}

// MARK: - TerminalTool

/// Implements the `exec.terminal` RPC method.
/// Stateless: create once and register.
final class TerminalTool: Sendable {

    private let log = EchoLogger.tools

    // MARK: - Handler factory

    func makeHandler(actionGate: ActionGate, eventLog: EventLog) -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else {
                throw RPCError(code: RPCError.internalError,
                               message: "TerminalTool deallocated", data: nil)
            }
            return try await self.handle(params: params, actionGate: actionGate, eventLog: eventLog)
        }
    }

    // MARK: - Main handler

    private func handle(
        params: AnyCodable?,
        actionGate: ActionGate,
        eventLog: EventLog
    ) async throws -> AnyCodable? {

        let p = try decodeParams(params, as: ExecTerminalParams.self)
        let turnId = p.turn_id ?? "unknown"
        let start = Date()

        // ── 1. Destructive-pattern pre-flight ───────────────────────────────
        var matchedRule: DestructiveRule? = nil
        if let rule = DestructivePatterns.firstMatch(in: p.command) {
            if rule.policy == .alwaysBlock {
                let reason = "pattern:\(rule.id):always_block"
                log.warning("TerminalTool: always_block command rule=\(rule.id)")
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId,
                    tool: "exec.terminal",
                    argsSummary: argsSummary(p),
                    userConfirmed: 0,
                    outcome: "blocked",
                    reason: reason,
                    commandFull: p.command,
                    durationMs: elapsed(start)
                ))
                throw RPCError(
                    code: RPCError.toolPermDenied,
                    message: "exec.terminal blocked by rule '\(rule.id)': \(rule.uiCopy ?? "always_block")",
                    data: AnyCodable(["reason": reason])
                )
            }
            // Confirm-tier rule: carry through to gate with forceConfirm.
            matchedRule = rule
        }

        // ── 2. Interpreter rule (categorical) ──────────────────────────────
        let interpreterForced = DestructivePatterns.requiresConfirmDueToInterpreter(command: p.command)

        // ── 3. ActionGate evaluation ────────────────────────────────────────
        let gateArgs = ToolArgs.terminal(command: p.command, cwd: p.cwd)
        var decision = await actionGate.evaluate(
            tool: "exec.terminal",
            args: gateArgs,
            turnId: turnId,
            context: GateContext(
                presentation: extractPresentation(params),
                heartbeatTurnId: extractHeartbeatTurnId(params)
            )
        )

        // If a Confirm-tier destructive rule or interpreter rule fired, upgrade
        // Allow → Confirm (the gate may have returned Allow if user set always-allow,
        // but these two rules are categorical overrides).
        if case .allow = decision {
            if matchedRule != nil || interpreterForced {
                let isTierBumped: Bool
                // We can't query turn state directly from outside the actor; the
                // gate's buildConfirm already handles tier-bump for its own path.
                // For the force-confirm override we default isTierBumped to false
                // (the gate would have set it if the tier-bump was in effect, but
                // since we're overriding an Allow we need to be conservative).
                isTierBumped = false
                let prompt = ConfirmPrompt(
                    tool: "exec.terminal",
                    actionDescription: "Run terminal command: `\(String(p.command.prefix(80)))`",
                    argsSummary: buildArgsSummaryForPrompt(p),
                    isDestructive: matchedRule != nil,
                    isTierBumped: isTierBumped,
                    destructiveCopy: matchedRule?.uiCopy,
                    isInterpreterForced: interpreterForced
                )
                decision = .confirm(prompt)
            }
        }

        // ── 4. Gate outcome: Block ──────────────────────────────────────────
        if case .block(let reason) = decision {
            log.warning("TerminalTool: blocked turn=\(turnId) reason=\(reason)")
            _ = try? await eventLog.append(event: EventRow(
                turnId: turnId,
                tool: "exec.terminal",
                argsSummary: argsSummary(p),
                userConfirmed: 0,
                outcome: "blocked",
                reason: reason,
                commandFull: p.command,
                durationMs: elapsed(start)
            ))
            throw RPCError(
                code: RPCError.toolPermDenied,
                message: "exec.terminal blocked: \(reason)",
                data: AnyCodable(["reason": reason])
            )
        }

        // ── 5. Gate outcome: Confirm ────────────────────────────────────────
        var userConfirmed = 0
        if case .confirm(let prompt) = decision {
            let userDecision = await actionGate.presentConfirmation(prompt: prompt)
            await actionGate.record(
                tool: "exec.terminal",
                args: gateArgs,
                decision: userDecision,
                turnId: turnId
            )

            switch userDecision {
            case .cancel:
                log.info("TerminalTool: user cancelled turn=\(turnId)")
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId,
                    tool: "exec.terminal",
                    argsSummary: argsSummary(p),
                    userConfirmed: 0,
                    outcome: "cancelled",
                    reason: "user_rejected",
                    commandFull: p.command,
                    durationMs: elapsed(start)
                ))
                throw RPCError(
                    code: RPCError.userCancelled,
                    message: "exec.terminal cancelled by user",
                    data: nil
                )
            case .allowOnce, .allowThisTurn, .allowAlways:
                userConfirmed = 1
            }
        }

        // ── 6. Execute the process ─────────────────────────────────────────
        let execResult: ExecTerminalResult
        do {
            execResult = try await runProcess(p)
        } catch {
            let reason = "process_launch_failed: \(error.localizedDescription)"
            _ = try? await eventLog.append(event: EventRow(
                turnId: turnId,
                tool: "exec.terminal",
                argsSummary: argsSummary(p),
                resultSummary: String("error: \(reason)".prefix(200)),
                userConfirmed: userConfirmed,
                outcome: "error",
                reason: reason,
                commandFull: p.command,
                durationMs: elapsed(start)
            ))
            throw RPCError(
                code: RPCError.internalError,
                message: "exec.terminal: process launch failed: \(error.localizedDescription)",
                data: nil
            )
        }

        // ── 7. Audit ───────────────────────────────────────────────────────
        let outcome = (execResult.exit_code == 0) ? "success" : "error"
        let reason: String? = (execResult.exit_code != 0)
            ? "exit_code_\(execResult.exit_code)"
            : nil
        let resultSummaryText = "exit=\(execResult.exit_code); stdout_bytes=\(execResult.stdout.utf8.count); stderr_bytes=\(execResult.stderr.utf8.count); duration_ms=\(execResult.duration_ms)"

        _ = try? await eventLog.append(event: EventRow(
            turnId: turnId,
            tool: "exec.terminal",
            argsSummary: argsSummary(p),
            resultSummary: String(resultSummaryText.prefix(200)),
            userConfirmed: userConfirmed,
            outcome: outcome,
            reason: reason,
            commandFull: p.command,
            durationMs: execResult.duration_ms
        ))

        log.info("TerminalTool: exit=\(execResult.exit_code) duration=\(execResult.duration_ms)ms turn=\(turnId)")

        return try encodeResult(execResult)
    }

    // MARK: - Process execution

    private func runProcess(_ p: ExecTerminalParams) async throws -> ExecTerminalResult {
        let timeoutMs = min(p.timeout_ms ?? 30_000, 60_000)
        let startWall = Date()

        // Build environment (narrow allow-list; do NOT inherit parent env).
        var env = narrowEnv()
        if let callerEnv = p.env {
            for (k, v) in callerEnv where !isCredentialShapedKey(k) {
                env[k] = v
            }
        }

        // Resolve CWD.
        let cwdURL: URL
        if let cwd = p.cwd, !cwd.isEmpty {
            let expanded = NSString(string: cwd).expandingTildeInPath
            cwdURL = URL(fileURLWithPath: expanded)
        } else {
            cwdURL = URL(fileURLWithPath: EchoAppPaths.workdirPath)
        }

        // Set up the process.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", p.command]
        process.environment = env
        process.currentDirectoryURL = cwdURL

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // Use an actor-based accumulator to thread-safely collect output.
        let collector = OutputCollector()

        // Set up async reading using notifications.
        stdoutPipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if !data.isEmpty {
                Task { await collector.append(stdout: data) }
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if !data.isEmpty {
                Task { await collector.append(stderr: data) }
            }
        }

        // Launch.
        try process.run()

        // Wait for process exit with timeout via Task.
        let didTimeout = await withTaskGroup(of: Bool.self) { group in
            // Watcher task: waits for process to exit.
            group.addTask {
                await withCheckedContinuation { cont in
                    DispatchQueue.global(qos: .utility).async {
                        process.waitUntilExit()
                        cont.resume(returning: false)
                    }
                }
            }
            // Timeout task.
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
                if process.isRunning {
                    process.terminate() // SIGTERM
                    // Give the process 500ms to respond to SIGTERM.
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    if process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                    }
                    return true  // timed out
                }
                return false  // already exited before timeout
            }

            // Return the result of whichever task finishes first.
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }

        // Close readability handlers and drain remaining data.
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        let remainingStdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let remainingStderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        await collector.append(stdout: remainingStdout)
        await collector.append(stderr: remainingStderr)

        let durationMs = Int(Date().timeIntervalSince(startWall) * 1000)

        var stdoutStr = await collector.stdoutString()
        var stderrStr = await collector.stderrString()
        var exitCode = process.terminationStatus

        if didTimeout || process.terminationReason == .uncaughtSignal {
            exitCode = -9
            let timeoutSec = timeoutMs / 1000
            stderrStr += "\n[TIMEOUT after \(timeoutSec)s]"
        }

        // ── Secret redaction (BEFORE returning result AND BEFORE events.db) ──
        stdoutStr = SecretScanner.redact(stdoutStr)
        stderrStr = SecretScanner.redact(stderrStr)

        return ExecTerminalResult(
            stdout: stdoutStr,
            stderr: stderrStr,
            exit_code: exitCode,
            duration_ms: durationMs
        )
    }

    // MARK: - Environment construction

    /// Narrow environment: only safe, non-credential vars from the process environment.
    private func narrowEnv() -> [String: String] {
        let parentEnv = ProcessInfo.processInfo.environment
        var env: [String: String] = [:]

        let allowed = ["HOME", "LANG", "USER", "LOGNAME", "TMPDIR", "TERM"]
        for key in allowed {
            if let val = parentEnv[key] { env[key] = val }
        }

        // PATH: bundled bins + standard system paths.
        let bundledBin = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Resources/bin")
            .path
        env["PATH"] = "\(bundledBin):/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

        return env
    }

    /// Returns true when a caller-supplied env key looks like a credential.
    private func isCredentialShapedKey(_ key: String) -> Bool {
        let upper = key.uppercased()
        let blocked = [
            "AWS_ACCESS_KEY", "AWS_SECRET", "AWS_SESSION_TOKEN", "AWS_SECURITY_TOKEN",
            "SECRET", "TOKEN", "PASSWORD", "PASSWD", "API_KEY", "APIKEY",
            "PRIVATE_KEY", "PRIVATE_TOKEN",
        ]
        for pattern in blocked where upper.contains(pattern) {
            return true
        }
        return false
    }

    // MARK: - Audit helpers

    private func argsSummary(_ p: ExecTerminalParams) -> String {
        let cmdPrefix = String(p.command.prefix(200))
        let cwdPart = p.cwd.map { "; cwd=\($0)" } ?? ""
        let lenPart = "; len=\(p.command.count)"
        return String((cmdPrefix + cwdPart + lenPart).prefix(500))
    }

    private func buildArgsSummaryForPrompt(_ p: ExecTerminalParams) -> String {
        let truncated = p.command.count > 200
            ? String(p.command.prefix(200)) + "…"
            : p.command
        if let cwd = p.cwd {
            return "\(truncated)\ncwd: \(cwd)"
        }
        return truncated
    }

    private func elapsed(_ since: Date) -> Int {
        Int(Date().timeIntervalSince(since) * 1000)
    }

    // MARK: - Codec helpers

    private func decodeParams<T: Decodable>(_ params: AnyCodable?, as type: T.Type) throws -> T {
        guard let params else {
            throw RPCError(code: RPCError.invalidParams,
                           message: "\(type): params are required", data: nil)
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: params.jsonCompatible)
            return try JSONDecoder().decode(type, from: data)
        } catch let rpcErr as RPCError {
            throw rpcErr
        } catch {
            throw RPCError(code: RPCError.invalidParams,
                           message: "\(type): invalid params: \(error.localizedDescription)",
                           data: nil)
        }
    }

    private func encodeResult<T: Encodable>(_ value: T) throws -> AnyCodable {
        // Encode to JSON then decode via AnyCodable.init(from:) so that numeric
        // values are stored as Swift Int/Double (not NSNumber), which lets
        // AnyCodable.jsonCompatible round-trip correctly through the RPC layer.
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(AnyCodable.self, from: data)
    }
}

// MARK: - OutputCollector

/// Actor that accumulates stdout/stderr data from readability handlers.
private actor OutputCollector {
    private var stdoutChunks: [Data] = []
    private var stderrChunks: [Data] = []

    func append(stdout data: Data) { if !data.isEmpty { stdoutChunks.append(data) } }
    func append(stderr data: Data) { if !data.isEmpty { stderrChunks.append(data) } }

    func stdoutString() -> String {
        let combined = stdoutChunks.reduce(Data(), +)
        return String(data: combined, encoding: .utf8)
            ?? String(data: combined, encoding: .isoLatin1)
            ?? ""
    }

    func stderrString() -> String {
        let combined = stderrChunks.reduce(Data(), +)
        return String(data: combined, encoding: .utf8)
            ?? String(data: combined, encoding: .isoLatin1)
            ?? ""
    }
}
