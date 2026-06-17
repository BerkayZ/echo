/// UI/Onboarding/OnboardingViewModel.swift
/// ViewModel for the multi-step onboarding flow.
///
/// Responsibilities:
/// - Owns the current step and drives step progression / skip paths.
/// - Persists `onboarding_completed` flag to settings.json.
/// - Reads the flag on init so AppDelegate can query `isOnboardingCompleted`
///     without loading the whole flow.
/// - Provides heartbeat opt-in state that is written to settings.json
///     alongside the completion flag.
///
/// Permission grant calls delegate to PermissionsCoordinator / OS API.
/// The actual TCC dialogs are triggered here (after the in-app explainer)
/// per SPEC §8.1 pre-prompt requirement.

import Foundation
import SwiftUI
import AppKit
import ApplicationServices
import UserNotifications

// MARK: - OnboardingStep

/// Full onboarding step sequence.
/// Displayed in this order; steps may be skipped by the user.
enum OnboardingStep: CaseIterable {
    case welcome
    case permissionScreenRecording
    case permissionAccessibility
    case permissionNotifications
    case permissionAppleEvents
    case credentials
    case soulPrimer
    case trustBoundary
    case heartbeatOptIn
    case ready
}

// MARK: - OnboardingViewModel

@MainActor
final class OnboardingViewModel: ObservableObject {

    // MARK: - Published state

    @Published var currentStep: OnboardingStep = .welcome
    @Published var heartbeatEnabled: Bool = false
    @Published var heartbeatIntervalMinutes: Int = 30
    @Published var screenRecordingGranted: Bool = false
    @Published var accessibilityGranted: Bool = false
    @Published var notificationsGranted: Bool = false

    // MARK: - Private

    private let settingsURL: URL
    private let keychainStore: KeychainStore

    // MARK: - Init

    init(keychainStore: KeychainStore, settingsURL: URL = EchoAppPaths.settingsURL) {
        self.keychainStore = keychainStore
        self.settingsURL = settingsURL
        self.screenRecordingGranted = PermissionsCoordinator.isScreenRecordingAuthorized()
    }

    // MARK: - Step navigation

    var totalSteps: Int { OnboardingStep.allCases.count }

    var currentStepIndex: Int {
        OnboardingStep.allCases.firstIndex(of: currentStep) ?? 0
    }

    func advance() {
        let cases = OnboardingStep.allCases
        let idx = currentStepIndex
        if idx < cases.count - 1 {
            currentStep = cases[idx + 1]
        }
    }

    func skip() {
        advance()
    }

    // MARK: - Permission grant actions
    // Each method triggers the OS permission dialog after the in-app explainer
    // has been shown (pre-prompt requirement from SPEC §8.1).

    func requestScreenRecording() {
        // CGRequestScreenCaptureAccess() shows the OS dialog.
        CGRequestScreenCaptureAccess()
        // Re-check after a short delay - TCC decision may be immediate.
        Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self.screenRecordingGranted = PermissionsCoordinator.isScreenRecordingAuthorized()
        }
    }

    func requestAccessibility() {
        // AXIsProcessTrustedWithOptions triggers the OS Accessibility prompt.
        // kAXTrustedCheckOptionPrompt is a CFString constant from ApplicationServices.
        // We build the options dict without capturing the CF key across actor hops.
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        self.accessibilityGranted = trusted
        if !trusted {
            // Poll briefly - the user may grant in the System Settings sheet.
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self.accessibilityGranted = AXIsProcessTrusted()
            }
        }
    }

    func requestNotifications() async {
        do {
            let center = UNUserNotificationCenter.current()
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            self.notificationsGranted = granted
        } catch {
            self.notificationsGranted = false
        }
    }

    func openSystemPreferencesForFullDiskAccess() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Heartbeat opt-in

    func setHeartbeatEnabled(_ enabled: Bool) {
        heartbeatEnabled = enabled
    }

    func setHeartbeatInterval(_ minutes: Int) {
        heartbeatIntervalMinutes = max(5, min(1440, minutes))
    }

    // MARK: - Completion

    /// Mark onboarding complete: persist flag + heartbeat opt-in to settings.json.
    func completeOnboarding() {
        persistSettings()
    }

    // MARK: - Persistence

    private func persistSettings() {
        // Read existing settings.json to merge, then write.
        var settings: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            settings = existing
        }
        settings["onboarding_completed"] = true
        settings["heartbeat_enabled"] = heartbeatEnabled
        settings["heartbeat_interval_minutes"] = heartbeatIntervalMinutes
        guard let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) else { return }
        do {
            // Ensure config directory exists before writing.
            try FileManager.default.createDirectory(
                at: EchoAppPaths.configURL, withIntermediateDirectories: true)
            try data.write(to: settingsURL, options: .atomic)
        } catch {
            // Non-fatal - onboarding still advances.
        }
    }

    // MARK: - Static helpers

    /// Returns true if onboarding has been completed (settings.json flag present + true).
    static func isOnboardingCompleted(settingsURL: URL = EchoAppPaths.settingsURL) -> Bool {
        guard let data = try? Data(contentsOf: settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return json["onboarding_completed"] as? Bool == true
    }
}
