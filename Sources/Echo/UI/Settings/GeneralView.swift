/// UI/Settings/GeneralView.swift
/// General Settings pane.
///
/// Contents:
///   - App version and build number
///   - "Re-run Onboarding" button
///   - "Open workdir in Finder" button
///   - Log level picker (debug/info/warning/error).
///     Fires set_log_level RPC to the brain and writes to settings.json.
///   - "Clear cache / screenshots" action
///
/// macOS HIG: Form + grouped style, SF Symbols, system colors.
/// Accessibility: all interactive elements labelled.

import SwiftUI
import AppKit

// MARK: - GeneralViewModel

@MainActor
final class GeneralViewModel: ObservableObject {

    // MARK: - Log level

    enum LogLevel: String, CaseIterable, Identifiable {
        case debug   = "debug"
        case info    = "info"
        case warning = "warning"
        case error   = "error"

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .debug:   return "Debug"
            case .info:    return "Info"
            case .warning: return "Warning"
            case .error:   return "Error"
            }
        }
    }

    // MARK: - Published state

    @Published var selectedLogLevel: LogLevel = .info
    @Published var isClearingCache: Bool = false
    @Published var clearCacheResult: String? = nil
    @Published var logLevelError: String? = nil

    // MARK: - Dependencies

    private let rpcClient: RPCClient?
    private let settingsURL: URL

    // MARK: - Init

    init(rpcClient: RPCClient? = nil, settingsURL: URL = EchoAppPaths.settingsURL) {
        self.rpcClient = rpcClient
        self.settingsURL = settingsURL
        loadPersistedLogLevel()
    }

    // MARK: - Load

    private func loadPersistedLogLevel() {
        guard let data = try? Data(contentsOf: settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = json["log_level"] as? String,
              let level = LogLevel(rawValue: raw)
        else { return }
        selectedLogLevel = level
    }

    // MARK: - Log level change

    func applyLogLevel(_ level: LogLevel) {
        selectedLogLevel = level
        persistLogLevel(level)
        guard let client = rpcClient else { return }
        Task {
            do {
                let params = SetLogLevelParams(level: level.rawValue)
                let result: SetLogLevelResult = try await client.call("set_log_level", params: params)
                if !result.ok {
                    self.logLevelError = "Brain rejected log level change."
                }
            } catch let error as RPCClientError {
                // -32601 method not found: Python handler not yet deployed. Degrade gracefully.
                if case .remoteError(-32601, _) = error { return }
                self.logLevelError = "Could not update brain log level: \(error.localizedDescription)"
            } catch {
                self.logLevelError = "Could not update brain log level."
            }
        }
    }

    private func persistLogLevel(_ level: LogLevel) {
        var settings: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            settings = existing
        }
        settings["log_level"] = level.rawValue
        guard let data = try? JSONSerialization.data(
            withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: settingsURL, options: .atomic)
    }

    // MARK: - Clear cache

    func clearCache() {
        isClearingCache = true
        clearCacheResult = nil
        Task {
            var deletedCount = 0
            let cacheURLs: [URL] = [EchoAppPaths.screenshotCacheURL, EchoAppPaths.llmCacheURL]
            for dirURL in cacheURLs {
                guard let contents = try? FileManager.default.contentsOfDirectory(
                    at: dirURL, includingPropertiesForKeys: nil) else { continue }
                for fileURL in contents {
                    if (try? FileManager.default.removeItem(at: fileURL)) != nil {
                        deletedCount += 1
                    }
                }
            }
            self.isClearingCache = false
            self.clearCacheResult = deletedCount == 0
                ? "Cache is already empty."
                : "Cleared \(deletedCount) cached file\(deletedCount == 1 ? "" : "s")."
        }
    }

    // MARK: - App info helpers

    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
    }

    var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
    }
}

// MARK: - GeneralPane

struct GeneralPane: View {
    @StateObject private var viewModel: GeneralViewModel
    let onRunOnboarding: () -> Void

    init(
        rpcClient: RPCClient? = nil,
        onRunOnboarding: @escaping () -> Void
    ) {
        _viewModel = StateObject(wrappedValue: GeneralViewModel(rpcClient: rpcClient))
        self.onRunOnboarding = onRunOnboarding
    }

    var body: some View {
        Form {
            // MARK: App info
            Section {
                LabeledContent("Version") {
                    Text("\(viewModel.appVersion) (\(viewModel.buildNumber))")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("App version \(viewModel.appVersion), build \(viewModel.buildNumber)")
            } header: {
                Text("About Echo")
            }

            // MARK: Workdir
            Section {
                Button("Open workdir in Finder") {
                    NSWorkspace.shared.open(EchoAppPaths.workdirURL)
                }
                .accessibilityLabel("Open workdir in Finder")
                .accessibilityHint("Opens ~/Library/Application Support/Echo/workdir")

                Button("Re-run Onboarding") {
                    onRunOnboarding()
                }
                .accessibilityLabel("Re-run Onboarding")
                .accessibilityHint("Opens the onboarding flow from the beginning")
            } header: {
                Text("Setup")
            }

            // MARK: Log level
            Section {
                Picker("Log Level", selection: $viewModel.selectedLogLevel) {
                    ForEach(GeneralViewModel.LogLevel.allCases) { level in
                        Text(level.displayName).tag(level)
                    }
                }
                .accessibilityLabel("Log Level")
                .accessibilityHint("Controls the verbosity of Echo's log output. Debug is most verbose.")
                .onChange(of: viewModel.selectedLogLevel) { _, newLevel in
                    viewModel.applyLogLevel(newLevel)
                }

                if let error = viewModel.logLevelError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Log level error: \(error)")
                }

                Text("Log files are at ~/Library/Application Support/Echo/logs/")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Logging")
            } footer: {
                Text("\"Debug\" level generates verbose output suitable for troubleshooting. \"Warning\" or above is recommended for normal use.")
            }

            // MARK: Cache
            Section {
                if viewModel.isClearingCache {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Clearing…").foregroundStyle(.secondary)
                    }
                } else {
                    Button("Clear cache and screenshots") {
                        viewModel.clearCache()
                    }
                    .accessibilityLabel("Clear cache and screenshots")
                    .accessibilityHint("Deletes cached screenshots and LLM response cache from the Echo support directory")
                }

                if let result = viewModel.clearCacheResult {
                    Text(result)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(result)
                }
            } header: {
                Text("Storage")
            } footer: {
                Text("Screenshots are automatically pruned after 7 days. Use this to clear them immediately.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
    }
}
