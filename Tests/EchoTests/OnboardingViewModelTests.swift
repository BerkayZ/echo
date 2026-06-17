/// Tests/EchoTests/OnboardingViewModelTests.swift
/// Unit tests for OnboardingViewModel.
///
/// Test inventory:
///   OVM-1   initial step is .welcome
///   OVM-2   advance() moves to the next step
///   OVM-3   advance() at last step does not overflow
///   OVM-4   skip() calls advance()
///   OVM-5   currentStepIndex matches CaseIterable position
///   OVM-6   totalSteps equals OnboardingStep.allCases.count
///   OVM-7   completeOnboarding() writes onboarding_completed=true to settings.json
///   OVM-8   completeOnboarding() writes heartbeat_enabled to settings.json
///   OVM-9   completeOnboarding() writes heartbeat_interval_minutes to settings.json
///   OVM-10  isOnboardingCompleted() returns false when settings.json absent
///   OVM-11  isOnboardingCompleted() returns false when flag is false
///   OVM-12  isOnboardingCompleted() returns true when flag is true
///   OVM-13  setHeartbeatEnabled() updates the published property
///   OVM-14  setHeartbeatInterval() clamps to [5,1440]
///   OVM-15  step progression covers all steps in order

import XCTest
@testable import Echo

@MainActor
final class OnboardingViewModelTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeViewModel(tempDir: URL) throws -> OnboardingViewModel {
        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let store = KeychainStore()
        return OnboardingViewModel(keychainStore: store, settingsURL: settingsURL)
    }

    // MARK: - OVM-1

    func test_OVM1_initialStepIsWelcome() async throws {
        let dir = try makeTempDir()
        let vm = try makeViewModel(tempDir: dir)
        XCTAssertEqual(vm.currentStep, .welcome)
    }

    // MARK: - OVM-2

    func test_OVM2_advanceMovesToNextStep() async throws {
        let dir = try makeTempDir()
        let vm = try makeViewModel(tempDir: dir)
        vm.advance()
        XCTAssertEqual(vm.currentStep, .permissionScreenRecording)
    }

    // MARK: - OVM-3

    func test_OVM3_advanceAtLastStepDoesNotOverflow() async throws {
        let dir = try makeTempDir()
        let vm = try makeViewModel(tempDir: dir)
        // Advance to the last step.
        let last = OnboardingStep.allCases.last!
        while vm.currentStep != last {
            vm.advance()
        }
        // One more advance should not crash or go past the last step.
        vm.advance()
        XCTAssertEqual(vm.currentStep, last)
    }

    // MARK: - OVM-4

    func test_OVM4_skipCallsAdvance() async throws {
        let dir = try makeTempDir()
        let vm = try makeViewModel(tempDir: dir)
        vm.skip()
        XCTAssertEqual(vm.currentStep, OnboardingStep.allCases[1])
    }

    // MARK: - OVM-5

    func test_OVM5_currentStepIndexMatchesCaseIterablePosition() async throws {
        let dir = try makeTempDir()
        let vm = try makeViewModel(tempDir: dir)
        XCTAssertEqual(vm.currentStepIndex, 0)
        vm.advance()
        XCTAssertEqual(vm.currentStepIndex, 1)
    }

    // MARK: - OVM-6

    func test_OVM6_totalStepsEqualsAllCasesCount() async throws {
        let dir = try makeTempDir()
        let vm = try makeViewModel(tempDir: dir)
        XCTAssertEqual(vm.totalSteps, OnboardingStep.allCases.count)
    }

    // MARK: - OVM-7

    func test_OVM7_completeOnboardingWritesFlag() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let store = KeychainStore()
        let vm = OnboardingViewModel(keychainStore: store, settingsURL: settingsURL)

        vm.completeOnboarding()

        let data = try Data(contentsOf: settingsURL)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(json["onboarding_completed"] as? Bool, true)
    }

    // MARK: - OVM-8

    func test_OVM8_completeOnboardingWritesHeartbeatEnabled() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let store = KeychainStore()
        let vm = OnboardingViewModel(keychainStore: store, settingsURL: settingsURL)
        vm.heartbeatEnabled = true

        vm.completeOnboarding()

        let data = try Data(contentsOf: settingsURL)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(json["heartbeat_enabled"] as? Bool, true)
    }

    // MARK: - OVM-9

    func test_OVM9_completeOnboardingWritesIntervalMinutes() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let store = KeychainStore()
        let vm = OnboardingViewModel(keychainStore: store, settingsURL: settingsURL)
        vm.heartbeatIntervalMinutes = 15

        vm.completeOnboarding()

        let data = try Data(contentsOf: settingsURL)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(json["heartbeat_interval_minutes"] as? Int, 15)
    }

    // MARK: - OVM-10

    func test_OVM10_isCompletedReturnsFalseWhenSettingsAbsent() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("no-settings.json")
        XCTAssertFalse(OnboardingViewModel.isOnboardingCompleted(settingsURL: settingsURL))
    }

    // MARK: - OVM-11

    func test_OVM11_isCompletedReturnsFalseWhenFlagIsFalse() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let json: [String: Any] = ["onboarding_completed": false]
        let data = try JSONSerialization.data(withJSONObject: json)
        try data.write(to: settingsURL)

        XCTAssertFalse(OnboardingViewModel.isOnboardingCompleted(settingsURL: settingsURL))
    }

    // MARK: - OVM-12

    func test_OVM12_isCompletedReturnsTrueWhenFlagIsTrue() async throws {
        let dir = try makeTempDir()
        let settingsURL = dir.appendingPathComponent("settings.json")
        let json: [String: Any] = ["onboarding_completed": true]
        let data = try JSONSerialization.data(withJSONObject: json)
        try data.write(to: settingsURL)

        XCTAssertTrue(OnboardingViewModel.isOnboardingCompleted(settingsURL: settingsURL))
    }

    // MARK: - OVM-13

    func test_OVM13_setHeartbeatEnabledUpdatesPublishedProperty() async throws {
        let dir = try makeTempDir()
        let vm = try makeViewModel(tempDir: dir)
        XCTAssertFalse(vm.heartbeatEnabled)
        vm.setHeartbeatEnabled(true)
        XCTAssertTrue(vm.heartbeatEnabled)
    }

    // MARK: - OVM-14

    func test_OVM14_setHeartbeatIntervalClamps() async throws {
        let dir = try makeTempDir()
        let vm = try makeViewModel(tempDir: dir)

        vm.setHeartbeatInterval(0)
        XCTAssertEqual(vm.heartbeatIntervalMinutes, 5, "Below minimum should clamp to 5")

        vm.setHeartbeatInterval(9999)
        XCTAssertEqual(vm.heartbeatIntervalMinutes, 1440, "Above maximum should clamp to 1440")

        vm.setHeartbeatInterval(30)
        XCTAssertEqual(vm.heartbeatIntervalMinutes, 30, "Within range should be accepted as-is")
    }

    // MARK: - OVM-15

    func test_OVM15_stepProgressionCoversAllStepsInOrder() async throws {
        let dir = try makeTempDir()
        let vm = try makeViewModel(tempDir: dir)
        let expected = OnboardingStep.allCases

        var visited: [OnboardingStep] = [vm.currentStep]
        for _ in 0..<(expected.count - 1) {
            vm.advance()
            visited.append(vm.currentStep)
        }
        XCTAssertEqual(visited, expected)
    }
}
