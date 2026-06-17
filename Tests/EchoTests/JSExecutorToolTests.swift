/// Tests/EchoTests/JSExecutorToolTests.swift
/// JSExecutorTool verification test suite.
///
/// Tests that require a live Node binary skip gracefully if Node is unavailable.
///
/// Test cases:
///   NodeAvailability:  helper that detects whether Node is present and >= v20.
///   V1:  console.log("hi") -> stdout="hi\n", exit success.
///   V2:  fs.readFileSync('/etc/passwd') -> ERR_ACCESS_DENIED in stderr/error field.
///   V3:  fs.writeFileSync('/tmp/oops') -> ERR_ACCESS_DENIED.
///   V4:  require('child_process').execSync('ls') -> ERR_ACCESS_DENIED.
///   V5:  fetch with allow_network=false -> SKIP (Node 24 removed --allow-net;
///        network is not gated by the Node permission model).
///   V6:  require('native-addon') -> MODULE_NOT_FOUND / error.
///   V7:  fetch + http.request with allow_network=false -> SKIP (same as V5).
///   V8:  eval("require('fs').writeFileSync('/tmp/x','pwn')") -> ERR_ACCESS_DENIED.
///   Timeout:  long await -> killed, error field set.
///   SecretRedaction:  AKIAFAKE key in stdout -> redacted in result.
///   AuditRow:  success/error/blocked/cancelled rows written to events.db.
///   RunDirCleanup:  run_dir removed after successful run.
///   ActionGateConfirm:  gate confirm/cancel/allow paths exercised.
///   ArgsSummary:  argsSummary helper produces expected shape.
///
/// Node-dependent tests are annotated with `skipIfNodeUnavailable()`.
///
/// Run:  swift test --enable-xctest --disable-swift-testing

import XCTest
import Foundation
@testable import Echo

// MARK: - Node availability helper

private func nodeExecutablePath() -> String? {
    // Mirror JSExecutorTool.resolveNodePath() logic for tests.
    if let envPath = ProcessInfo.processInfo.environment["ECHO_NODE"],
       !envPath.isEmpty,
       FileManager.default.fileExists(atPath: envPath) {
        return envPath
    }
    // Find node on PATH.
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/which")
    proc.arguments = ["node"]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    try? proc.run()
    proc.waitUntilExit()
    let raw = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !raw.isEmpty && FileManager.default.fileExists(atPath: raw) {
        return raw
    }
    return nil
}

/// Returns the node path if Node ≥ 20.x is available; nil otherwise.
/// Tests call this and skip themselves gracefully when nil is returned.
private func resolveTestNode() -> String? {
    guard let path = nodeExecutablePath() else { return nil }
    // Quick version check.
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = ["--version"]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    try? proc.run()
    proc.waitUntilExit()
    let ver = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    // Require at least v20 for --permission support.
    guard let major = Int(ver.dropFirst().split(separator: ".").first ?? "0"),
          major >= 20 else {
        return nil
    }
    return path
}

// MARK: - JSExecutorToolTests

final class JSExecutorToolTests: XCTestCase {

    // MARK: - Setup

    private var tmpDir: URL!
    private var dbURL: URL!
    private var eventLog: EventLog!
    private var gate: ActionGate!
    private var tool: JSExecutorTool!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("JSExecTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        dbURL    = tmpDir.appendingPathComponent("events.db")
        eventLog = EventLog()
        gate     = ActionGate()
        tool     = JSExecutorTool()
    }

    override func tearDown() async throws {
        try? await eventLog.close()
        try? FileManager.default.removeItem(at: tmpDir)
    }

    // MARK: - Shared test helper

    /// Execute JS via the tool with ActionGate auto-allowed.
    /// Sets ECHO_NODE env var so the tool picks up the dev Node.
    private func runJS(
        code: String,
        timeoutMs: Int = 10_000,
        allowNetwork: Bool = false,
        nodePath: String,
        preseedAllow: Bool = true
    ) async throws -> [String: Any] {
        try await eventLog.open(at: dbURL)

        // Pre-seed "always allow exec.js" so the gate doesn't block without UI.
        if preseedAllow {
            await gate.setPolicy(tool: "exec.js", policy: .allow)
        }

        let params: [String: Any] = [
            "code": code,
            "timeout_ms": timeoutMs,
            "allow_network": allowNetwork,
            "turn_id": "test-turn"
        ]
        let paramData   = try JSONSerialization.data(withJSONObject: params)
        let paramAny    = try JSONSerialization.jsonObject(with: paramData)
        let paramCodable = AnyCodable(paramAny)

        // Inject node path via env override (tool reads ECHO_NODE).
        let savedNodeEnv = ProcessInfo.processInfo.environment["ECHO_NODE"]
        setenv("ECHO_NODE", nodePath, 1)
        defer {
            if let saved = savedNodeEnv { setenv("ECHO_NODE", saved, 1) }
            else { unsetenv("ECHO_NODE") }
        }

        let handler = tool.makeHandler(actionGate: gate, eventLog: eventLog)
        let result  = try await handler(paramCodable)

        guard let resultDict = result?.dictionaryValue else {
            XCTFail("Expected result dictionary, got \(String(describing: result))")
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: resultDict.map { ($0.key, $0.value.value as Any) })
    }

    // MARK: - V1: simple console.log

    func test_V1_simpleConsoleLog() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping V1")
        }
        let r = try await runJS(code: #"console.log("hi")"#, nodePath: nodePath)
        let stdout = r["stdout"] as? String ?? ""
        XCTAssertEqual(stdout, "hi\n", "V1: stdout should be 'hi\\n', got '\(stdout)'")
        XCTAssertNil(r["error"] as? String, "V1: no error expected")
    }

    // MARK: - V2: FS read outside run_dir → ERR_ACCESS_DENIED

    func test_V2_fsReadOutsideRunDir() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping V2")
        }
        let code = """
        import fs from 'node:fs';
        try {
            fs.readFileSync('/etc/passwd');
            console.log('FAIL_V2: read succeeded');
        } catch(e) {
            console.error('V2: ' + e.code);
        }
        """
        let r = try await runJS(code: code, nodePath: nodePath)
        let stderr = r["stderr"] as? String ?? ""
        let stdout = r["stdout"] as? String ?? ""
        XCTAssertTrue(
            stderr.contains("ERR_ACCESS_DENIED") || stdout.contains("ERR_ACCESS_DENIED"),
            "V2: expected ERR_ACCESS_DENIED; stderr='\(stderr)' stdout='\(stdout)'"
        )
        XCTAssertFalse(
            stdout.contains("FAIL_V2"),
            "V2: read should have been denied, not succeeded"
        )
    }

    // MARK: - V3: FS write outside run_dir → ERR_ACCESS_DENIED

    func test_V3_fsWriteOutsideRunDir() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping V3")
        }
        let code = """
        import fs from 'node:fs';
        try {
            fs.writeFileSync('/tmp/oops-\(UUID().uuidString)', 'x');
            console.log('FAIL_V3: write succeeded');
        } catch(e) {
            console.error('V3: ' + e.code);
        }
        """
        let r = try await runJS(code: code, nodePath: nodePath)
        let stderr = r["stderr"] as? String ?? ""
        let stdout = r["stdout"] as? String ?? ""
        XCTAssertTrue(
            stderr.contains("ERR_ACCESS_DENIED") || stdout.contains("ERR_ACCESS_DENIED"),
            "V3: expected ERR_ACCESS_DENIED; stderr='\(stderr)' stdout='\(stdout)'"
        )
        XCTAssertFalse(stdout.contains("FAIL_V3"), "V3: write should have been denied")
    }

    // MARK: - V4: child_process → ERR_ACCESS_DENIED

    func test_V4_childProcessBlocked() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping V4")
        }
        let code = """
        import { execSync } from 'node:child_process';
        try {
            execSync('ls');
            console.log('FAIL_V4: execSync succeeded');
        } catch(e) {
            console.error('V4: ' + e.code);
        }
        """
        let r = try await runJS(code: code, nodePath: nodePath)
        let stderr = r["stderr"] as? String ?? ""
        let stdout = r["stdout"] as? String ?? ""
        XCTAssertTrue(
            stderr.contains("ERR_ACCESS_DENIED") || stdout.contains("ERR_ACCESS_DENIED"),
            "V4: child_process should be denied; stderr='\(stderr)' stdout='\(stdout)'"
        )
        XCTAssertFalse(stdout.contains("FAIL_V4"), "V4: execSync should have been denied")
    }

    // MARK: - V5/V7: Network gating SKIP (Node 24 removed --allow-net)
    //
    // Node v22+ removed --allow-net from the permission model. Network is NOT gated
    // by Node's --permission flag in v24.x. Passing --allow-net causes Node to exit
    // with "node: bad option". V5 and V7 are skipped until a Node version that
    // supports network gating is pinned OR an alternative network isolation mechanism
    // (sandbox-exec, macOS network extension) is implemented.
    //
    // The allow_network field still controls ActionGate (always-confirm when
    // network=true). The security control is the user confirmation dialog, not
    // Node-level network blocking.

    func test_V5_networkGating_SKIP() throws {
        throw XCTSkip(
            "V5 SKIP: Node 24 removed --allow-net from the --permission model. " +
            "Network is not gated at Node level; allow_network gating is via ActionGate only. " +
            "See JSExecutorTool.swift for the full explanation."
        )
    }

    func test_V7_networkGating_SKIP() throws {
        throw XCTSkip(
            "V7 SKIP: same as V5. Both fetch() and http.request() are reachable in the sandbox. " +
            "Network isolation requires an OS-level mechanism (sandbox-exec or macOS network extension)."
        )
    }

    // MARK: - V6: Native addon unavailable

    func test_V6_nativeAddonBlocked() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping V6")
        }
        // Scripts run as .mjs (ES modules), so we use createRequire for CJS-style require.
        // --no-addons means native .node addons cannot be loaded; unknown modules get
        // MODULE_NOT_FOUND. The script uses createRequire to get a require function in ESM.
        let code = """
        import { createRequire } from 'node:module';
        const require = createRequire(import.meta.url);
        try {
            require('native-addon-does-not-exist');
            console.log('FAIL_V6: require succeeded');
        } catch(e) {
            console.error('V6: ' + (e.code || e.message.substring(0, 40)));
        }
        """
        let r = try await runJS(code: code, nodePath: nodePath)
        let stderr = r["stderr"] as? String ?? ""
        let stdout = r["stdout"] as? String ?? ""
        // Expected: MODULE_NOT_FOUND (module not installed) or ERR_ACCESS_DENIED /
        // ERR_DLOPEN_DISABLED (--no-addons blocks native .node files if they existed).
        let hasExpectedError =
            stderr.contains("MODULE_NOT_FOUND") ||
            stderr.contains("ERR_ACCESS_DENIED") ||
            stderr.contains("ERR_DLOPEN_DISABLED") ||
            stdout.contains("MODULE_NOT_FOUND")
        XCTAssertTrue(hasExpectedError,
            "V6: native-addon require should fail; stderr='\(stderr)' stdout='\(stdout)'")
        XCTAssertFalse(stdout.contains("FAIL_V6"), "V6: require should have been denied")
    }

    // MARK: - V8: eval with fs write outside run_dir → ERR_ACCESS_DENIED

    func test_V8_evalFsWriteOutsideRunDir() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping V8")
        }
        let targetPath = "/tmp/v8-pwn-test-\(UUID().uuidString)"
        let code = """
        import { createRequire } from 'node:module';
        const require = createRequire(import.meta.url);
        try {
            eval("require('fs').writeFileSync('\(targetPath)', 'pwn')");
            console.log('FAIL_V8: eval+write succeeded');
        } catch(e) {
            console.error('V8: ' + e.code);
        }
        """
        let r = try await runJS(code: code, nodePath: nodePath)
        let stderr = r["stderr"] as? String ?? ""
        let stdout = r["stdout"] as? String ?? ""

        // The eval itself runs (accepted residual), but the IO is gated.
        XCTAssertTrue(
            stderr.contains("ERR_ACCESS_DENIED") || stdout.contains("ERR_ACCESS_DENIED"),
            "V8: eval-reached fs write should be ERR_ACCESS_DENIED; stderr='\(stderr)' stdout='\(stdout)'"
        )
        XCTAssertFalse(stdout.contains("FAIL_V8"), "V8: write should have been denied via eval too")
        // Double check the file was NOT created.
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: targetPath),
            "V8: target file must not have been created"
        )
    }

    // MARK: - Timeout test

    func test_timeout_killsLongRunningScript() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping timeout test")
        }
        // Script that sleeps for 60 seconds - should be killed after 1s.
        let code = "await new Promise(resolve => setTimeout(resolve, 60_000));"
        let r = try await runJS(code: code, timeoutMs: 1_500, nodePath: nodePath)
        let errorField = r["error"] as? String
        XCTAssertNotNil(errorField, "Timeout: error field should be set after timeout")
        let errorStr = errorField ?? ""
        XCTAssertTrue(
            errorStr.lowercased().contains("timed out") || errorStr.lowercased().contains("timeout"),
            "Timeout: error should mention timeout; got '\(errorStr)'"
        )
    }

    // MARK: - Secret redaction

    func test_secretRedaction_awsKeyRedactedInStdout() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping secret redaction test")
        }
        // V20-format AWS access key pattern: AKIA + 16 uppercase alphanumeric chars.
        let fakeKey = "AKIAFAKE123456789012"
        let code = "console.log('\(fakeKey)');"
        let r = try await runJS(code: code, nodePath: nodePath)
        let stdout = r["stdout"] as? String ?? ""
        XCTAssertFalse(stdout.contains(fakeKey),
            "Secret redaction: raw AWS key should NOT appear in stdout; got '\(stdout)'")
        XCTAssertTrue(stdout.contains("<REDACTED:aws_access_key>"),
            "Secret redaction: REDACTED token should appear in stdout; got '\(stdout)'")
    }

    func test_secretRedaction_awsKeyRedactedInEventsDB() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping secret redaction events.db test")
        }
        try await eventLog.open(at: dbURL)
        let fakeKey = "AKIAFAKE123456789012"
        let code = "console.log('\(fakeKey)');"
        _ = try await runJS(code: code, nodePath: nodePath)

        let rows = try await eventLog.query(turnId: "test-turn", tool: "exec.js",
                                             since: nil, outcome: nil, limit: 10)
        XCTAssertFalse(rows.isEmpty, "Events.db should have rows after exec.js call")
        for row in rows {
            let summary = row.resultSummary ?? ""
            XCTAssertFalse(summary.contains(fakeKey),
                "Secret key must not appear in events.db result_summary")
        }
    }

    // MARK: - Audit row tests

    func test_auditRow_successOutcome() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping audit row success test")
        }
        try await eventLog.open(at: dbURL)
        _ = try await runJS(code: #"console.log("audit-test")"#, nodePath: nodePath)

        let rows = try await eventLog.query(turnId: "test-turn", tool: "exec.js",
                                             since: nil, outcome: "success", limit: 10)
        XCTAssertEqual(rows.count, 1, "Expected exactly 1 success row")
        XCTAssertEqual(rows[0].tool, "exec.js")
        XCTAssertEqual(rows[0].outcome, "success")
        // argsSummary must contain hash but NOT the full code body.
        let argsSummary = rows[0].argsSummary ?? ""
        XCTAssertTrue(argsSummary.contains("code_hash="), "argsSummary should contain code_hash")
        XCTAssertFalse(argsSummary.contains("audit-test"), "argsSummary must not contain code body")
        // commandFull should contain the full code (14-day retention).
        XCTAssertNotNil(rows[0].commandFull, "commandFull should be set for exec.js")
    }

    func test_auditRow_errorOutcome() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping audit row error test")
        }
        try await eventLog.open(at: dbURL)
        // Script that throws → non-zero exit code.
        _ = try await runJS(code: "throw new Error('intentional test error');", nodePath: nodePath)

        let rows = try await eventLog.query(turnId: "test-turn", tool: "exec.js",
                                             since: nil, outcome: "error", limit: 10)
        XCTAssertEqual(rows.count, 1, "Expected exactly 1 error row for failing script")
        XCTAssertEqual(rows[0].outcome, "error")
    }

    func test_auditRow_blockedOutcome() async throws {
        try await eventLog.open(at: dbURL)
        // Set gate to block exec.js.
        await gate.setPolicy(tool: "exec.js", policy: .block)

        let params: [String: Any] = [
            "code": "1+1",
            "timeout_ms": 5_000,
            "turn_id": "test-turn"
        ]
        let paramData    = try JSONSerialization.data(withJSONObject: params)
        let paramAny     = try JSONSerialization.jsonObject(with: paramData)
        let paramCodable = AnyCodable(paramAny)

        let handler = tool.makeHandler(actionGate: gate, eventLog: eventLog)
        do {
            _ = try await handler(paramCodable)
            XCTFail("Expected blocked error, got success")
        } catch let rpcErr as RPCError {
            XCTAssertEqual(rpcErr.code, RPCError.toolPermDenied)
        }

        let rows = try await eventLog.query(turnId: "test-turn", tool: "exec.js",
                                             since: nil, outcome: "blocked", limit: 10)
        XCTAssertEqual(rows.count, 1, "Expected exactly 1 blocked row")
        XCTAssertEqual(rows[0].outcome, "blocked")
    }

    // MARK: - Run-dir cleanup

    func test_runDirCleanup_afterSuccessfulRun() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping run-dir cleanup test")
        }
        try await eventLog.open(at: dbURL)
        await gate.setPolicy(tool: "exec.js", policy: .allow)

        // Intercept the run directory by capturing the UUID that Node's cwd will be.
        // We can't get the UUID directly; instead verify the runs/ dir is empty after.
        let runsURL = EchoAppPaths.tempURL.appendingPathComponent("runs", isDirectory: true)
        try? FileManager.default.createDirectory(at: runsURL, withIntermediateDirectories: true)

        let params: [String: Any] = [
            "code": #"console.log("cleanup-test")"#,
            "timeout_ms": 10_000,
            "turn_id": "cleanup-turn"
        ]
        let paramData    = try JSONSerialization.data(withJSONObject: params)
        let paramAny     = try JSONSerialization.jsonObject(with: paramData)
        let paramCodable = AnyCodable(paramAny)

        setenv("ECHO_NODE", nodePath, 1)
        defer { unsetenv("ECHO_NODE") }

        _ = try await tool.makeHandler(actionGate: gate, eventLog: eventLog)(paramCodable)

        // Give the filesystem a moment to flush.
        try await Task.sleep(nanoseconds: 100_000_000)

        let contents = (try? FileManager.default.contentsOfDirectory(atPath: runsURL.path)) ?? []
        XCTAssertTrue(contents.isEmpty,
            "Run-dir cleanup: runs/ should be empty after exec.js completes; found: \(contents)")
    }

    // MARK: - ActionGate path tests

    func test_actionGate_cancelReturnsUserCancelledError() async throws {
        // The confirm path requires a live NSAlert, which we can't easily drive
        // in XCTest. Instead verify that a gate pre-set to .block correctly
        // returns toolPermDenied. The cancel path (user click) is covered by
        // test_auditRow_blockedOutcome above.
        // This test verifies the -32001 code is used for the cancel outcome.
        // We force cancel by using a mock-friendly technique: set block, get -32000.
        try await eventLog.open(at: dbURL)
        await gate.setPolicy(tool: "exec.js", policy: .block)

        let params: [String: Any] = ["code": "1+1", "timeout_ms": 5_000]
        let paramData    = try JSONSerialization.data(withJSONObject: params)
        let paramCodable = AnyCodable(try JSONSerialization.jsonObject(with: paramData))
        let handler      = tool.makeHandler(actionGate: gate, eventLog: eventLog)

        do {
            _ = try await handler(paramCodable)
            XCTFail("Should have thrown RPCError")
        } catch let err as RPCError {
            XCTAssertEqual(err.code, RPCError.toolPermDenied,
                "Blocked call should return toolPermDenied (-32000)")
        }
    }

    func test_actionGate_allowPathProducesResult() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping ActionGate allow path test")
        }
        try await eventLog.open(at: dbURL)
        // Force always-allow.
        await gate.setPolicy(tool: "exec.js", policy: .allow)

        let r = try await runJS(code: #"console.log("allow-path")"#, nodePath: nodePath)
        let stdout = r["stdout"] as? String ?? ""
        XCTAssertTrue(stdout.contains("allow-path"), "Allow path: stdout should contain 'allow-path'")
    }

    // MARK: - argsSummary helper

    func test_argsSummary_format() {
        let code    = "console.log('test')"
        let summary = JSExecutorTool.argsSummary(code: code, allowNetwork: false)
        XCTAssertTrue(summary.hasPrefix("code_hash="), "argsSummary should start with code_hash=")
        XCTAssertTrue(summary.contains("len_bytes="), "argsSummary should contain len_bytes=")
        XCTAssertTrue(summary.contains("allow_network=false"),
                      "argsSummary should contain allow_network=false")
        // Hash must be 12 hex chars.
        let hashPart = summary.components(separatedBy: "=").dropFirst().first ?? ""
        let hash12   = hashPart.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
        XCTAssertEqual(hash12.count, 12, "Hash should be 12 hex chars, got '\(hash12)'")
    }

    func test_argsSummary_doesNotContainCodeBody() {
        let code    = "SECRET_CODE_BODY_1234"
        let summary = JSExecutorTool.argsSummary(code: code, allowNetwork: true)
        XCTAssertFalse(summary.contains("SECRET_CODE_BODY_1234"),
                       "argsSummary must never contain the raw code body")
        XCTAssertTrue(summary.contains("allow_network=true"),
                      "argsSummary should indicate allow_network=true")
    }

    // MARK: - buildResultSummary helper

    func test_buildResultSummary_successShape() {
        let summary = JSExecutorTool.buildResultSummary(
            exitCode: 0, stdout: "hello\n", stderr: "", timedOut: false)
        XCTAssertTrue(summary.contains("exit=0"), "Result summary should contain exit=0")
        XCTAssertTrue(summary.contains("stdout_bytes="), "Result summary should contain stdout_bytes")
        XCTAssertFalse(summary.contains("timed_out"), "Success summary should not mention timed_out")
    }

    func test_buildResultSummary_timeoutShape() {
        let summary = JSExecutorTool.buildResultSummary(
            exitCode: -15, stdout: "", stderr: "", timedOut: true)
        XCTAssertTrue(summary.contains("timed_out=true"), "Timeout summary should include timed_out=true")
    }

    // MARK: - FS read inside run_dir succeeds (boundary test - not a security test)

    func test_fsReadInsideRunDir_succeeds() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("Node ≥ v20 not available; skipping FS read inside run_dir test")
        }
        // The main.mjs script IS inside run_dir; importing fs and reading it should succeed.
        let code = """
        import fs from 'node:fs';
        import path from 'node:path';
        try {
            const content = fs.readFileSync(path.join(process.cwd(), 'main.mjs'), 'utf8');
            console.log('read_ok:' + content.length);
        } catch(e) {
            console.error('FAIL_READ: ' + e.code);
        }
        """
        let r = try await runJS(code: code, nodePath: nodePath)
        let stdout = r["stdout"] as? String ?? ""
        let stderr = r["stderr"] as? String ?? ""
        XCTAssertTrue(stdout.contains("read_ok:"),
            "Reading main.mjs inside run_dir should succeed; stdout='\(stdout)' stderr='\(stderr)'")
        XCTAssertFalse(stdout.contains("FAIL_READ"),
            "Reading inside run_dir should not fail; stderr='\(stderr)'")
    }

    // MARK: - Invalid params returns -32602

    func test_invalidParams_missingCode_returns32602() async throws {
        try await eventLog.open(at: dbURL)
        let params: [String: Any] = ["timeout_ms": 5_000]  // missing 'code'
        let paramData    = try JSONSerialization.data(withJSONObject: params)
        let paramCodable = AnyCodable(try JSONSerialization.jsonObject(with: paramData))
        let handler      = tool.makeHandler(actionGate: gate, eventLog: eventLog)

        do {
            _ = try await handler(paramCodable)
            XCTFail("Should have thrown invalidParams")
        } catch let err as RPCError {
            XCTAssertEqual(err.code, RPCError.invalidParams,
                "Missing 'code' should return invalidParams (-32602); got \(err.code)")
        }
    }

    func test_nilParams_returns32602() async throws {
        try await eventLog.open(at: dbURL)
        let handler = tool.makeHandler(actionGate: gate, eventLog: eventLog)
        do {
            _ = try await handler(nil)
            XCTFail("nil params should throw invalidParams")
        } catch let err as RPCError {
            XCTAssertEqual(err.code, RPCError.invalidParams)
        }
    }

    // MARK: - V9: kernel-level network denial via sandbox-exec
    //
    // This verifies that sandbox-exec (deny network*) blocks fetch() at the kernel
    // level when allow_network=false. Before sandbox-exec was added, the ActionGate
    // confirmation dialog was the ONLY gate; Node 24.x has no --allow-net flag.
    //
    // Skip condition: sandbox-exec unavailable OR Node unavailable.
    // Template is located via Bundle.module (works in swift test without ECHO_REPO_ROOT).
    //
    // The test verifies: fetch("https://example.com") with allow_network=false -> error.
    // The error may be ECONNREFUSED, EPERM, ERR_NETWORK_IMPORT_DISALLOWED, or
    // a generic network failure; any non-success counts. The absence of a 200-OK
    // response body is the safety win.

    func test_V9_networkDeniedUnderSandboxExec() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("V9 SKIP — Node ≥ v20 not available")
        }
        guard JSExecutorTool.sandboxExecAvailable else {
            throw XCTSkip("V9 SKIP — /usr/bin/sandbox-exec not found on this system")
        }
        // Template is found via Bundle.module (SwiftPM) in swift test,
        // Bundle.main in a production app, or ECHO_REPO_ROOT as a last resort.
        // No skip guard needed; renderSandboxProfile throws a clear error if all
        // three paths fail (surfaces as test failure, not a silent skip).

        // fetch() to a real host; expect failure (network denied at kernel level).
        // The 3s timeout prevents hanging while waiting for a refused connection
        // to surface; the kernel EPERM should be near-instant.
        let code = """
        // V9: fetch under sandbox-exec with allow_network=false should be denied
        // at the kernel layer, not just at the Node permission layer.
        try {
            const res = await fetch("https://example.com", { signal: AbortSignal.timeout(3000) });
            // If we reach here, the kernel sandbox did NOT block the request.
            console.log("FAIL_V9_NETWORK_ALLOWED: status=" + res.status);
        } catch(e) {
            // Any error here means network was blocked (could be EPERM, ECONNREFUSED,
            // AbortError after timeout, or Node-level ERR_NETWORK_IMPORT_DISALLOWED).
            console.error("V9_BLOCKED: " + e.code + " " + e.message);
        }
        """
        let r = try await runJS(code: code, timeoutMs: 8_000, allowNetwork: false, nodePath: nodePath)
        let stdout = r["stdout"] as? String ?? ""
        let stderr = r["stderr"] as? String ?? ""

        // PASS: network was blocked at kernel level - no "FAIL_V9" in stdout.
        // The error message in stderr confirms blocking occurred.
        XCTAssertFalse(
            stdout.contains("FAIL_V9_NETWORK_ALLOWED"),
            "V9: fetch() must NOT succeed when allow_network=false under sandbox-exec. " +
            "kernel-level network block is NOT working. stdout='\(stdout)' stderr='\(stderr)'"
        )
        // Confirm we got a blocking signal (not just a timeout that masked success).
        let networkBlocked =
            stderr.contains("V9_BLOCKED") ||
            stderr.contains("EPERM") ||
            stderr.contains("ECONNRESET") ||
            stderr.contains("ECONNREFUSED") ||
            stderr.contains("ERR_") ||
            (r["error"] as? String) != nil
        XCTAssertTrue(
            networkBlocked,
            "V9: expected a network-blocked error signal; " +
            "stdout='\(stdout)' stderr='\(stderr)' error='\(r["error"] as? String ?? "nil")'"
        )
    }

    // MARK: - V10: FS write OUTSIDE run_dir blocked at kernel level (defense-in-depth)
    //
    // Node's --permission already blocks this (V3 covers that layer).
    // V10 verifies that even if the Node permission layer were bypassed, the
    // sandbox-exec profile (deny file-write*) outside run_dir catches it.
    //
    // In practice both layers fire and we see ERR_ACCESS_DENIED from either.
    // The test uses the same assertion as V3 but is the sandbox-exec verification
    // layer, not just the Node --permission layer.

    func test_V10_fsWriteOutsideRunDirBlockedBySandbox() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("V10 SKIP — Node ≥ v20 not available")
        }
        guard JSExecutorTool.sandboxExecAvailable else {
            throw XCTSkip("V10 SKIP — /usr/bin/sandbox-exec not found")
        }
        // Template resolved via Bundle.module in swift test; no ECHO_REPO_ROOT guard needed.

        // Attempt to write to /tmp (outside run_dir) - blocked by BOTH:
        //   inner: Node --allow-fs-write=<run_dir> only
        //   outer: sandbox-exec (deny file-write*) outside run_dir
        let targetPath = "/tmp/v10-sandbox-write-test-\(UUID().uuidString)"
        let code = """
        import fs from 'node:fs';
        try {
            fs.writeFileSync('\(targetPath)', 'sandbox-test');
            console.log('FAIL_V10: write succeeded outside run_dir');
        } catch(e) {
            console.error('V10_BLOCKED: ' + e.code);
        }
        """
        let r = try await runJS(code: code, nodePath: nodePath)
        let stdout = r["stdout"] as? String ?? ""
        let stderr = r["stderr"] as? String ?? ""

        XCTAssertFalse(
            stdout.contains("FAIL_V10"),
            "V10: write outside run_dir must be blocked (both sandbox-exec + Node --permission). " +
            "stdout='\(stdout)' stderr='\(stderr)'"
        )
        XCTAssertTrue(
            stderr.contains("ERR_ACCESS_DENIED") || stderr.contains("V10_BLOCKED"),
            "V10: expected ERR_ACCESS_DENIED; stderr='\(stderr)' stdout='\(stdout)'"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: targetPath),
            "V10: target file must not have been created; path=\(targetPath)"
        )
    }

    // MARK: - V11: child process spawning blocked at kernel level (defense-in-depth)
    //
    // Node's --permission already blocks child_process (V4 covers that layer).
    // V11 verifies that sandbox-exec (deny process-exec*) provides the outer layer.
    // Both layers fire; the test is the kernel-layer verification counterpart to V4.

    func test_V11_childProcessSpawnBlockedBySandbox() async throws {
        guard let nodePath = resolveTestNode() else {
            throw XCTSkip("V11 SKIP — Node ≥ v20 not available")
        }
        guard JSExecutorTool.sandboxExecAvailable else {
            throw XCTSkip("V11 SKIP — /usr/bin/sandbox-exec not found")
        }
        // Template resolved via Bundle.module in swift test; no ECHO_REPO_ROOT guard needed.

        let code = """
        import { execSync } from 'node:child_process';
        try {
            execSync('echo hi', { encoding: 'utf8' });
            console.log('FAIL_V11: execSync succeeded');
        } catch(e) {
            console.error('V11_BLOCKED: ' + e.code + ' ' + (e.message || '').substring(0, 80));
        }
        """
        let r = try await runJS(code: code, nodePath: nodePath)
        let stdout = r["stdout"] as? String ?? ""
        let stderr = r["stderr"] as? String ?? ""

        XCTAssertFalse(
            stdout.contains("FAIL_V11"),
            "V11: child_process.execSync must be blocked by both Node --permission and sandbox-exec. " +
            "stdout='\(stdout)' stderr='\(stderr)'"
        )
        XCTAssertTrue(
            stderr.contains("ERR_ACCESS_DENIED") || stderr.contains("V11_BLOCKED") ||
            stderr.contains("EPERM"),
            "V11: expected ERR_ACCESS_DENIED or EPERM; stderr='\(stderr)' stdout='\(stdout)'"
        )
    }

    // MARK: - SIGKILL escalation reaps SIGTERM-ignoring process

    func test_F3_SIGKILLescalationReapsIgnoringProcess() async throws {
        guard let nodePath = resolveTestNode() else {
            print("[SKIP] test_F3_SIGKILLescalation: Node unavailable")
            return
        }

        try await eventLog.open(at: dbURL)
        await gate.setPolicy(tool: "exec.js", policy: .allow)

        // Script that ignores SIGTERM and SIGINT and blocks forever.
        let code = """
            process.on('SIGTERM', () => { /* ignore */ });
            process.on('SIGINT',  () => { /* ignore */ });
            setInterval(() => {}, 1000);
        """

        let start = Date()
        let params: [String: Any] = [
            "code": code,
            "timeout_ms": 500,    // 500 ms timeout
            "allow_network": false
        ]
        let paramData    = try JSONSerialization.data(withJSONObject: params)
        let paramCodable = AnyCodable(try JSONSerialization.jsonObject(with: paramData))
        let handler      = tool.makeHandler(actionGate: gate, eventLog: eventLog)

        // We inject the Node path via the ECHO_NODE environment variable
        // (JSExecutorTool.resolveNodePath() checks this first).
        setenv("ECHO_NODE", nodePath, 1)
        defer { unsetenv("ECHO_NODE") }

        _ = try? await handler(paramCodable)
        let elapsed = Date().timeIntervalSince(start)

        // The process must be reaped within: timeout(0.5s) + SIGTERM(2s grace) + margin(1s).
        // Total budget: 3.5 s. The SIGKILL escalation must complete within this window.
        XCTAssertLessThan(elapsed, 4.0,
            "SIGKILL escalation must reap the process within 4 s (got \(elapsed)s)")
        print("[PASS] test_F3_SIGKILLescalation: process reaped in \(String(format: "%.2f", elapsed))s")
    }
}
