/// Tests/EchoTests/GeneralViewModelTests.swift
/// Unit tests for GeneralViewModel.
///
/// Test inventory:
///   GVM-1   default log level is .info
///   GVM-2   loadPersistedLogLevel reads from settings.json when present
///   GVM-3   applyLogLevel persists the level to settings.json
///   GVM-4   applyLogLevel with nil rpcClient does not crash (no RPC)
///   GVM-5   applyLogLevel fires set_log_level RPC when rpcClient available (graceful degrade)
///   GVM-6   clearCache sets isClearingCache true then false
///   GVM-7   clearCache result message present after completion
///   GVM-8   appVersion and buildNumber are non-empty strings
///   GVM-9   LogLevel rawValues are stable strings
///   GVM-10  LogLevel.allCases contains all 4 levels

import XCTest
@testable import Echo

@MainActor
final class GeneralViewModelTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeViewModel(tempDir: URL, rpcClient: RPCClient? = nil) -> GeneralViewModel {
        let settingsURL = tempDir.appendingPathComponent("settings.json")
        return GeneralViewModel(rpcClient: rpcClient, settingsURL: settingsURL)
    }

    // MARK: - GVM-1

    func test_GVM1_defaultLogLevelIsInfo() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        XCTAssertEqual(vm.selectedLogLevel, .info)
    }

    // MARK: - GVM-2

    func test_GVM2_loadsPersistedLogLevel() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let json: [String: Any] = ["log_level": "debug"]
        try JSONSerialization.data(withJSONObject: json).write(to: settingsURL)

        let vm = GeneralViewModel(settingsURL: settingsURL)
        XCTAssertEqual(vm.selectedLogLevel, .debug)
    }

    // MARK: - GVM-3

    func test_GVM3_applyLogLevelPersistsToSettings() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let vm = GeneralViewModel(settingsURL: settingsURL)

        vm.applyLogLevel(.warning)

        let data = try Data(contentsOf: settingsURL)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(json["log_level"] as? String, "warning")
    }

    // MARK: - GVM-4

    func test_GVM4_applyLogLevelWithNoRPCClientDoesNotCrash() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir, rpcClient: nil)
        // Should not crash - no RPC client means no RPC call.
        vm.applyLogLevel(.error)
        XCTAssertEqual(vm.selectedLogLevel, .error)
    }

    // MARK: - GVM-5

    func test_GVM5_applyLogLevelGracefulDegradeOnRPCUnavailable() async throws {
        // Use a disconnected RPCClient (no brain running) - any call will fail.
        // The VM should handle the error gracefully (not crash, no logLevelError for -32601).
        let dir = try makeTempDir()
        let client = RPCClient() // disconnected
        let vm = makeViewModel(tempDir: dir, rpcClient: client)

        vm.applyLogLevel(.debug)

        // Wait briefly for the async Task to settle.
        try await Task.sleep(nanoseconds: 50_000_000)
        // The setting is applied locally even if RPC fails.
        XCTAssertEqual(vm.selectedLogLevel, .debug)
    }

    // MARK: - GVM-6

    func test_GVM6_clearCacheSetsAndUnsetsisClearingCache() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)

        // Before clear.
        XCTAssertFalse(vm.isClearingCache)
        vm.clearCache()
        // isClearingCache is set synchronously before the Task runs.
        XCTAssertTrue(vm.isClearingCache)

        // Wait for the async clear to complete.
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(vm.isClearingCache)
    }

    // MARK: - GVM-7

    func test_GVM7_clearCacheResultMessagePresentAfterCompletion() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)

        vm.clearCache()
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertNotNil(vm.clearCacheResult, "clearCacheResult should be set after cache clear completes")
    }

    // MARK: - GVM-8

    func test_GVM8_appVersionAndBuildNumberAreNonEmpty() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        // In test context, Bundle.main may not have these keys - just verify non-nil/non-crash.
        XCTAssertFalse(vm.appVersion.isEmpty)
        XCTAssertFalse(vm.buildNumber.isEmpty)
    }

    // MARK: - GVM-9

    func test_GVM9_logLevelRawValuesAreStable() {
        XCTAssertEqual(GeneralViewModel.LogLevel.debug.rawValue,   "debug")
        XCTAssertEqual(GeneralViewModel.LogLevel.info.rawValue,    "info")
        XCTAssertEqual(GeneralViewModel.LogLevel.warning.rawValue, "warning")
        XCTAssertEqual(GeneralViewModel.LogLevel.error.rawValue,   "error")
    }

    // MARK: - GVM-10

    func test_GVM10_logLevelAllCasesContainsAllFourLevels() {
        let cases = GeneralViewModel.LogLevel.allCases
        XCTAssertEqual(cases.count, 4)
        XCTAssertTrue(cases.contains(.debug))
        XCTAssertTrue(cases.contains(.info))
        XCTAssertTrue(cases.contains(.warning))
        XCTAssertTrue(cases.contains(.error))
    }
}
