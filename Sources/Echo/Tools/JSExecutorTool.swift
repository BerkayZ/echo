/// Tools/JSExecutorTool.swift
/// `exec.js` RPC handler.
///
/// Params:  `{ code: String, timeout_ms: Int, allow_network?: Bool }`
/// Returns: `{ stdout: String, stderr: String, error?: String }`
///
/// ## Sandbox model (dual-layer):
///
///   OUTER LAYER: sandbox-exec(1) kernel enforcement.
///     The Node child process is wrapped in `sandbox-exec -f <profile>` using
///     the SBPL profile rendered from echo-node-sandbox.sb.template. This
///     enforces at the kernel/syscall level:
///       - DENY network*          when allow_network=false (load-bearing)
///       - ALLOW network*         when allow_network=true
///       - DENY process-exec*     (no spawning child processes)
///       - DENY file-write*       outside run_dir
///       - DENY file-read*        outside run_dir, node bundle, system paths
///     sandbox-exec is technically deprecated by Apple (no removal timeline as of
///     macOS 15). Fallback: if /usr/bin/sandbox-exec is missing at runtime, we
///     log CRITICAL and fall back to non-sandboxed Node. No silent degradation.
///     See the template file for full deprecation risk documentation.
///
///   INNER LAYER: Node --permission flag set.
///     Node is spawned with:
///       --permission
///       --allow-fs-read=<run_dir>
///       --allow-fs-write=<run_dir>
///       --no-addons
///       --disable-proto=delete
///     This is the in-process V8-layer gate; remains in place as the inner layer.
///
///   Network note: Node 24.x removed `--allow-net`. The sandbox-exec profile
///   provides the kernel-level network gate.
///   allow_network=false blocks at BOTH layers:
///     - sandbox-exec: (deny network*) blocks all socket syscalls
///     - ActionGate: always-Confirm when allow_network=true
///
/// ## Run directory lifecycle:
///   - Created fresh per call at `~/Library/Application Support/Echo/temp/runs/<uuid>/`
///   - `main.mjs` is written there with the user's code verbatim
///   - The rendered sandbox profile is written to `<run_dir>/.sandbox.sb`
///   - Cleaned up (best-effort) after the call regardless of outcome
///
/// ## Result field:
///   `result` is unset (null). stdout/stderr are the primary output.
///   A future version may wrap the script to capture the final expression value.

import Foundation
import CryptoKit
import Darwin
import os

// MARK: - Param / Result types

struct JSExecParams: Codable, Sendable {
    let code: String
    let timeout_ms: Int
    let allow_network: Bool?
}

/// The RPC response shape for exec.js.
/// `result` is unset; stdout/stderr are the primary output.
struct JSExecResult: Codable, Sendable {
    let stdout: String
    let stderr: String
    let error: String?
}

// MARK: - JSExecutorError

enum JSExecutorError: Error, Sendable {
    case nodeNotFound
    case runDirCreateFailed(underlying: Error)
    case scriptWriteFailed(underlying: Error)
    case sandboxProfileWriteFailed(underlying: Error)
    case timeout
    case internalError(String)
}

// MARK: - JSExecutorTool

/// Implements the `exec.js` RPC method.
/// Stateless: instantiate once and register with the RPCClient.
final class JSExecutorTool: Sendable {

    private let log = EchoLogger(subsystem: "com.echo.tools", category: "JSExecutor")

    // MARK: - Constants

    /// Maximum timeout the caller may request (capped, same as exec.terminal).
    static let maxTimeoutMs: Int = 60_000

    /// SIGKILL grace period after SIGTERM (seconds).
    static let killGraceSec: Double = 2.0

    /// Path to sandbox-exec. Constant on macOS; checked at call time.
    static let sandboxExecPath = "/usr/bin/sandbox-exec"

    /// Whether sandbox-exec is available on this system.
    /// Cached on first call. sandbox-exec ships with every macOS since 10.5;
    /// missing only on non-standard installs. If missing we fall back and log CRITICAL.
    static let sandboxExecAvailable: Bool = {
        FileManager.default.fileExists(atPath: JSExecutorTool.sandboxExecPath)
    }()

    // MARK: - Handler (with ActionGate + EventLog)

    func makeHandler(actionGate: ActionGate, eventLog: EventLog) -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else {
                throw RPCError(code: RPCError.internalError,
                               message: "JSExecutorTool deallocated", data: nil)
            }
            return try await self.handle(params: params,
                                         actionGate: actionGate,
                                         eventLog: eventLog)
        }
    }

    // MARK: - Private main handler

    private func handle(
        params rawParams: AnyCodable?,
        actionGate: ActionGate,
        eventLog: EventLog
    ) async throws -> AnyCodable? {

        let start = Date()

        // ── 1. Decode params ─────────────────────────────────────────────────
        let p = try decodeParams(rawParams)
        let allowNetwork = p.allow_network ?? false
        let timeoutMs    = min(p.timeout_ms, JSExecutorTool.maxTimeoutMs)

        // ── 2. Extract turn_id (best-effort) ─────────────────────────────────
        let turnId = Self.extractTurnId(rawParams) ?? "unknown"

        // ── 3. ActionGate pre-flight ──────────────────────────────────────────
        let decision = await actionGate.evaluate(
            tool: "exec.js",
            args: .js(code: p.code, allowNetwork: allowNetwork),
            turnId: turnId,
            context: GateContext(
                presentation: extractPresentation(rawParams),
                heartbeatTurnId: extractHeartbeatTurnId(rawParams)
            )
        )

        switch decision {
        case .block(let reason):
            let durationMs = Int(Date().timeIntervalSince(start) * 1000)
            _ = try? await eventLog.append(event: EventRow(
                turnId: turnId,
                tool: "exec.js",
                argsSummary: Self.argsSummary(code: p.code, allowNetwork: allowNetwork),
                userConfirmed: 0,
                outcome: "blocked",
                reason: reason,
                commandFull: p.code,
                durationMs: durationMs
            ))
            throw RPCError(code: RPCError.toolPermDenied,
                           message: "exec.js blocked: \(reason)", data: nil)

        case .confirm(let prompt):
            let choice = await actionGate.presentConfirmation(prompt: prompt)
            await actionGate.record(
                tool: "exec.js",
                args: .js(code: p.code, allowNetwork: allowNetwork),
                decision: choice,
                turnId: turnId
            )
            if choice == .cancel {
                let durationMs = Int(Date().timeIntervalSince(start) * 1000)
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId,
                    tool: "exec.js",
                    argsSummary: Self.argsSummary(code: p.code, allowNetwork: allowNetwork),
                    userConfirmed: 0,
                    outcome: "cancelled",
                    commandFull: p.code,
                    durationMs: durationMs
                ))
                throw RPCError(code: RPCError.userCancelled,
                               message: "exec.js cancelled by user", data: nil)
            }
            // fall through to execute

        case .allow:
            break
        }

        let userConfirmed: Int = {
            if case .confirm = decision { return 1 }
            return 0
        }()

        // ── 4. Execute in sandbox ────────────────────────────────────────────
        let execResult: JSExecOutcome
        do {
            execResult = try await runInSandbox(
                code: p.code,
                allowNetwork: allowNetwork,
                timeoutMs: timeoutMs
            )
        } catch let jsErr as JSExecutorError {
            let durationMs = Int(Date().timeIntervalSince(start) * 1000)
            let errorMsg = "\(jsErr)"
            _ = try? await eventLog.append(event: EventRow(
                turnId: turnId,
                tool: "exec.js",
                argsSummary: Self.argsSummary(code: p.code, allowNetwork: allowNetwork),
                resultSummary: "internal_error: \(String(errorMsg.prefix(200)))",
                userConfirmed: userConfirmed,
                outcome: "error",
                reason: errorMsg,
                commandFull: p.code,
                durationMs: durationMs
            ))
            throw RPCError(code: RPCError.internalError,
                           message: "exec.js internal error: \(errorMsg)", data: nil)
        }

        // ── 5. SecretScanner redaction ───────────────────────────────────────
        let redactedStdout = SecretScanner.redact(execResult.stdout)
        let redactedStderr = SecretScanner.redact(execResult.stderr)

        // ── 6. Audit row ─────────────────────────────────────────────────────
        let durationMs = Int(Date().timeIntervalSince(start) * 1000)
        let outcome    = execResult.exitCode == 0 ? "success" : "error"
        let resultSummary = Self.buildResultSummary(
            exitCode: execResult.exitCode,
            stdout: redactedStdout,
            stderr: redactedStderr,
            timedOut: execResult.timedOut
        )

        _ = try? await eventLog.append(event: EventRow(
            turnId: turnId,
            tool: "exec.js",
            argsSummary: Self.argsSummary(code: p.code, allowNetwork: allowNetwork),
            resultSummary: resultSummary,
            userConfirmed: userConfirmed,
            outcome: outcome,
            commandFull: p.code,
            durationMs: durationMs
        ))

        // ── 7. Build response ────────────────────────────────────────────────
        let errorField: String?
        if execResult.timedOut {
            errorField = "Script execution timed out after \(timeoutMs) ms"
        } else if execResult.exitCode != 0 {
            // Surface non-zero exit as the error field; stderr is the detail.
            let stderrHead = redactedStderr.isEmpty
                ? "exit code \(execResult.exitCode)"
                : String(redactedStderr.prefix(512))
            errorField = stderrHead
        } else {
            errorField = nil
        }

        let result = JSExecResult(
            stdout: redactedStdout,
            stderr: redactedStderr,
            error: errorField
        )

        let encoded = try JSONEncoder().encode(result)
        let obj = try JSONSerialization.jsonObject(with: encoded)
        return AnyCodable(obj)
    }

    // MARK: - Sandbox execution

    private struct JSExecOutcome {
        var stdout:   String
        var stderr:   String
        var exitCode: Int32
        var timedOut: Bool
    }

    private func runInSandbox(
        code: String,
        allowNetwork: Bool,
        timeoutMs: Int
    ) async throws -> JSExecOutcome {

        // ── a. Create a fresh run directory ──────────────────────────────────
        let runId      = UUID().uuidString
        let runDirRaw  = EchoAppPaths.runURL(id: runId)

        do {
            try FileManager.default.createDirectory(
                at: runDirRaw, withIntermediateDirectories: true)
        } catch {
            throw JSExecutorError.runDirCreateFailed(underlying: error)
        }

        // Resolve symlinks so that --allow-fs-read/write paths match what
        // Node's realpath() sees. On macOS, /var/folders → /private/var/folders.
        let runDir = runDirRaw.resolvingSymlinksInPath()

        // ── b. TMPDIR sub-directory ───────────────────────────────────────
        let tmpSubdir = runDir.appendingPathComponent("tmp", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: tmpSubdir, withIntermediateDirectories: true)

        // ── c. Write main.mjs ─────────────────────────────────────────────
        let scriptURL = runDir.appendingPathComponent("main.mjs")
        do {
            try code.write(to: scriptURL, atomically: true, encoding: .utf8)
        } catch {
            try? FileManager.default.removeItem(at: runDir)
            throw JSExecutorError.scriptWriteFailed(underlying: error)
        }

        // ── d. Defer run-dir cleanup (best-effort) ─────────────────────────
        defer {
            try? FileManager.default.removeItem(at: runDir)
        }

        // ── e. Resolve the Node binary ────────────────────────────────────
        let nodePath = resolveNodePath()
        guard FileManager.default.fileExists(atPath: nodePath) ||
              !nodePath.hasPrefix("/") else {
            // If we computed an absolute path but it doesn't exist, verify.
            throw JSExecutorError.nodeNotFound
        }

        // ── f. Node version check (informational, non-fatal) ──────────────
        checkNodeVersion(nodePath: nodePath)

        // ── g. Render and write the sandbox-exec profile ──────────────────
        //
        // Wrap Node in a sandbox-exec profile that enforces network/FS/spawn
        // restrictions at the kernel level. The profile is rendered from
        // echo-node-sandbox.sb.template by substituting __RUN_DIR__,
        // __NODE_DIR__, and __ALLOW_NETWORK__.
        //
        // If sandbox-exec is unavailable (should not happen on standard macOS),
        // we fall back to non-sandboxed Node and emit a CRITICAL log.
        let useSandboxExec = JSExecutorTool.sandboxExecAvailable
        var sandboxProfileURL: URL? = nil

        if useSandboxExec {
            let nodeDir = resolveNodeDir()
            let networkRule = allowNetwork ? "(allow network*)" : "(deny network*)"

            do {
                let profile = try renderSandboxProfile(
                    runDir: runDir.path,
                    nodeDir: nodeDir,
                    networkRule: networkRule
                )
                let profileURL = runDir.appendingPathComponent(".sandbox.sb")
                try profile.write(to: profileURL, atomically: true, encoding: .utf8)
                sandboxProfileURL = profileURL
            } catch {
                throw JSExecutorError.sandboxProfileWriteFailed(underlying: error)
            }
        } else {
            // CRITICAL: sandbox-exec is unavailable. Network isolation relies solely
            // on ActionGate confirmation. This should never occur on a standard macOS
            // installation. Log loudly and continue; silent failure would be worse.
            log.error("exec.js: /usr/bin/sandbox-exec NOT FOUND. " +
                      "Kernel-level network/FS sandbox is INACTIVE. " +
                      "Only ActionGate confirmation protects network access. " +
                      "Kernel-level sandbox mitigations are INACTIVE on this system.")
        }

        // ── h. Build argv ─────────────────────────────────────────────────
        //
        // When sandbox-exec is available, the process launched is:
        //   /usr/bin/sandbox-exec -f <profile> <node> <node-flags> <script>
        //
        // Node flag set (do NOT add --disallow-code-generation-from-strings):
        //   --permission
        //   --allow-fs-read=<run_dir>
        //   --allow-fs-write=<run_dir>
        //   --no-addons
        //   --disable-proto=delete
        //
        // Network note: --allow-net was removed in Node 22+. The sandbox-exec
        // profile is the kernel-level network gate. Node's --permission
        // still handles FS + child_process at the V8 layer (inner defense).
        let nodeFlags: [String] = [
            "--permission",
            "--allow-fs-read=\(runDir.path)",
            "--allow-fs-write=\(runDir.path)",
            "--no-addons",
            "--disable-proto=delete",
            scriptURL.path,
        ]

        let executablePath: String
        var args: [String]

        if useSandboxExec, let profileURL = sandboxProfileURL {
            executablePath = JSExecutorTool.sandboxExecPath
            // sandbox-exec argv: sandbox-exec -f <profile> <node> <node-flags...>
            args = ["-f", profileURL.path, nodePath] + nodeFlags
        } else {
            executablePath = nodePath
            args = nodeFlags
        }

        // ── i. Environment (explicitly constructed, no inheritance) ────────
        let resourcesBinPath: String = {
            if let bundleURL = Bundle.main.bundleURL
                .appendingPathComponent("Contents/Resources/bin", isDirectory: true)
                .absoluteURL as URL? {
                return bundleURL.path
            }
            return "/usr/bin"
        }()
        let environment: [String: String] = [
            "PATH":         "\(resourcesBinPath):/usr/bin:/bin",
            "HOME":         runDir.path,
            "TMPDIR":       tmpSubdir.path,
            "NODE_OPTIONS": "",
            "LANG":         "en_US.UTF-8",
        ]

        // ── j. Spawn process ──────────────────────────────────────────────
        let proc            = Process()
        proc.executableURL  = URL(fileURLWithPath: executablePath)
        proc.arguments      = args
        proc.environment    = environment
        proc.currentDirectoryURL = runDir

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError  = stderrPipe
        proc.standardInput  = FileHandle.nullDevice

        // ── k. Launch and enforce timeout ─────────────────────────────────
        do {
            try proc.run()
        } catch {
            throw JSExecutorError.internalError("Node launch failed: \(error)")
        }

        let sandboxLabel = useSandboxExec ? "sandbox-exec+node" : "node(NO-SANDBOX-CRITICAL)"
        log.info("exec.js: launched \(sandboxLabel) pid=\(proc.processIdentifier) timeout=\(timeoutMs)ms allow_network=\(allowNetwork)")

        // Use a Task to enforce the timeout.
        let timeoutTask = Task {
            try await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
            if proc.isRunning {
                log.warning("exec.js: timeout reached, sending SIGTERM pid=\(proc.processIdentifier)")
                proc.terminate()
                // Grace period before SIGKILL escalation.
                try? await Task.sleep(nanoseconds: UInt64(JSExecutorTool.killGraceSec * 1e9))
                if proc.isRunning {
                    // Foundation.Process has no kill() method; use Darwin.kill() directly
                    // to send SIGKILL (the only signal guaranteed to reap an ignoring process).
                    // TerminalTool uses the same pattern.
                    log.warning("exec.js: SIGKILL escalation pid=\(proc.processIdentifier)")
                    Darwin.kill(proc.processIdentifier, SIGKILL)
                }
            }
        }
        defer { timeoutTask.cancel() }

        // Collect stdout/stderr on background threads via async wrappers.
        // Read both pipes concurrently, then wait for the process to finish.
        async let stdoutFuture = readPipeData(stdoutPipe)
        async let stderrFuture = readPipeData(stderrPipe)

        // Wait for process completion.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            proc.terminationHandler = { _ in continuation.resume() }
            // If already terminated before handler set (race), resume immediately.
            if !proc.isRunning { continuation.resume() }
        }

        let outData  = await stdoutFuture
        let errData  = await stderrFuture
        timeoutTask.cancel()

        let exitCode  = proc.terminationStatus
        let timedOut  = proc.terminationReason == .uncaughtSignal && exitCode != 0

        let stdout = String(data: outData, encoding: .utf8)
            ?? String(data: outData, encoding: .isoLatin1)
            ?? "<non-UTF-8 stdout>"
        let stderr = String(data: errData, encoding: .utf8)
            ?? String(data: errData, encoding: .isoLatin1)
            ?? "<non-UTF-8 stderr>"

        log.info("exec.js: exit=\(exitCode) stdout=\(outData.count)B stderr=\(errData.count)B timedOut=\(timedOut)")

        return JSExecOutcome(
            stdout:   stdout,
            stderr:   stderr,
            exitCode: exitCode,
            timedOut: timedOut
        )
    }

    // MARK: - Helpers

    /// Resolve the path to the bundled Node.js *directory* (not the binary).
    /// Used for the sandbox profile __NODE_DIR__ substitution so the profile
    /// allows reading the Node installation tree.
    private func resolveNodeDir() -> String {
        if let bundleURL = Bundle.main.bundleURL as URL? {
            let nodeDir = bundleURL
                .appendingPathComponent("Contents/Resources/node", isDirectory: true)
                .path
            if FileManager.default.fileExists(atPath: nodeDir) {
                return nodeDir
            }
        }
        // Dev fallback: resolve from the node binary on PATH.
        let nodePath = resolveNodePath()
        if nodePath.hasSuffix("/bin/node") {
            // Strip /bin/node to get the node installation root.
            return String(nodePath.dropLast("/bin/node".count))
        }
        // Last resort: allow the directory containing the binary.
        return URL(fileURLWithPath: nodePath).deletingLastPathComponent()
            .deletingLastPathComponent().path
    }

    /// Render the sandbox-exec SBPL profile from the template embedded in the bundle.
    /// Substitutes __RUN_DIR__, __NODE_DIR__, __ALLOW_NETWORK__.
    ///
    /// Template location: Contents/Resources/echo-node-sandbox.sb.template
    /// Falls back to reading from the Sources tree in dev builds (via ECHO_REPO_ROOT env).
    ///
    /// Lookup order:
    ///   1. Bundle.module  - SwiftPM-generated accessor; works in `swift test` and `swift run`.
    ///   2. Bundle.main    - production .app where resources live under Contents/Resources/.
    ///   3. ECHO_REPO_ROOT - ad-hoc dev scripts where neither bundle is set up.
    ///   4. Error          - sandboxProfileWriteFailed with a clear message.
    private func renderSandboxProfile(
        runDir: String,
        nodeDir: String,
        networkRule: String
    ) throws -> String {
        let template: String

        // 1. SwiftPM module bundle: works in `swift test` and `swift run`.
        //    Bundle.module is auto-generated by SwiftPM when the target declares resources.
        if let bundlePath = Bundle.module.path(forResource: "echo-node-sandbox.sb",
                                               ofType: "template") {
            template = try String(contentsOfFile: bundlePath, encoding: .utf8)
        } else if let bundlePath = Bundle.main.path(forResource: "echo-node-sandbox.sb",
                                                    ofType: "template") {
            // 2. Production .app bundle (Contents/Resources/).
            template = try String(contentsOfFile: bundlePath, encoding: .utf8)
        } else if let repoRoot = ProcessInfo.processInfo.environment["ECHO_REPO_ROOT"],
                  !repoRoot.isEmpty {
            // 3. Ad-hoc dev scripts: read from the source tree via ECHO_REPO_ROOT.
            let srcPath = "\(repoRoot)/Sources/Echo/Tools/echo-node-sandbox.sb.template"
            template = try String(contentsOfFile: srcPath, encoding: .utf8)
        } else {
            // 4. All lookups failed.
            throw JSExecutorError.internalError(
                "sandbox profile template not found; checked Bundle.module, Bundle.main, and ECHO_REPO_ROOT")
        }

        return template
            .replacingOccurrences(of: "__RUN_DIR__", with: runDir)
            .replacingOccurrences(of: "__NODE_DIR__", with: nodeDir)
            .replacingOccurrences(of: "__ALLOW_NETWORK__", with: networkRule)
    }

    /// Resolve the Node binary path.
    /// Priority: ECHO_NODE env var → bundled binary → PATH.
    private func resolveNodePath() -> String {
        // 1. Developer override.
        if let envPath = ProcessInfo.processInfo.environment["ECHO_NODE"],
           !envPath.isEmpty {
            return envPath
        }
        // 2. Bundled binary (production builds).
        if let bundleURL = Bundle.main.bundleURL as URL? {
            let bundledPath = bundleURL
                .appendingPathComponent("Contents/Resources/node/bin/node")
                .path
            if FileManager.default.fileExists(atPath: bundledPath) {
                return bundledPath
            }
        }
        // 3. Fall back to PATH lookup (dev environment).
        return "node"
    }

    /// Emit a warning log if the detected Node version is not v24.x.
    /// Non-fatal: test environments may use different patch versions.
    private func checkNodeVersion(nodePath: String) {
        // Fire-and-forget; result is logged only.
        Task.detached(priority: .utility) { [log] in
            let proc = Process()
            let resolvedPath: String
            if nodePath.hasPrefix("/") {
                resolvedPath = nodePath
            } else {
                // Relative name "node": resolve via /usr/bin/env.
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                proc.arguments = ["node", "--version"]
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let data   = pipe.fileHandleForReading.readDataToEndOfFile()
                    let ver    = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !ver.hasPrefix("v24") {
                        log.warning("exec.js: Node version \(ver) detected; expected v24.x. Proceeding.")
                    }
                } catch {
                    log.warning("exec.js: could not check Node version via env: \(error)")
                }
                return
            }

            proc.executableURL = URL(fileURLWithPath: resolvedPath)
            proc.arguments     = ["--version"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError  = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let ver  = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !ver.hasPrefix("v24") {
                    log.warning("exec.js: Node version \(ver) detected; expected v24.x. Proceeding.")
                }
            } catch {
                log.warning("exec.js: could not check Node version: \(error)")
            }
        }
    }

    /// Read all data from a Pipe's read handle asynchronously without blocking the actor.
    private func readPipeData(_ pipe: Pipe) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: data)
            }
        }
    }

    // MARK: - Audit helpers

    /// Build the args_summary field for events.db (never includes full code body).
    /// Shape: `code_hash=<sha256-12>; len_bytes=<n>; allow_network=<bool>; run_id not applicable`
    static func argsSummary(code: String, allowNetwork: Bool) -> String {
        let codeData  = Data(code.utf8)
        let hashBytes = SHA256.hash(data: codeData)
        let hashHex   = hashBytes.map { String(format: "%02x", $0) }.joined()
        let hashShort = String(hashHex.prefix(12))
        return "code_hash=\(hashShort); len_bytes=\(codeData.count); allow_network=\(allowNetwork)"
    }

    static func buildResultSummary(
        exitCode: Int32,
        stdout: String,
        stderr: String,
        timedOut: Bool
    ) -> String {
        var parts: [String] = ["exit=\(exitCode)"]
        if timedOut { parts.append("timed_out=true") }
        parts.append("stdout_bytes=\(Data(stdout.utf8).count)")
        parts.append("stderr_bytes=\(Data(stderr.utf8).count)")
        return parts.joined(separator: "; ")
    }

    // MARK: - Param decoding

    private func decodeParams(_ params: AnyCodable?) throws -> JSExecParams {
        guard let params else {
            throw RPCError(code: RPCError.invalidParams,
                           message: "exec.js: params are required", data: nil)
        }
        let data = try JSONSerialization.data(withJSONObject: params.jsonCompatible)
        do {
            return try JSONDecoder().decode(JSExecParams.self, from: data)
        } catch {
            throw RPCError(code: RPCError.invalidParams,
                           message: "exec.js: invalid params: \(error.localizedDescription)",
                           data: nil)
        }
    }

    private static func extractTurnId(_ params: AnyCodable?) -> String? {
        guard let dict = params?.dictionaryValue else { return nil }
        return dict["turn_id"]?.stringValue
    }
}
