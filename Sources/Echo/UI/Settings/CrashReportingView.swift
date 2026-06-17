/// UI/Settings/CrashReportingView.swift
/// Crash Reporting consent pane.
///
/// Contents:
/// - Two independent opt-in toggles: Swift crash reports, Python brain crash reports
/// - Both OFF by default (never auto-granted)
/// - Honest copy: what's included, what's excluded, where data goes (Sentry)
/// - Each toggle fires set_crash_reporting_consent RPC + writes settings.json
/// - "Open crash log" button - opens logs/echo.log in default text editor
///
/// macOS HIG: Form + grouped style, SF Symbols, system colors.
/// Accessibility: all interactive elements labelled.

import SwiftUI
import AppKit

// MARK: - CrashReportingViewModel

@MainActor
final class CrashReportingViewModel: ObservableObject {

    // MARK: - Published state

    /// Opt-in for Swift (EchoApp) crash reports.
    @Published var swiftEnabled: Bool = false
    /// Opt-in for Python (echo-brain) crash reports.
    @Published var pythonEnabled: Bool = false

    @Published var saveError: String? = nil

    // MARK: - Dependencies

    private let rpcClient: RPCClient?
    private let settingsURL: URL

    // MARK: - Init

    init(rpcClient: RPCClient? = nil, settingsURL: URL = EchoAppPaths.settingsURL) {
        self.rpcClient = rpcClient
        self.settingsURL = settingsURL
        loadPersistedConsent()
    }

    // MARK: - Load

    private func loadPersistedConsent() {
        guard let data = try? Data(contentsOf: settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        // Default is false if key is absent - matches the "OFF by default" requirement.
        swiftEnabled  = json["crash_reporting_swift_enabled"]  as? Bool ?? false
        pythonEnabled = json["crash_reporting_python_enabled"] as? Bool ?? false
    }

    // MARK: - Toggle handlers

    func toggleSwift(_ enabled: Bool) {
        swiftEnabled = enabled
        saveError = nil
        persistConsent()
        pushConsentToBrain()
    }

    func togglePython(_ enabled: Bool) {
        pythonEnabled = enabled
        saveError = nil
        persistConsent()
        pushConsentToBrain()
    }

    // MARK: - Persistence

    private func persistConsent() {
        var settings: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            settings = existing
        }
        settings["crash_reporting_swift_enabled"]  = swiftEnabled
        settings["crash_reporting_python_enabled"] = pythonEnabled
        guard let data = try? JSONSerialization.data(
            withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) else { return }
        do {
            try data.write(to: settingsURL, options: .atomic)
        } catch {
            saveError = "Could not save consent to settings.json."
        }
    }

    private func pushConsentToBrain() {
        guard let client = rpcClient else { return }
        let params = SetCrashReportingConsentParams(
            swift_enabled: swiftEnabled,
            python_enabled: pythonEnabled
        )
        Task {
            do {
                let _: SetCrashReportingConsentResult = try await client.call(
                    "set_crash_reporting_consent", params: params)
            } catch let error as RPCClientError {
                // -32601: Python handler not yet deployed - degrade gracefully.
                if case .remoteError(-32601, _) = error { return }
                self.saveError = "Could not notify brain of consent change: \(error.localizedDescription)"
            } catch {
                self.saveError = "Could not notify brain of consent change."
            }
        }
    }

    // MARK: - Helpers

    func openEchoLog() {
        NSWorkspace.shared.open(EchoAppPaths.echoLogURL)
    }
}

// MARK: - CrashReportingPane

struct CrashReportingPane: View {
    @StateObject private var viewModel: CrashReportingViewModel

    init(rpcClient: RPCClient? = nil) {
        _viewModel = StateObject(wrappedValue: CrashReportingViewModel(rpcClient: rpcClient))
    }

    var body: some View {
        Form {
            // MARK: What's included / excluded
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    IncludedRow(icon: "checkmark.circle.fill", color: .green,
                                label: "Included",
                                text: "Stack traces, macOS version, Echo version. Nothing else.")
                    IncludedRow(icon: "xmark.circle.fill", color: .red,
                                label: "Never included",
                                text: "Credentials, chat content, file contents, screen captures, personal data of any kind.")
                    IncludedRow(icon: "building.2.fill", color: Color(nsColor: .controlAccentColor),
                                label: "Sent to",
                                text: "Sentry (sentry.io). Data is stored in the EU region. Sentry's privacy policy applies.")
                }
            } header: {
                Text("What's in a Crash Report")
            } footer: {
                Text("Crash reports help the Echo team fix bugs. Participation is entirely optional.")
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Crash report contents. Included: stack traces, macOS version, Echo version. Never included: credentials, chat content, file contents, screen captures. Sent to Sentry, EU region.")

            // MARK: Opt-in toggles
            Section {
                Toggle("Send Swift crash reports (EchoApp)", isOn: $viewModel.swiftEnabled)
                    .accessibilityLabel("Send Swift crash reports")
                    .accessibilityHint("Allow the Echo macOS app to send crash stack traces to Sentry when it crashes. Off by default.")
                    .onChange(of: viewModel.swiftEnabled) { _, newValue in
                        viewModel.toggleSwift(newValue)
                    }

                Toggle("Send Python brain crash reports (echo-brain)", isOn: $viewModel.pythonEnabled)
                    .accessibilityLabel("Send Python brain crash reports")
                    .accessibilityHint("Allow the Echo Python brain process to send crash stack traces to Sentry when it crashes. Off by default.")
                    .onChange(of: viewModel.pythonEnabled) { _, newValue in
                        viewModel.togglePython(newValue)
                    }

                if let error = viewModel.saveError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityLabel("Error: \(error)")
                }
            } header: {
                Text("Opt-in")
            } footer: {
                Text("Each process is controlled independently. Both are off by default.")
            }

            // MARK: Log access
            Section {
                Button("Open echo.log") {
                    viewModel.openEchoLog()
                }
                .accessibilityLabel("Open echo.log in default text editor")
                .accessibilityHint("Opens ~/Library/Application Support/Echo/logs/echo.log")
            } header: {
                Text("Local Crash Log")
            } footer: {
                Text("Crashes are always logged locally regardless of these settings. The log file is never uploaded unless you choose to share it manually.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Crash Reporting")
    }
}

// MARK: - IncludedRow helper

private struct IncludedRow: View {
    let icon: String
    let color: Color
    let label: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.callout)
                .foregroundStyle(color)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(.secondary)
                Text(text)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
