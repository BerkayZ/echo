/// Tests/EchoTests/CrashReportingViewModelTests.swift
/// Unit tests for CrashReportingViewModel.
///
/// Test inventory:
///   CRV-1   swiftEnabled defaults to false
///   CRV-2   pythonEnabled defaults to false
///   CRV-3   toggleSwift(true) sets swiftEnabled and writes settings.json
///   CRV-4   togglePython(true) sets pythonEnabled and writes settings.json
///   CRV-5   both toggles are independent (toggling swift does not change python)
///   CRV-6   toggleSwift(false) writes false to settings.json
///   CRV-7   loadPersistedConsent reads both flags from settings.json
///   CRV-8   toggleSwift with nil rpcClient does not crash
///   CRV-9   togglePython with nil rpcClient does not crash
///   CRV-10  set_crash_reporting_consent RPC graceful degrade on -32601
///   CRV-11  both flags default false on first launch (no auto-grant)

import XCTest
@testable import Echo

@MainActor
final class CrashReportingViewModelTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeViewModel(tempDir: URL, rpcClient: RPCClient? = nil) -> CrashReportingViewModel {
        let settingsURL = tempDir.appendingPathComponent("settings.json")
        return CrashReportingViewModel(rpcClient: rpcClient, settingsURL: settingsURL)
    }

    private func readSettings(_ tempDir: URL) throws -> [String: Any] {
        let url = tempDir.appendingPathComponent("settings.json")
        let data = try Data(contentsOf: url)
        return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    // MARK: - CRV-1

    func test_CRV1_swiftEnabledDefaultsFalse() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        XCTAssertFalse(vm.swiftEnabled, "Swift crash reporting MUST default to OFF (no auto-grant constraint)")
    }

    // MARK: - CRV-2

    func test_CRV2_pythonEnabledDefaultsFalse() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        XCTAssertFalse(vm.pythonEnabled, "Python crash reporting MUST default to OFF (no auto-grant constraint)")
    }

    // MARK: - CRV-3

    func test_CRV3_toggleSwiftTrueWritesToSettings() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        vm.toggleSwift(true)

        let json = try readSettings(dir)
        XCTAssertEqual(json["crash_reporting_swift_enabled"] as? Bool, true)
    }

    // MARK: - CRV-4

    func test_CRV4_togglePythonTrueWritesToSettings() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        vm.togglePython(true)

        let json = try readSettings(dir)
        XCTAssertEqual(json["crash_reporting_python_enabled"] as? Bool, true)
    }

    // MARK: - CRV-5

    func test_CRV5_togglesAreIndependent() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        vm.toggleSwift(true)

        XCTAssertTrue(vm.swiftEnabled)
        XCTAssertFalse(vm.pythonEnabled, "Toggling Swift should not affect Python state")

        let json = try readSettings(dir)
        XCTAssertEqual(json["crash_reporting_swift_enabled"] as? Bool, true)
        XCTAssertEqual(json["crash_reporting_python_enabled"] as? Bool, false)
    }

    // MARK: - CRV-6

    func test_CRV6_toggleSwiftFalseWritesFalseToSettings() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir)
        vm.toggleSwift(true)
        vm.toggleSwift(false)

        let json = try readSettings(dir)
        XCTAssertEqual(json["crash_reporting_swift_enabled"] as? Bool, false)
    }

    // MARK: - CRV-7

    func test_CRV7_loadsPersistedConsent() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let json: [String: Any] = [
            "crash_reporting_swift_enabled": true,
            "crash_reporting_python_enabled": false
        ]
        try JSONSerialization.data(withJSONObject: json).write(to: settingsURL)

        let vm = CrashReportingViewModel(settingsURL: settingsURL)
        XCTAssertTrue(vm.swiftEnabled)
        XCTAssertFalse(vm.pythonEnabled)
    }

    // MARK: - CRV-8

    func test_CRV8_toggleSwiftWithNilRPCDoesNotCrash() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir, rpcClient: nil)
        vm.toggleSwift(true) // No crash expected
        XCTAssertTrue(vm.swiftEnabled)
    }

    // MARK: - CRV-9

    func test_CRV9_togglePythonWithNilRPCDoesNotCrash() async throws {
        let dir = try makeTempDir()
        let vm = makeViewModel(tempDir: dir, rpcClient: nil)
        vm.togglePython(true) // No crash expected
        XCTAssertTrue(vm.pythonEnabled)
    }

    // MARK: - CRV-10

    func test_CRV10_setConsentRPCGracefulDegradeOn32601() async throws {
        let dir = try makeTempDir()
        let client = RPCClient() // disconnected; will throw
        let vm = makeViewModel(tempDir: dir, rpcClient: client)

        vm.toggleSwift(true)
        // Allow the async RPC Task to settle.
        try await Task.sleep(nanoseconds: 100_000_000)

        // Local state should still be set even if RPC failed.
        XCTAssertTrue(vm.swiftEnabled)
        // Settings should be persisted locally.
        let json = try readSettings(dir)
        XCTAssertEqual(json["crash_reporting_swift_enabled"] as? Bool, true)
    }

    // MARK: - CRV-11
    // This test documents the "no auto-grant" constraint for the security auditor.

    func test_CRV11_bothFlagsDefaultFalseOnFreshInstall() async throws {
        let dir = try makeTempDir()
        // No settings.json; simulates fresh install.
        let settingsURL = dir.appendingPathComponent("settings.json")
        let vm = CrashReportingViewModel(settingsURL: settingsURL)

        XCTAssertFalse(vm.swiftEnabled,
            "Swift crash reporting must be OFF on first launch; no auto-grant.")
        XCTAssertFalse(vm.pythonEnabled,
            "Python crash reporting must be OFF on first launch; no auto-grant.")
    }
}
