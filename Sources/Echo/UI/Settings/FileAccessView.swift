/// UI/Settings/FileAccessView.swift
/// Settings → File Access pane.
///
/// Lets the user widen the default file-tool allowlist (`$HOME` + Echo workdir)
/// by adding extra absolute paths the agent's `files.read` / `files.list` /
/// `files.edit` / `files.write` tools can touch.
///
/// Persists to `settings.json` as the array `files_allowed_paths`, which is
/// the same key `FileAccessConfig` reads at process start. Edits made here
/// take effect on the NEXT launch of Echo - the in-process cache in
/// `FileAccessConfig` is intentionally per-process so the agent cannot
/// silently widen its own zone mid-session.
///
/// UX:
/// - Reorderable list of paths with delete button per row
/// - "Add path…" opens NSOpenPanel restricted to directories
/// - "Add manually…" lets users paste an absolute path (validated)
/// - Inline reminder: relaunch required for changes to take effect
/// - Hard reminders: system zones and secret paths are NEVER unlocked,
///     even if the user adds them here (the safety floor in
///     `PathAllowlist` / `FileReadTool.isSecretPath` runs first)
///
/// Risk class: write to settings.json only - does not call any tool.

import SwiftUI
import AppKit

// MARK: - ViewModel

@MainActor
final class FileAccessViewModel: ObservableObject {

    @Published var paths: [String] = []
    @Published var addError: String? = nil
    /// Indicates a save just happened; the view shows a green checkmark
    /// briefly so the user knows the JSON write succeeded.
    @Published var saveAcknowledged: Bool = false

    private let settingsURL: URL

    init(settingsURL: URL = EchoAppPaths.settingsURL) {
        self.settingsURL = settingsURL
        load()
    }

    // MARK: - Load / save

    func load() {
        guard let data = try? Data(contentsOf: settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            paths = []
            return
        }
        if let raw = json["files_allowed_paths"] as? [String] {
            paths = raw
        } else if let raw = json["files_allowed_paths"] as? [Any] {
            // Tolerant load: drop non-string entries quietly.
            paths = raw.compactMap { $0 as? String }
        } else {
            paths = []
        }
    }

    private func persist() {
        var settings: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            settings = existing
        }
        if paths.isEmpty {
            settings.removeValue(forKey: "files_allowed_paths")
        } else {
            settings["files_allowed_paths"] = paths
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
        else { return }
        do {
            try data.write(to: settingsURL, options: .atomic)
            saveAcknowledged = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self?.saveAcknowledged = false
            }
        } catch {
            addError = "Could not save settings.json: \(error.localizedDescription)"
        }
    }

    // MARK: - Mutations

    /// Add a path. Returns true on success, sets addError otherwise.
    @discardableResult
    func add(_ raw: String) -> Bool {
        addError = nil
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            addError = "Path is empty."
            return false
        }
        // Tilde-expand for convenience so users can paste "~/Documents" and
        // we resolve to the canonical absolute form before storing.
        let expanded = NSString(string: trimmed).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            addError = "Use an absolute path (start with /)."
            return false
        }
        if expanded == "/" {
            addError = "Refusing to whitelist the entire filesystem root."
            return false
        }
        if paths.contains(expanded) {
            addError = "Already in the list."
            return false
        }
        paths.append(expanded)
        persist()
        return true
    }

    func remove(_ path: String) {
        paths.removeAll { $0 == path }
        persist()
    }

    func remove(at offsets: IndexSet) {
        paths.remove(atOffsets: offsets)
        persist()
    }
}

// MARK: - Pane

struct FileAccessPane: View {

    @StateObject private var viewModel = FileAccessViewModel()
    @State private var draft: String = ""

    var body: some View {
        Form {
            // ── Intro ───────────────────────────────────────────────────
            Section {
                Text("Add directories outside your home folder that Echo's file tools (`files.read`, `files.list`, `files.edit`, `files.write`) are allowed to touch. Paths are matched as prefixes after symlink resolution.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text("Changes take effect the next time you launch Echo.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("File Access")
            }

            // ── Always-allowed (read-only display) ──────────────────────
            Section {
                LabeledContent("Home directory") {
                    Text(NSHomeDirectory())
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                LabeledContent("Echo workdir") {
                    Text(EchoAppPaths.workdirPath)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } header: {
                Text("Always Allowed")
            } footer: {
                Text("These two zones are built-in and cannot be removed.")
            }

            // ── Extra paths (editable) ──────────────────────────────────
            Section {
                if viewModel.paths.isEmpty {
                    Text("No extra paths configured.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(viewModel.paths, id: \.self) { path in
                        HStack(spacing: 8) {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text(path)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Spacer()
                            Button(role: .destructive) {
                                viewModel.remove(path)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.plain)
                            .help("Remove \(path)")
                            .accessibilityLabel("Remove \(path)")
                        }
                    }
                }

                // Add row
                HStack(spacing: 8) {
                    TextField("/absolute/path  or  ~/Folder", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .onSubmit { commitDraft() }
                        .accessibilityLabel("New allowed path")
                    Button("Choose…") { chooseFolder() }
                        .accessibilityHint("Open a directory picker and add the selected folder")
                    Button("Add") { commitDraft() }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut(.defaultAction)
                }

                if let err = viewModel.addError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityLabel("Error: \(err)")
                }
                if viewModel.saveAcknowledged {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityHidden(true)
                        Text("Saved to settings.json. Relaunch Echo to apply.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Saved to settings.json. Relaunch Echo to apply changes.")
                }
            } header: {
                Text("Extra Allowed Paths")
            } footer: {
                Text("System zones (/System, /usr, /etc, /var, …) and the secret-path blocklist (~/.ssh, ~/.aws, ~/Library/Keychains, .env, .pem, .key, etc.) are never unlocked, even if you add them here.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("File Access")
    }

    // MARK: - Actions

    private func commitDraft() {
        let ok = viewModel.add(draft)
        if ok { draft = "" }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.title = "Allow Echo to access this folder"
        panel.prompt = "Allow"
        // The picker itself doesn't grant any TCC permission; it just lets
        // the user pick a path. The chosen path is appended to the allowlist
        // and the file tools enforce it at runtime.
        if panel.runModal() == .OK, let url = panel.url {
            viewModel.add(url.path)
        }
    }
}
