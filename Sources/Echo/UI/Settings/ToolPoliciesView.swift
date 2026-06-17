/// UI/Settings/ToolPoliciesView.swift
/// Tool Policies settings pane.
///
/// Displays a table of all configurable tools with their current policy
/// (Allow / Confirm / Block) as a picker. Persists changes through
/// ActionGate.setPolicy.
///
/// A "Reset to Defaults" button clears persisted overrides.
/// A footnote explains that destructive command patterns (AlwaysBlock) are
/// rule-based and do not appear here.
///
/// HIG: Form + Section + Picker(.segmented). System colors only.
/// Accessibility: every Picker carries an accessibilityLabel combining
/// the tool name and its current policy.

import SwiftUI

// MARK: - Tool metadata

/// Static metadata for each configurable tool.
struct ToolMeta: Identifiable {
    let id: String        // RPC method name, also the ActionGate key
    let displayName: String
    let description: String
    let defaultPolicy: ToolPolicy
}

extension ToolMeta {
    /// All configurable tools. AlwaysBlock tools are excluded (they are rule-based,
    /// not user-configurable).
    static let all: [ToolMeta] = [
        // Read-only
        ToolMeta(id: "screen.capture",
                 displayName: "Screen Capture",
                 description: "Take a screenshot of the user's display.",
                 defaultPolicy: .allow),
        ToolMeta(id: "files.read",
                 displayName: "Read File",
                 description: "Read the contents of a file.",
                 defaultPolicy: .allow),
        ToolMeta(id: "files.list",
                 displayName: "List Directory",
                 description: "List files in a directory.",
                 defaultPolicy: .allow),
        ToolMeta(id: "screen.get_ax_tree",
                 displayName: "Read Accessibility Tree",
                 description: "Read the accessibility element tree of a running app.",
                 defaultPolicy: .allow),
        ToolMeta(id: "screen.analyze",
                 displayName: "Analyze Screen",
                 description: "Capture the screen and read accessibility data for an app.",
                 defaultPolicy: .allow),
        // Write / exec
        ToolMeta(id: "files.write",
                 displayName: "Write File",
                 description: "Write or overwrite a file. Paths outside the working directory require confirmation.",
                 defaultPolicy: .confirm),
        ToolMeta(id: "files.edit",
                 displayName: "Edit File",
                 description: "Apply structured edits to an existing file with automatic backup.",
                 defaultPolicy: .confirm),
        ToolMeta(id: "exec.terminal",
                 displayName: "Run Terminal Command",
                 description: "Execute a shell command. Always confirms. Destructive patterns may be blocked automatically.",
                 defaultPolicy: .confirm),
        ToolMeta(id: "exec.js",
                 displayName: "Run JavaScript",
                 description: "Execute JavaScript in a sandboxed Node.js process. Network access always confirms separately.",
                 defaultPolicy: .confirm),
        ToolMeta(id: "input.execute_macro",
                 displayName: "Execute UI Macro",
                 description: "Perform a sequence of UI interactions (clicks, typing) in a specified app.",
                 defaultPolicy: .confirm),
        // UI tools
        ToolMeta(id: "ui.notification",
                 displayName: "Send Notification",
                 description: "Post a macOS notification to the user.",
                 defaultPolicy: .allow),
        ToolMeta(id: "ui.set_clipboard",
                 displayName: "Set Clipboard",
                 description: "Write text to the system clipboard.",
                 defaultPolicy: .allow),
        ToolMeta(id: "ui.get_clipboard",
                 displayName: "Read Clipboard",
                 description: "Read the current clipboard content. The clipboard may contain passwords or sensitive data.",
                 defaultPolicy: .confirm),
    ]
}

// MARK: - ToolPoliciesViewModel

@MainActor
final class ToolPoliciesViewModel: ObservableObject {
    @Published var rows: [PolicyRow] = []
    @Published var isLoading = true
    @Published var errorMessage: String? = nil

    struct PolicyRow: Identifiable {
        let meta: ToolMeta
        var policy: ToolPolicy

        var id: String { meta.id }
    }

    private let actionGate: ActionGate

    init(actionGate: ActionGate) {
        self.actionGate = actionGate
    }

    func load() async {
        isLoading = true
        errorMessage = nil
        var loaded: [PolicyRow] = []
        for meta in ToolMeta.all {
            let current = await actionGate.policy(for: meta.id)
            loaded.append(PolicyRow(meta: meta, policy: current))
        }
        rows = loaded
        isLoading = false
    }

    func setPolicy(_ policy: ToolPolicy, for toolId: String) async {
        await actionGate.setPolicy(tool: toolId, policy: policy)
        if let idx = rows.firstIndex(where: { $0.id == toolId }) {
            rows[idx].policy = policy
        }
    }

    func resetToDefaults() async {
        for meta in ToolMeta.all {
            await actionGate.setPolicy(tool: meta.id, policy: meta.defaultPolicy)
        }
        await load()
    }
}

// MARK: - ToolPoliciesPane

struct ToolPoliciesPane: View {
    @EnvironmentObject private var coordinator: SettingsCoordinator
    @StateObject private var viewModel: ToolPoliciesViewModel = {
        // Placeholder - real init happens in onAppear via coordinator.
        // We replace this in body after the coordinator is available.
        // Using a trick: the real init requires coordinator, so we use
        // a task-based load pattern.
        ToolPoliciesViewModel(actionGate: ActionGate())
    }()
    @State private var vmReady = false

    var body: some View {
        Group {
            if !vmReady {
                ProgressView("Loading policies…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ToolPoliciesContent(viewModel: viewModel)
            }
        }
        .task {
            if !vmReady {
                // Can't easily inject coordinator into @StateObject init - use onAppear pattern.
                // We load from the coordinator's actionGate directly.
                await _loadPolicies()
                vmReady = true
            }
        }
        .navigationTitle("Tool Policies")
    }

    private func _loadPolicies() async {
        let gate = coordinator.actionGate
        var loaded: [ToolPoliciesViewModel.PolicyRow] = []
        for meta in ToolMeta.all {
            let current = await gate.policy(for: meta.id)
            loaded.append(.init(meta: meta, policy: current))
        }
        await MainActor.run {
            viewModel.rows = loaded
            viewModel.isLoading = false
        }
    }
}

// MARK: - ToolPoliciesContent (split for testability)

struct ToolPoliciesContent: View {
    @ObservedObject var viewModel: ToolPoliciesViewModel
    @EnvironmentObject private var coordinator: SettingsCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    ForEach(viewModel.rows) { row in
                        ToolPolicyRow(row: row) { newPolicy in
                            Task {
                                await coordinator.actionGate.setPolicy(tool: row.id, policy: newPolicy)
                                if let idx = viewModel.rows.firstIndex(where: { $0.id == row.id }) {
                                    viewModel.rows[idx].policy = newPolicy
                                }
                            }
                        }
                    }
                }

                Section {
                    Text("Destructive command patterns (such as disk formatting and recursive deletion) are always blocked automatically regardless of the policy set above. See documentation for details.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Note about always-blocked destructive patterns")
                } header: {
                    Text("Note")
                }
            }
            .formStyle(.grouped)

            // Reset button in a footer row outside the form scroll area.
            Divider()
            HStack {
                Spacer()
                Button("Reset to Defaults") {
                    Task {
                        for meta in ToolMeta.all {
                            await coordinator.actionGate.setPolicy(tool: meta.id, policy: meta.defaultPolicy)
                        }
                        // Reload displayed rows.
                        var loaded: [ToolPoliciesViewModel.PolicyRow] = []
                        for meta in ToolMeta.all {
                            let current = await coordinator.actionGate.policy(for: meta.id)
                            loaded.append(.init(meta: meta, policy: current))
                        }
                        viewModel.rows = loaded
                    }
                }
                .accessibilityLabel("Reset all tool policies to defaults")
                .accessibilityHint("Clears all customized policies and reverts to the built-in defaults")
                .padding()
            }
        }
    }
}

// MARK: - ToolPolicyRow

private struct ToolPolicyRow: View {
    let row: ToolPoliciesViewModel.PolicyRow
    let onChange: (ToolPolicy) -> Void

    @State private var localPolicy: ToolPolicy

    init(row: ToolPoliciesViewModel.PolicyRow, onChange: @escaping (ToolPolicy) -> Void) {
        self.row = row
        self.onChange = onChange
        _localPolicy = State(initialValue: row.policy)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.meta.displayName)
                        .font(.body)
                    Text(row.meta.id)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }

                Spacer()

                Picker("Policy for \(row.meta.displayName)", selection: $localPolicy) {
                    Text("Allow").tag(ToolPolicy.allow)
                    Text("Confirm").tag(ToolPolicy.confirm)
                    Text("Block").tag(ToolPolicy.block)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityLabel("Policy for \(row.meta.displayName): \(localPolicy.rawValue)")
                .onChange(of: localPolicy) { _, newPolicy in
                    onChange(newPolicy)
                }
            }

            Text(row.meta.description)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .onChange(of: row.policy) { _, newPolicy in
            // Sync from external changes (e.g., reset to defaults).
            localPolicy = newPolicy
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.meta.displayName): \(localPolicy.rawValue). \(row.meta.description)")
    }
}
