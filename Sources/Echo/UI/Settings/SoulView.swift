/// UI/Settings/SoulView.swift
/// Soul.md version history and rollback Settings pane.
///
/// Surfaces:
///   - Header: current version number, timestamp, last_editor badge.
///   - "Open soul.md" button: opens workdir/soul.md in the user's default editor.
///     Any edits reload automatically via FSEvents.
///   - Version history list (newest first): version number, timestamp, agent/user badge, summary.
///   - Detail column: line-diff of selected version vs current, plus "Restore this version" button.
///   - Warning alert when the selected version has different Operating Principles.
///   - "Clear History" button with destructive confirmation.
///
/// Layout: HSplitView-style with NavigationSplitView (list left, detail right),
/// mirroring ActivityLogView's two-column pattern.
///
/// Accessibility: every row and button carries an accessibilityLabel.
/// Dynamic Type: all fonts use system semantic sizes.
/// Reduce-motion: diff presentation uses no animation when reduceMotion is on.
///
/// The rollback path is intentionally unreachable from the agent. It lives only
/// in the user-facing Settings UI and calls SoulService (a Swift actor) directly.
/// The agent has no RPC method that can trigger SoulService.rollback().

import SwiftUI
import AppKit

// MARK: - SoulPane (top-level entry point for SettingsView)

struct SoulPane: View {
    /// Injected by SettingsCoordinator via environment.
    @EnvironmentObject private var coordinator: SettingsCoordinator
    @StateObject private var viewModel: SoulViewModel
    @State private var vmReady = false

    /// Accepts the real SoulService at init time so no throwaway actor is allocated.
    /// The caller (SettingsRootView) passes coordinator.soulService,
    /// which is available because SettingsRootView has the coordinator in its environment.
    init(soulService: SoulService) {
        _viewModel = StateObject(wrappedValue: SoulViewModel(soulService: soulService))
    }

    var body: some View {
        Group {
            if !vmReady {
                ProgressView("Loading soul history…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SoulContent(viewModel: viewModel)
            }
        }
        .task {
            if !vmReady {
                // connectService is idempotent (removes prior observer before re-adding).
                // Calling it here ensures the NotificationCenter subscription is wired
                // even when the view is re-created with the same service instance.
                viewModel.connectService(coordinator.soulService)
                await viewModel.loadVersions()
                vmReady = true
            }
        }
        .navigationTitle("Soul")
    }
}

// MARK: - SoulContent

struct SoulContent: View {
    @ObservedObject var viewModel: SoulViewModel

    // MARK: - Alert state

    /// Controls the principles-changed warning alert.
    @State private var showPrinciplesAlert = false
    /// The version pending rollback (held while alert is visible).
    @State private var pendingRollbackVersion: SoulVersion? = nil

    /// Controls the clear-history confirmation alert.
    @State private var showClearHistoryAlert = false

    var body: some View {
        VStack(spacing: 0) {
            // ── Header ──────────────────────────────────────────────────────
            SoulHeaderBar(viewModel: viewModel, onClearHistory: {
                showClearHistoryAlert = true
            })
            .padding(EdgeInsets(top: 10, leading: 14, bottom: 6, trailing: 14))

            Divider()

            // ── Body: list + detail ─────────────────────────────────────────
            if viewModel.isLoading && viewModel.versions.isEmpty {
                ProgressView("Loading history…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = viewModel.errorMessage {
                Text(err)
                    .foregroundStyle(.red)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.versions.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("No soul.md history yet.")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text("History is created whenever soul.md is edited by the agent or by you externally.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    // Left: version list
                    SoulVersionList(viewModel: viewModel)
                        .frame(minWidth: 200, idealWidth: 240, maxWidth: 300)

                    // Right: detail / diff
                    SoulDetailPane(
                        viewModel: viewModel,
                        onRestoreTapped: { version in
                            if viewModel.principlesChanged {
                                pendingRollbackVersion = version
                                showPrinciplesAlert = true
                            } else {
                                Task { await viewModel.rollback(to: version) }
                            }
                        }
                    )
                    .frame(maxWidth: .infinity)
                }
            }
        }
        // Operating Principles warning alert (safety-critical)
        .alert("This version changes Operating Principles", isPresented: $showPrinciplesAlert,
               presenting: pendingRollbackVersion) { version in
            Button("Cancel", role: .cancel) {
                pendingRollbackVersion = nil
            }
            Button("Restore Anyway", role: .destructive) {
                let v = version
                pendingRollbackVersion = nil
                Task { await viewModel.rollback(to: v) }
            }
        } message: { version in
            // Non-blocking: history is preserved (this creates a new forward version).
            Text("""
                Version \(version.version) has different Operating Principles than the current soul.md.

                Restoring it will change your agent's core safety rules. A new version will be created - your history is preserved and the change is reversible.

                Are you sure you want to continue?
                """)
        }
        // Clear history destructive confirmation
        .alert("Clear Soul History?", isPresented: $showClearHistoryAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Clear History", role: .destructive) {
                Task { await viewModel.clearHistory() }
            }
        } message: {
            Text("All versioned soul.md history files will be permanently deleted. Your current soul.md is not affected. This cannot be undone.")
        }
    }
}

// MARK: - SoulHeaderBar

private struct SoulHeaderBar: View {
    @ObservedObject var viewModel: SoulViewModel
    let onClearHistory: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            // Icon
            Image(systemName: "doc.text.fill")
                .font(.system(size: 22))
                .foregroundStyle(Color(nsColor: .controlAccentColor))
                .accessibilityHidden(true)

            // Current version metadata
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    if let v = viewModel.currentVersion {
                        Text("Current: v\(v)")
                            .font(.headline)
                            .accessibilityLabel("Current soul version \(v)")
                    } else {
                        Text("soul.md")
                            .font(.headline)
                    }
                    if let editor = viewModel.currentEditor {
                        EditorBadge(editor: editor)
                    }
                }
                if let ts = viewModel.currentTimestamp {
                    Text(formattedTimestamp(ts))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Last edited \(formattedTimestamp(ts))")
                }
            }

            Spacer()

            // Open in editor button
            Button {
                NSWorkspace.shared.open(EchoAppPaths.soulMDURL)
            } label: {
                Label("Open soul.md", systemImage: "arrow.up.right.square")
                    .labelStyle(.titleAndIcon)
                    .font(.callout)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Open soul.md in your default text editor")
            .accessibilityHint("Opens workdir/soul.md for manual editing. Changes reload automatically.")

            // Refresh button
            Button {
                Task { await viewModel.loadVersions() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(viewModel.isLoading)
            .accessibilityLabel("Refresh soul version history")

            Button("Clear History", role: .destructive) {
                onClearHistory()
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.red)
            .disabled(viewModel.isLoading || viewModel.versions.isEmpty)
            .accessibilityLabel("Clear all soul history versions")
            .accessibilityHint("Permanently deletes all versioned soul.md history files. Your current soul.md is preserved.")
        }
    }

    private func formattedTimestamp(_ iso: String) -> String {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let parser2 = ISO8601DateFormatter()  // without fractional seconds
        let date = parser.date(from: iso) ?? parser2.date(from: iso)
        guard let date else { return iso }
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        return fmt.string(from: date)
    }
}

// MARK: - SoulVersionList

private struct SoulVersionList: View {
    @ObservedObject var viewModel: SoulViewModel

    var body: some View {
        List(viewModel.versions, selection: bindingForSelection()) { version in
            SoulVersionRow(version: version)
                .tag(version.id)
                .accessibilityLabel(accessibilityLabel(for: version))
        }
        .listStyle(.sidebar)
    }

    private func bindingForSelection() -> Binding<Int?> {
        Binding(
            get: { viewModel.selectedVersion?.id },
            set: { newId in
                guard let newId else {
                    viewModel.selectedVersion = nil
                    return
                }
                guard let version = viewModel.versions.first(where: { $0.id == newId }) else { return }
                // Don't re-select the same version.
                guard viewModel.selectedVersion?.id != newId else { return }
                Task { await viewModel.selectVersion(version) }
            }
        )
    }

    private func accessibilityLabel(for version: SoulVersion) -> String {
        var parts = ["Version \(version.version)", version.lastEditor == "agent" ? "agent edit" : "user edit"]
        if let s = version.summary { parts.append(s) }
        return parts.joined(separator: ", ")
    }
}

// MARK: - SoulVersionRow

private struct SoulVersionRow: View {
    let version: SoulVersion

    private let isoParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoParser2 = ISO8601DateFormatter()
    private let displayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, HH:mm"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("v\(version.version)")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                    .monospacedDigit()
                EditorBadge(editor: version.lastEditor)
                Spacer()
            }
            Text(formattedTimestamp(version.timestamp))
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let summary = version.summary, !summary.isEmpty {
                Text(summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }

    private func formattedTimestamp(_ iso: String) -> String {
        let date = isoParser.date(from: iso) ?? isoParser2.date(from: iso)
        return date.map { displayFormatter.string(from: $0) } ?? iso
    }
}

// MARK: - SoulDetailPane

private struct SoulDetailPane: View {
    @ObservedObject var viewModel: SoulViewModel
    let onRestoreTapped: (SoulVersion) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let selected = viewModel.selectedVersion {
                // Detail header
                HStack {
                    Text("Version \(selected.version)")
                        .font(.headline)
                    EditorBadge(editor: selected.lastEditor)
                    if let summary = selected.summary {
                        Text("- \(summary)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(EdgeInsets(top: 10, leading: 14, bottom: 6, trailing: 14))

                Divider()

                // Diff area
                if viewModel.isFetchingDiff {
                    ProgressView("Loading diff…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if viewModel.diffUnavailable {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 24))
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text("Diff preview unavailable")
                            .font(.headline)
                        Text("The brain does not yet support fetching historical version content. Restoring will show a safety warning.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if viewModel.diffLines.isEmpty {
                    Text("No changes - this version is identical to the current soul.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    SoulDiffView(diffLines: viewModel.diffLines)
                }

                Divider()

                // Restore footer
                HStack {
                    // Principles-changed warning note (inline)
                    if viewModel.principlesChanged {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                                .accessibilityHidden(true)
                            Text("This version has different Operating Principles.")
                                .font(.caption)
                                .foregroundStyle(.red)
                                .fontWeight(.semibold)
                        }
                        .accessibilityLabel("Warning: this version has different Operating Principles. Restoring changes your agent's core safety rules.")
                        .padding(.leading, 14)
                    }

                    Spacer()

                    Text("Creates a new version - history is preserved.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button("Restore this version") {
                        onRestoreTapped(selected)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(viewModel.principlesChanged ? .red : Color(nsColor: .controlAccentColor))
                    .disabled(viewModel.isLoading)
                    .accessibilityLabel("Restore version \(selected.version)")
                    .accessibilityHint(viewModel.principlesChanged
                        ? "Warning: restoring will change Operating Principles. A confirmation is required."
                        : "Creates a new forward version from this historical copy.")
                }
                .padding(EdgeInsets(top: 8, leading: 10, bottom: 10, trailing: 14))

            } else {
                // Empty state (no selection)
                VStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("Select a version to view its diff and restore options.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 260)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// MARK: - SoulDiffView

private struct SoulDiffView: View {
    let diffLines: [DiffLine]
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(diffLines) { line in
                    SoulDiffLineView(line: line, reduceTransparency: reduceTransparency)
                }
            }
            .padding(EdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 2))
        }
    }
}

private struct SoulDiffLineView: View {
    let line: DiffLine
    let reduceTransparency: Bool

    private var backgroundColor: Color {
        switch line.kind {
        case .same:    return .clear
        case .added:   return reduceTransparency ? Color.green.opacity(0.25) : Color.green.opacity(0.12)
        case .removed: return reduceTransparency ? Color.red.opacity(0.25) : Color.red.opacity(0.10)
        }
    }

    private var prefix: String {
        switch line.kind {
        case .same:    return " "
        case .added:   return "+"
        case .removed: return "-"
        }
    }

    private var prefixColor: Color {
        switch line.kind {
        case .same:    return .secondary
        case .added:   return .green
        case .removed: return .red
        }
    }

    private var accessibilityKind: String {
        switch line.kind {
        case .same:    return "unchanged"
        case .added:   return "added (new in this version)"
        case .removed: return "removed (no longer present)"
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            Text(prefix)
                .font(.caption.monospaced())
                .foregroundStyle(prefixColor)
                .frame(width: 14, alignment: .center)
                .accessibilityHidden(true)
            Text(line.text)
                .font(.caption.monospaced())
                .foregroundStyle(line.kind == .same ? Color.primary : prefixColor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .padding(EdgeInsets(top: 1, leading: 4, bottom: 1, trailing: 4))
        .background(backgroundColor)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(accessibilityKind): \(line.text)")
    }
}

// MARK: - EditorBadge

/// Small pill badge: "agent" (blue) or "user" (gray).
struct EditorBadge: View {
    let editor: String

    private var color: Color {
        editor == "agent" ? Color(nsColor: .controlAccentColor) : Color(nsColor: .secondaryLabelColor)
    }

    var body: some View {
        Text(editor)
            .font(.caption2)
            .fontWeight(.medium)
            .foregroundStyle(color)
            .padding(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
            .background(color.opacity(0.12), in: Capsule())
            .accessibilityLabel(editor == "agent" ? "edited by agent" : "edited by user")
    }
}
