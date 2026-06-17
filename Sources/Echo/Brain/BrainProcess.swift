/// Brain/BrainProcess.swift
/// Subprocess supervisor for the echo-brain Python process.
///
/// # Python executable resolution (in priority order)
/// 1. `ECHO_PYTHON` environment variable (any path the developer sets).
/// 2. `brain/.venv/bin/python` relative to the repository root (dev venv).
///    - In development the repo root is detected by walking up from the
///      bundle's executable path looking for `brain/.venv`.
/// 3. App bundle: `Contents/Resources/python/bin/python3.12`.
/// 4. System fallback: `python3.12` (resolved through PATH).
///
/// # Working directory
/// In development mode (venv path chosen) the process is launched with CWD
/// set to the `brain/` directory so that `-m echo_brain` resolves correctly.
/// In production (bundle Resources path) CWD is the bundle Resources directory.
///
/// # Restart / backoff policy
/// - Clean exit (code 0): do NOT restart.
/// - Crash (any other code) or signal: restart with exponential backoff.
/// - Backoff sequence: 0.5 s, 1 s, 2 s, 4 s, 8 s, 16 s … cap 30 s.
/// - Circuit breaker: 5 crashes within a 60-second rolling window → enter
///   `.failed` state, stop restarting, log the event.
///
/// # State-recovery hook
/// `onConnect` is called after every successful (re)connect and RPC handshake.
/// Signature:  `() async -> Void`
/// On first connect: runs ping to prove the channel, logs restart number.
/// On subsequent connects: caller also calls `set_credentials` and `initialize`.
/// The hook is always called on a detached Task; it must not hold the actor.

import Foundation
import OSLog
#if canImport(Darwin)
import Darwin
#endif

// MARK: - BrainProcessError

/// Typed errors for the BrainProcess supervisor.
enum BrainProcessError: Error, CustomStringConvertible {
    case binaryNotFound(String)
    case launchFailed(underlying: Error)
    case circuitBreakerOpen(restartCount: Int)
    case notRunning

    var description: String {
        switch self {
        case .binaryNotFound(let path):
            return "BrainProcess: Python binary not found at '\(path)'"
        case .launchFailed(let err):
            return "BrainProcess: launch failed: \(err)"
        case .circuitBreakerOpen(let n):
            return "BrainProcess: circuit breaker open after \(n) crashes"
        case .notRunning:
            return "BrainProcess: not running"
        }
    }
}

// MARK: - BrainState

/// Observable lifecycle state of the brain subprocess.
enum BrainState: Equatable, CustomStringConvertible {
    case stopped
    case starting
    case running
    case backoff(attempt: Int, delay: TimeInterval)
    case failed(reason: String)

    var description: String {
        switch self {
        case .stopped:                  return "stopped"
        case .starting:                 return "starting"
        case .running:                  return "running"
        case .backoff(let n, let d):    return "backoff(attempt: \(n), delay: \(d)s)"
        case .failed(let r):            return "failed(\(r))"
        }
    }
}

// MARK: - Circuit-breaker parameters

private enum CircuitBreaker {
    /// Maximum crash count within the rolling window before tripping.
    static let maxRestarts = 5
    /// Rolling window duration in seconds.
    static let windowSeconds: TimeInterval = 60
}

// MARK: - Backoff parameters

private enum Backoff {
    static let base: TimeInterval  = 0.5
    static let cap:  TimeInterval  = 30.0

    /// Returns the delay for `attempt` (0-indexed).
    static func delay(for attempt: Int) -> TimeInterval {
        min(base * pow(2.0, Double(attempt)), cap)
    }
}

// MARK: - BrainProcess

/// Manages the full lifecycle of the echo-brain Python subprocess.
///
/// `BrainProcess` is an actor so all state mutations are serialised.
/// The `rpcClient` actor is held as a strong reference; callers may call
/// RPC methods directly on it after `state == .running`.
actor BrainProcess {

    // MARK: - Public state

    /// Current lifecycle state. Observe via `stateStream`.
    private(set) var state: BrainState = .stopped

    /// Yields a new value each time `state` changes.
    /// Each caller gets its own AsyncStream; the continuation is keyed by a
    /// UUID so removal is O(1) when the consumer drops the stream.
    var stateStream: AsyncStream<BrainState> {
        let id = UUID()
        return AsyncStream { [weak self] continuation in
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in await self?.removeStateObserver(id: id) }
            }
            Task { [weak self] in await self?.addStateObserver(id: id, continuation: continuation) }
        }
    }

    /// The shared RPC client. Non-nil after the first successful connect.
    let rpcClient = RPCClient()

    // MARK: - Private state

    private let log = EchoLogger.brain

    /// Foundation.Process handle for the running subprocess.
    private var process: Process?

    /// Timestamps of recent crashes used for the rolling-window circuit breaker.
    private var crashTimestamps: [Date] = []

    /// Number of restarts performed so far (for logging and backoff indexing).
    private var restartCount: Int = 0

    /// Running supervisor task (cancelled on terminate()).
    private var supervisorTask: Task<Void, Never>?

    // MARK: - onConnect setter (actor-safe)

    /// Set the connect hook. Must be called before launch() to take effect on
    /// the first connect. Safe to update at any time; the new value is picked
    /// up on the next (re)connect.
    func setOnConnect(_ hook: @escaping () async -> Void) {
        onConnect = hook
    }

    // MARK: - onCrash setter (actor-safe)

    /// Set the crash hook. Called whenever the brain process exits abnormally
    /// (any termination other than a clean exit / supervisor-requested stop).
    ///
    /// Symmetric to ``setOnConnect``. Used to call
    /// ``AskUserCoordinator.cancelOnBrainDied()`` so the slide-up panel
    /// dismisses when the brain crashes mid-wait.
    func setOnCrash(_ hook: @escaping @MainActor () -> Void) {
        onCrash = hook
    }

    /// PID of the currently running brain process, or nil.
    /// Exposed for testing (kill-based crash injection).
    var currentPID: Int32? { process?.processIdentifier }

    /// State-change observers keyed by UUID for O(1) removal.
    private var stateObservers: [UUID: AsyncStream<BrainState>.Continuation] = [:]

    /// Callback invoked after every successful (re)connect.  See file-level docs.
    var onConnect: (() async -> Void)?

    /// Callback invoked when the brain crashes / exits abnormally.
    /// Called on the actor's own executor; callers should dispatch to @MainActor if needed.
    var onCrash: (@MainActor () -> Void)?

    // MARK: - Observer management

    private func addStateObserver(id: UUID, continuation: AsyncStream<BrainState>.Continuation) {
        stateObservers[id] = continuation
    }

    private func removeStateObserver(id: UUID) {
        stateObservers.removeValue(forKey: id)
        log.debug("BrainProcess: removed stateObserver \(id); remaining=\(stateObservers.count)")
    }

    // MARK: - Python executable resolution

    /// Resolve the Python binary path and the working directory to use.
    ///
    /// Resolution order (see file header):
    /// 1. `ECHO_PYTHON` env var
    /// 2. Dev venv: `<repoRoot>/brain/.venv/bin/python`
    /// 3. App bundle: `Contents/Resources/python/bin/python3.12`
    /// 4. System `python3.12`
    private nonisolated func resolvePythonExecutable() -> (path: String, workingDir: String?) {
        let fm = FileManager.default

        // 1. Explicit override: use getenv() so setenv() in tests takes effect
        //    (ProcessInfo.environment is a snapshot taken at process launch time).
        //    If ECHO_BRAIN_WORKDIR is also set, use that as CWD.
        if let envPath = getenv("ECHO_PYTHON").map({ String(cString: $0) }),
           !envPath.isEmpty,
           fm.fileExists(atPath: envPath) {
            let cwd = getenv("ECHO_BRAIN_WORKDIR").map { String(cString: $0) }
            return (envPath, cwd)
        }

        // 2. Dev venv: walk up from the executable looking for brain/.venv.
        //    In SwiftPM dev builds the executable sits at .build/debug/Echo or
        //    .build/release/Echo. We look up from there for brain/.venv.
        let executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0])
        var searchURL = executableURL.deletingLastPathComponent()
        for _ in 0..<8 {  // search up to 8 levels
            let venvPython = searchURL
                .appendingPathComponent("brain")
                .appendingPathComponent(".venv")
                .appendingPathComponent("bin")
                .appendingPathComponent("python")
            if fm.fileExists(atPath: venvPython.path) {
                let brainDir = searchURL.appendingPathComponent("brain").path
                return (venvPython.path, brainDir)
            }
            searchURL = searchURL.deletingLastPathComponent()
        }

        // 3. Bundle Resources.
        if let bundleURL = Bundle.main.resourceURL {
            let bundlePython = bundleURL
                .appendingPathComponent("python")
                .appendingPathComponent("bin")
                .appendingPathComponent("python3.12")
            if fm.fileExists(atPath: bundlePython.path) {
                return (bundlePython.path, bundleURL.path)
            }
        }

        // 4. System fallback.
        return ("python3.12", nil)
    }

    // MARK: - Public API

    /// Launch the brain subprocess and start the supervisor loop.
    /// Safe to call multiple times; subsequent calls are no-ops if running.
    /// Also installs SIGPIPE handler on first call so write errors to broken
    /// pipes return EPIPE instead of terminating the process.
    func launch() async {
        guard case .stopped = state else {
            log.info("BrainProcess.launch() called while state=\(state); ignoring")
            return
        }
        // Ignore SIGPIPE so write errors to broken pipes (after Python crash)
        // return EPIPE instead of killing the Swift process.
        signal(SIGPIPE, SIG_IGN)

        supervisorTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.supervisorLoop()
        }
    }

    /// Request graceful shutdown.
    ///
    /// Made async so that callers can await the full SIGTERM sequence before
    /// proceeding. The observers see `.stopped`
    /// only after the shutdown RPC + SIGTERM have been dispatched.
    /// AppDelegate already calls this from within a `Task { }` block so the
    /// async signature is safe there.
    ///
    /// Design note: we still don't `await p.waitUntilExit()` here because the
    /// OS-level termination latency is non-deterministic.  What we guarantee is
    /// that by the time this method returns: (1) the supervisor loop is cancelled,
    /// (2) the best-effort shutdown RPC has been sent or timed out, (3) SIGTERM
    /// has been sent, and (4) the state is `.stopped`.  Consumers observing the
    /// stream will see `.stopped` only after all of the above.
    func terminate() async {
        log.info("BrainProcess.terminate() requested")
        supervisorTask?.cancel()
        supervisorTask = nil
        let p = process
        let currentState = state

        // Best-effort graceful shutdown RPC (5-second timeout).
        if case .running = currentState {
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        let _: ShutdownResult = try await self.rpcClient.call(
                            "shutdown", params: ShutdownParams(reason: "app_terminating"))
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: 5_000_000_000)
                        throw CancellationError()
                    }
                    try await group.next()
                    group.cancelAll()
                }
            } catch {
                log.debug("shutdown RPC failed or timed out (will SIGTERM): \(error)")
            }
        }

        p?.terminate()
        setState(.stopped)
    }

    // MARK: - Supervisor loop

    private func supervisorLoop() async {
        while !Task.isCancelled {
            setState(.starting)

            do {
                try await spawnAndConnect()
            } catch {
                log.error("BrainProcess: spawn failed: \(error)")
            }

            // waitUntilExit is sync and can block; run on a DispatchQueue thread to
            // avoid blocking the Swift Concurrency cooperative thread pool.
            if let p = process {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global(qos: .background).async {
                        p.waitUntilExit()
                        cont.resume()
                    }
                }
                let exitCode = p.terminationStatus
                let reason   = p.terminationReason

                log.info("Brain exited: code=\(exitCode) reason=\(reason.rawValue)")

                // Disconnect RPC immediately so in-flight calls get connectionClosed.
                await rpcClient.disconnect()

                // Clean exit → do not restart.
                if exitCode == 0 && reason == .exit {
                    log.info("Brain exited cleanly - not restarting")
                    setState(.stopped)
                    return
                }

                // Abnormal exit: fire the onCrash hook so consumers (e.g.
                // AskUserCoordinator) can clean up in-flight state.
                if let crashHook = onCrash {
                    await MainActor.run { crashHook() }
                }

                // Cancellation → supervisor was asked to stop.
                if Task.isCancelled { return }

                // Record crash timestamp and check circuit breaker.
                let now = Date()
                crashTimestamps.append(now)
                let windowStart = now.addingTimeInterval(-CircuitBreaker.windowSeconds)
                crashTimestamps = crashTimestamps.filter { $0 > windowStart }

                if crashTimestamps.count >= CircuitBreaker.maxRestarts {
                    let msg = "Circuit breaker open: \(crashTimestamps.count) crashes in \(Int(CircuitBreaker.windowSeconds))s"
                    log.error("BrainProcess: \(msg)")
                    await logInterruptionToHeartbeatLog(reason: msg)
                    setState(.failed(reason: msg))
                    return
                }

                // Backoff before restart.
                let delay = Backoff.delay(for: restartCount)
                restartCount += 1
                log.warning("Brain crashed - restart \(restartCount) in \(delay)s")
                setState(.backoff(attempt: restartCount, delay: delay))
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    // MARK: - Spawn + connect

    /// Launch the Python process and connect `rpcClient` to its pipes.
    private func spawnAndConnect() async throws {
        let (pythonPath, workingDir) = resolvePythonExecutable()
        log.info("Brain python: \(pythonPath), cwd: \(workingDir ?? "(inherited)")")

        // Validate executable exists (system python3.12 on PATH is allowed to
        // not exist as a file; we will get a launchFailed error in that case.
        let fm = FileManager.default
        if pythonPath != "python3.12" && !fm.fileExists(atPath: pythonPath) {
            throw BrainProcessError.binaryNotFound(pythonPath)
        }

        // Set up pipes.
        let stdinPipe  = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        let p = Process()
        p.executableURL = URL(fileURLWithPath: pythonPath == "python3.12"
            ? (which("python3.12") ?? "/usr/bin/python3.12")
            : pythonPath)
        p.arguments = ["-m", "echo_brain"]
        p.standardInput  = stdinPipe
        p.standardOutput = stdoutPipe
        p.standardError  = stderrPipe

        if let cwd = workingDir {
            p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }

        // Inherit environment + pass workdir for state recovery.
        var env = ProcessInfo.processInfo.environment
        env["ECHO_WORKDIR"] = EchoWorkdir.workdirPath

        // Inject Sentry environment and app version so the Python brain can
        // tag its own Sentry events consistently with the Swift side.
        // Values are read from Info.plist, injected by build.sh at build time.
        let sentryEnv = (Bundle.main.object(forInfoDictionaryKey: "EchoSentryEnvironment") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "production"
        let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "0.0.0"
        env["ECHO_SENTRY_ENVIRONMENT"] = sentryEnv
        env["ECHO_APP_VERSION"] = appVersion

        p.environment = env

        // Process.launch() on macOS 12+ does not throw; use run() for error handling.
        // In macOS 14 target, launch() is available without throws.
        p.launch()

        process = p
        log.info("Brain PID \(p.processIdentifier) launched")

        // Drain stderr → brain.log via EchoLogger (fire-and-forget).
        // Run on a DispatchQueue thread to avoid blocking the Swift Concurrency
        // cooperative thread pool with the blocking availableData call.
        let stderrHandle = stderrPipe.fileHandleForReading
        let brainLog = EchoLogger(subsystem: "com.echo.brain", category: "Python")
        DispatchQueue.global(qos: .utility).async {
            while true {
                let data = stderrHandle.availableData
                guard !data.isEmpty else { break }
                if let text = String(data: data, encoding: .utf8) {
                    let trimmed = text.trimmingCharacters(in: .newlines)
                    if !trimmed.isEmpty {
                        // Use logSensitive so OSLog entries are
                        // .private and not retained by `log collect`.  Python
                        // tracebacks can contain AKIA*/ASIA*-shaped strings from
                        // botocore exceptions.  The file log still receives them;
                        // the Python side concurrently scrubs key-shaped tokens
                        // before they reach stderr (defence-in-depth).
                        brainLog.logSensitive("[stderr] \(trimmed)")
                    }
                }
            }
        }

        // Connect RPC to the process's stdin/stdout.
        let readHandle  = stdoutPipe.fileHandleForReading
        let writeHandle = stdinPipe.fileHandleForWriting
        await rpcClient.connect(readPipe: readHandle, writePipe: writeHandle)

        setState(.running)

        // Run the state-recovery hook (ping first, then full initialize on connect).
        await runConnectHook()
    }

    // MARK: - State-recovery hook

    /// Called after every successful connect. Drives a handshake and then
    /// calls the caller-supplied `onConnect` closure.
    ///
    /// Sends a ping through the RPCClient actor to prove the channel is live.
    /// The actor's reader is nonisolated (DispatchQueue-based) so this does
    /// not deadlock.
    private func runConnectHook() async {
        let attempt = restartCount
        log.info("Running connect hook (restart #\(attempt))")

        if attempt > 0 {
            // Log restart event to the audit log and heartbeat-log.md.
            await logInterruptionToHeartbeatLog(reason: "Brain restarted (attempt #\(attempt))")
        }

        // Ping through the actor to prove the channel is live.
        do {
            let result: PingResult = try await rpcClient.call("ping", params: PingParams())
            log.info("Brain ping OK (restart #\(attempt)): pong=\(result.pong)")
        } catch {
            log.warning("Brain ping failed on connect (restart #\(attempt)): \(error)")
        }

        // Call the caller-supplied hook.
        if let hook = onConnect {
            await hook()
        }
    }

    // MARK: - Heartbeat-log / audit logging

    /// Log interruptions and restarts to heartbeat-log.md.
    private func logInterruptionToHeartbeatLog(reason: String) async {
        let ts = ISO8601DateFormatter().string(from: Date())
        let entry = "\n## \(ts) - Brain process event\n\(reason)\n"
        let heartbeatLogURL = URL(fileURLWithPath: EchoWorkdir.heartbeatLogPath)
        let dir = heartbeatLogURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true, attributes: nil)
            if !FileManager.default.fileExists(atPath: heartbeatLogURL.path) {
                FileManager.default.createFile(
                    atPath: heartbeatLogURL.path, contents: nil)
            }
            let fileHandle = try FileHandle(forWritingTo: heartbeatLogURL)
            try fileHandle.seekToEnd()
            if let data = entry.data(using: .utf8) {
                fileHandle.write(data)
            }
            try fileHandle.close()
        } catch {
            log.warning("Could not write to heartbeat-log.md: \(error)")
        }
        log.info("Logged interruption: \(reason)")
    }

    // MARK: - State change helper

    private func setState(_ newState: BrainState) {
        state = newState
        for continuation in stateObservers.values {
            continuation.yield(newState)
        }
    }

    // MARK: - which() helper

    /// Resolve a bare executable name through PATH (like `which`).
    private nonisolated func which(_ name: String) -> String? {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")
            .components(separatedBy: ":")
        for dir in paths {
            let full = dir + "/" + name
            if FileManager.default.isExecutableFile(atPath: full) {
                return full
            }
        }
        return nil
    }
}

// EchoWorkdir is defined in Storage/Workdir.swift and re-exported as a
// compatibility alias over EchoAppPaths.
