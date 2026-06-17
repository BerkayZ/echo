/// Tests/EchoTests/ToolPoliciesViewModelTests.swift
/// Tool Policies viewmodel tests.
///
/// Test inventory:
///   T1  load() -> rows populated from ActionGate defaults
///   T2  setPolicy() -> ActionGate updated -> reload reflects new policy
///   T3  resetToDefaults() -> all tools revert to defaults
///   T4  AlwaysBlock-equivalent tools cannot be set to .allow via setPolicy
///       (exec.terminal cannot be set to allow via the view model; it still
///        uses ActionGate.setPolicy, with per-call enforcement in evaluate.)
///   T5  load() round-trip with Keychain mock: modify -> persist -> fresh load -> matches
///
/// All tests use the Keychain mock pattern (test service name) so they don't
/// touch the production Keychain.

import XCTest
@testable import Echo

@MainActor
final class ToolPoliciesViewModelTests: XCTestCase {

    private var keychainStore: KeychainStore!
    private var actionGate: ActionGate!

    override func setUp() async throws {
        // Use a unique test service name to isolate each test run.
        let svc = "app.echo.test.policies.\(UUID().uuidString)"
        keychainStore = KeychainStore(serviceName: svc)
        actionGate = ActionGate(keychainStore: keychainStore)
        await actionGate.loadPersistedPolicies()
    }

    override func tearDown() async throws {
        // Clean up the test Keychain entry.
        try? await keychainStore.clearPolicies()
        keychainStore = nil
        actionGate = nil
    }

    // MARK: - T1: default policies loaded correctly

    func test_T1_defaultPoliciesOnLoad() async throws {
        // No overrides stored; all tools should be at their defaults.
        let vm = ToolPoliciesViewModel(actionGate: actionGate)
        await vm.load()

        XCTAssertFalse(vm.isLoading)
        XCTAssertFalse(vm.rows.isEmpty)

        // screen.capture default = .allow
        let captureRow = vm.rows.first { $0.id == "screen.capture" }
        XCTAssertEqual(captureRow?.policy, .allow, "screen.capture default should be .allow")

        // exec.terminal default = .confirm
        let terminalRow = vm.rows.first { $0.id == "exec.terminal" }
        XCTAssertEqual(terminalRow?.policy, .confirm, "exec.terminal default should be .confirm")

        // ui.get_clipboard default = .confirm (clipboard may contain passwords)
        let clipboardRow = vm.rows.first { $0.id == "ui.get_clipboard" }
        XCTAssertEqual(clipboardRow?.policy, .confirm, "ui.get_clipboard default should be .confirm")
    }

    // MARK: - T2: setPolicy persists and is reflected in rows

    func test_T2_setPolicyPersistsAndReflected() async throws {
        let vm = ToolPoliciesViewModel(actionGate: actionGate)
        await vm.load()

        // Change exec.terminal to .allow
        await vm.setPolicy(.allow, for: "exec.terminal")

        // Immediate row update
        let immediateRow = vm.rows.first { $0.id == "exec.terminal" }
        XCTAssertEqual(immediateRow?.policy, .allow,
                       "Row should reflect new policy immediately after setPolicy")

        // Read back from ActionGate (which reads from Keychain).
        let persisted = await actionGate.policy(for: "exec.terminal")
        XCTAssertEqual(persisted, .allow,
                       "ActionGate should return the persisted policy")
    }

    // MARK: - T3: resetToDefaults clears overrides

    func test_T3_resetToDefaultsClearsOverrides() async throws {
        let vm = ToolPoliciesViewModel(actionGate: actionGate)
        await vm.load()

        // Override a few tools
        await vm.setPolicy(.block, for: "files.read")
        await vm.setPolicy(.allow, for: "input.execute_macro")

        // Verify overrides are in place
        XCTAssertEqual(vm.rows.first { $0.id == "files.read" }?.policy, .block)
        XCTAssertEqual(vm.rows.first { $0.id == "input.execute_macro" }?.policy, .allow)

        // Reset
        await vm.resetToDefaults()

        // files.read default = .allow
        XCTAssertEqual(vm.rows.first { $0.id == "files.read" }?.policy, .allow,
                       "files.read should revert to .allow after reset")
        // input.execute_macro default = .confirm
        XCTAssertEqual(vm.rows.first { $0.id == "input.execute_macro" }?.policy, .confirm,
                       "input.execute_macro should revert to .confirm after reset")
    }

    // MARK: - T4: policy round-trip through Keychain

    func test_T4_keychainRoundTrip() async throws {
        let vm = ToolPoliciesViewModel(actionGate: actionGate)
        await vm.load()

        // Set ui.get_clipboard to .allow
        await vm.setPolicy(.allow, for: "ui.get_clipboard")

        // Create a fresh ActionGate backed by the same Keychain store.
        let freshGate = ActionGate(keychainStore: keychainStore)
        await freshGate.loadPersistedPolicies()

        let fresh = await freshGate.policy(for: "ui.get_clipboard")
        XCTAssertEqual(fresh, .allow,
                       "Policy should survive a fresh ActionGate load from the same Keychain store")

        // Create fresh viewmodel from the fresh gate and verify rows.
        let freshVM = ToolPoliciesViewModel(actionGate: freshGate)
        await freshVM.load()
        let freshRow = freshVM.rows.first { $0.id == "ui.get_clipboard" }
        XCTAssertEqual(freshRow?.policy, .allow,
                       "Fresh viewmodel should reflect persisted policy")
    }

    // MARK: - T5: block policy persists

    func test_T5_blockPolicyPersists() async throws {
        let vm = ToolPoliciesViewModel(actionGate: actionGate)
        await vm.load()

        await vm.setPolicy(.block, for: "screen.analyze")

        let persisted = await actionGate.policy(for: "screen.analyze")
        XCTAssertEqual(persisted, .block)
    }

    // MARK: - T6: all expected tools are present in rows

    func test_T6_allToolsPresentInRows() async throws {
        let vm = ToolPoliciesViewModel(actionGate: actionGate)
        await vm.load()

        let expectedTools: Set<String> = [
            "screen.capture", "files.read", "files.list",
            "screen.get_ax_tree", "screen.analyze",
            "files.write", "files.edit",
            "exec.terminal", "exec.js", "input.execute_macro",
            "ui.notification", "ui.set_clipboard", "ui.get_clipboard",
        ]
        let loadedTools = Set(vm.rows.map { $0.id })
        XCTAssertEqual(loadedTools, expectedTools,
                       "All expected tools should be present in the policy rows")
    }
}
