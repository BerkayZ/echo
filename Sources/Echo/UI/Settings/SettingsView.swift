/// UI/Settings/SettingsView.swift
/// Settings window with sidebar navigation.
///
/// Sidebar order:
///   General, Models, Spend Cap, Crash Reporting,
///   Tool Policies, File Access, Activity Log, Soul, Heartbeat, About

import SwiftUI
import AppKit

// MARK: - Settings coordinator (environment object)

/// Provides Settings views with access to ActionGate, EventLog, SoulService,
/// HeartbeatScheduler, and RPCClient without coupling them to AppDelegate.
/// Inject via .environmentObject(settingsCoordinator) at the window level.
@MainActor
final class SettingsCoordinator: ObservableObject {
    let actionGate: ActionGate
    let eventLog: EventLog
    let soulService: SoulService
    /// HeartbeatScheduler for the Heartbeat pane (live timer control).
    let heartbeatScheduler: HeartbeatScheduler
    /// RPCClient for heartbeat config RPCs. Optional (nil when the brain is not yet connected).
    let rpcClient: RPCClient?
    /// Callback so GeneralPane can trigger the re-run onboarding flow.
    let onRunOnboarding: (() -> Void)?

    init(
        actionGate: ActionGate,
        eventLog: EventLog,
        soulService: SoulService,
        heartbeatScheduler: HeartbeatScheduler,
        rpcClient: RPCClient? = nil,
        onRunOnboarding: (() -> Void)? = nil
    ) {
        self.actionGate          = actionGate
        self.eventLog            = eventLog
        self.soulService         = soulService
        self.heartbeatScheduler  = heartbeatScheduler
        self.rpcClient           = rpcClient
        self.onRunOnboarding     = onRunOnboarding
    }
}

// MARK: - Sidebar category

enum SettingsCategory: String, CaseIterable, Identifiable {
    // Sidebar order: General, Models, Spend Cap, Crash Reporting,
    //               Tool Policies, File Access, Activity Log, Soul, Heartbeat, About
    case general        = "General"
    case models         = "Models"
    case spendCap       = "Spend Cap"
    case crashReporting = "Crash Reporting"
    case toolPolicies   = "Tool Policies"
    case fileAccess     = "File Access"
    case activityLog    = "Activity Log"
    case soul           = "Soul"
    case heartbeat      = "Heartbeat"
    case about          = "About"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .general:        return "gearshape"
        case .models:         return "cpu"
        case .spendCap:       return "dollarsign.circle"
        case .crashReporting: return "ladybug"
        case .toolPolicies:   return "checkmark.shield"
        case .fileAccess:     return "folder.badge.gearshape"
        case .activityLog:    return "list.bullet.rectangle"
        case .soul:           return "doc.text"
        case .heartbeat:      return "timer"
        case .about:          return "info.circle"
        }
    }
}

// MARK: - SettingsRootView

struct SettingsRootView: View {
    @EnvironmentObject private var coordinator: SettingsCoordinator
    @State private var selection: SettingsCategory? = .general

    var body: some View {
        NavigationSplitView {
            List(SettingsCategory.allCases, selection: $selection) { category in
                Label(category.rawValue, systemImage: category.icon)
                    .tag(category)
                    .accessibilityLabel(category.rawValue)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 160, ideal: 190)
            // Remove the auto-injected sidebar collapse/expand toggle from the
            // title bar. macOS 14+ (Sonoma) supports .toolbar(removing:) on the
            // deployment floor, so this is safe without any availability guard.
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                switch selection ?? .general {
                case .general:
                    GeneralPane(
                        rpcClient: coordinator.rpcClient,
                        onRunOnboarding: { coordinator.onRunOnboarding?() }
                    )
                case .models:
                    ModelsPane(rpcClient: coordinator.rpcClient)
                case .spendCap:
                    SpendCapPane(rpcClient: coordinator.rpcClient)
                case .crashReporting:
                    CrashReportingPane(rpcClient: coordinator.rpcClient)
                case .toolPolicies:
                    ToolPoliciesPane()
                        .environmentObject(coordinator)
                case .fileAccess:
                    FileAccessPane()
                case .activityLog:
                    ActivityLogView()
                        .environmentObject(coordinator)
                case .soul:
                    SoulPane(soulService: coordinator.soulService)
                        .environmentObject(coordinator)
                case .heartbeat:
                    HeartbeatPane(
                        scheduler: coordinator.heartbeatScheduler,
                        rpcClient: coordinator.rpcClient
                    )
                    .environmentObject(coordinator)
                case .about:
                    AboutPane(onShowActivityLog: {
                        selection = .activityLog
                    })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .navigationTitle("Echo Settings")
    }
}

// MARK: - SettingsWindowController

/// Creates and manages the Settings NSWindow.
/// Holds the SettingsCoordinator so it lives as long as the window.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let coordinator: SettingsCoordinator
    /// Called when the user closes Settings. AppDelegate uses it to refocus
    /// the chat window so the app doesn't look like it quit. Echo is an
    /// accessory app (LSUIElement) so the Dock icon never appears, and a
    /// just-closed window leaves no foreground UI behind.
    var onClose: (() -> Void)?

    init(coordinator: SettingsCoordinator) {
        self.coordinator = coordinator
    }

    /// Open Settings, optionally jumping to a specific pane.
    func open(selection: SettingsCategory? = nil) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = SettingsRootView()
            .environmentObject(coordinator)

        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Echo Settings"
        win.minSize = NSSize(width: 640, height: 420)
        win.contentViewController = hosting
        win.delegate = self
        win.center()
        win.setFrameAutosaveName("EchoSettingsWindow")
        window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        onClose?()
    }
}

// MARK: - About pane

private struct AboutPane: View {
    let onShowActivityLog: () -> Void

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
    }
    private var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    EchoLogo()
                        .frame(width: 48, height: 48)
                        .foregroundStyle(Color(nsColor: .controlAccentColor))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Echo")
                            .font(.title2)
                            .fontWeight(.semibold)
                        Text("Version \(appVersion) (\(buildNumber))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                Button("View Activity Log") {
                    onShowActivityLog()
                }
                .accessibilityLabel("View Activity Log")
                .accessibilityHint("Switch to the Activity Log pane")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("About")
    }
}
