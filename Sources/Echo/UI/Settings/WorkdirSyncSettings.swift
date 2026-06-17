/// UI/Settings/WorkdirSyncSettings.swift
/// Workdir Semantic Index Settings pane.
///
/// Sections (top to bottom):
///  1. Workdir - path display + "Change..." (NSOpenPanel, directory mode,
///                     security-scoped bookmark stored under EchoAppPaths.workdirBookmarkKey).
///  2. Index Status - indexed file count, total size, last sync timestamp,
///                     "Reload" button; graceful degrade on -32601.
///  3. File-Size Cap - Slider 0.1-10 MB (default 1 MB), 0.1 step.
///  4. .echoignore - path display, "Open in Editor" or "Create with defaults".
///  5. Re-index - button with confirmation alert -> sync_workdir_batch(null).
///  6. How It Works - collapsible explainer.
///
/// RPCs:
///   get_workdir_status()             -> {indexed_files, total_size_mb, last_sync_at, workdir_index_available}
///   sync_workdir_batch(paths: null)  -> {indexed, skipped, failed, embed_calls_used}
///   set_workdir_sync_policy({file_size_cap_mb}) -> {ok}
///
/// All RPCs gracefully degrade on -32601 (method not found).
///
/// macOS HIG: Form + grouped style, SF Symbols, system colors.
/// Accessibility: every interactive element carries .accessibilityLabel + .accessibilityHint.

import SwiftUI
import AppKit

// MARK: - Private RPC Codable schemas
// Defined here (not RPCSchema.swift) because these RPCs are being built in
// parallel by the python-brain agent. Once their wire format is frozen, the
// structs can be moved to RPCSchema.swift for sharing.

private struct GetWorkdirStatusParams: Codable {}

private struct GetWorkdirStatusResult: Codable {
    /// Number of fully indexed files in workdir.db.
    let indexed_files: Int
    /// Total on-disk size of all indexed file content, in MB.
    let total_size_mb: Double
    /// ISO-8601 timestamp of the last completed sync, or nil if never synced.
    let last_sync_at: String?
    /// False when the brain's WorkdirIndex module is not yet loaded.
    /// Swift shows a "coming soon" banner when this is false.
    let workdir_index_available: Bool
}

private struct SyncWorkdirBatchParams: Codable {
    /// Null = full re-index. Non-null = sync only the listed paths.
    let paths: [String]?
}

private struct SyncWorkdirBatchResult: Codable {
    let indexed: Int
    let skipped: Int
    let failed: [String]
    let embed_calls_used: Int
}

private struct SetWorkdirSyncPolicyParams: Codable {
    let file_size_cap_mb: Double
}

private struct SetWorkdirSyncPolicyResult: Codable {
    let ok: Bool
}

// MARK: - WorkdirSyncViewModel

@MainActor
final class WorkdirSyncViewModel: ObservableObject {

    // MARK: - Current state

    /// The user-chosen project directory to index (separate from Echo's own workdir).
    @Published var workdirPath: URL?
    /// Max file size to index automatically (MB). Default 1 MB per plan §6 Q5.
    @Published var fileSizeCapMB: Double = 1.0
    /// Total number of files currently indexed in workdir.db.
    @Published var indexedFileCount: Int = 0
    /// Total on-disk content size of indexed files (MB).
    @Published var totalIndexedSizeMB: Double = 0.0
    /// Human-readable last-sync timestamp (ISO-8601 from brain, formatted for display).
    @Published var lastSyncAt: String? = nil
    /// The .echoignore file at <chosen workdir>/.echoignore.
    @Published var echoignorePath: URL?
    /// Whether the .echoignore file currently exists on disk.
    @Published var echoignoreExists: Bool = false

    // MARK: - UI flags

    @Published var isLoadingStatus: Bool = false
    @Published var isReindexing: Bool = false
    @Published var reindexResult: String? = nil
    @Published var statusError: String? = nil
    /// False when the brain doesn't yet expose WorkdirIndex RPCs (-32601).
    @Published var workdirIndexAvailable: Bool = true

    /// Controls the confirmation alert for "Re-index entire workdir".
    @Published var showReindexConfirmation: Bool = false

    // MARK: - Dependencies

    private let rpcClient: RPCClient?

    // MARK: - UserDefaults key for bookmark persistence

    private static let bookmarkDefaultsKey = EchoAppPaths.workdirBookmarkKey

    // MARK: - Init

    init(rpcClient: RPCClient? = nil) {
        self.rpcClient = rpcClient
        restoreWorkdir()
    }

    // MARK: - Workdir persistence (security-scoped bookmark)

    private func restoreWorkdir() {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkDefaultsKey) else { return }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else { return }
        if url.startAccessingSecurityScopedResource() {
            workdirPath = url
            updateEchoignorePath()
            // Refresh bookmark if stale.
            if stale { persistWorkdirBookmark(url) }
        }
    }

    private func persistWorkdirBookmark(_ url: URL) {
        guard let data = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) else { return }
        UserDefaults.standard.set(data, forKey: Self.bookmarkDefaultsKey)
    }

    private func updateEchoignorePath() {
        guard let base = workdirPath else {
            echoignorePath = nil
            echoignoreExists = false
            return
        }
        let candidate = base.appendingPathComponent(".echoignore")
        echoignorePath = candidate
        echoignoreExists = FileManager.default.fileExists(atPath: candidate.path)
    }

    // MARK: - Pick workdir

    func pickWorkdir() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = "Choose Project Directory to Index"
        panel.message = "Echo will watch this directory for file changes and index it for semantic search."
        panel.prompt = "Choose"
        panel.canCreateDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard url.startAccessingSecurityScopedResource() else { return }
        workdirPath = url
        persistWorkdirBookmark(url)
        updateEchoignorePath()
        // Reload status from the brain so the index count reflects the new dir.
        loadStatus()
    }

    // MARK: - Load index status

    func loadStatus() {
        guard let client = rpcClient else {
            workdirIndexAvailable = false
            return
        }
        isLoadingStatus = true
        statusError = nil
        Task {
            do {
                let result: GetWorkdirStatusResult = try await client.call(
                    "get_workdir_status", params: GetWorkdirStatusParams())
                self.indexedFileCount = result.indexed_files
                self.totalIndexedSizeMB = result.total_size_mb
                self.lastSyncAt = result.last_sync_at.map { Self.relativeTime(from: $0) }
                self.workdirIndexAvailable = result.workdir_index_available
            } catch let error as RPCClientError {
                if case .remoteError(-32601, _) = error {
                    self.workdirIndexAvailable = false
                } else {
                    self.statusError = "Could not load index status."
                }
            } catch {
                self.statusError = "Could not load index status."
            }
            self.isLoadingStatus = false
        }
    }

    // MARK: - .echoignore actions

    func openEchoignoreInEditor() {
        guard let path = echoignorePath else { return }
        NSWorkspace.shared.open(path)
    }

    func createDefaultEchoignore() {
        guard let path = echoignorePath else { return }
        // Try the brain RPC first; fall back to direct FileManager write.
        if let client = rpcClient {
            Task {
                do {
                    // Brain RPC create_default_echoignore - graceful degrade if missing.
                    struct CreateEchoignoreParams: Codable { let workdir: String }
                    struct CreateEchoignoreResult: Codable { let ok: Bool }
                    let _: CreateEchoignoreResult = try await client.call(
                        "create_default_echoignore",
                        params: CreateEchoignoreParams(workdir: self.workdirPath?.path ?? ""))
                    self.echoignoreExists = FileManager.default.fileExists(atPath: path.path)
                    return
                } catch let error as RPCClientError {
                    if case .remoteError(-32601, _) = error {
                        // RPC not yet available - fall through to local write below.
                    } else {
                        EchoLogger.app.warning("create_default_echoignore RPC failed: \(error.localizedDescription)")
                    }
                } catch {}
                // Local fallback write.
                self.writeDefaultEchoignoreLocally(to: path)
            }
        } else {
            writeDefaultEchoignoreLocally(to: path)
        }
    }

    private func writeDefaultEchoignoreLocally(to url: URL) {
        let template = Self.defaultEchoignoreTemplate
        do {
            try template.write(to: url, atomically: true, encoding: .utf8)
            echoignoreExists = true
        } catch {
            EchoLogger.app.error("Failed to write default .echoignore: \(error.localizedDescription)")
        }
    }

    private static let defaultEchoignoreTemplate = """
    # .echoignore - Echo-specific file index rules
    # Syntax is identical to .gitignore (gitignore wildcards apply).
    # Rules here layer on top of Echo's built-in defaults and any .gitignore.
    # Use ! to re-include files that a broader rule excludes.
    #
    # Built-in defaults already exclude:
    #   .git/  node_modules/  .venv/  .build/  dist/  target/  Pods/
    #   .DS_Store  *.lock  *.pyc  *.env  *credentials*
    #
    # Examples:
    #   *.log            # ignore all log files
    #   !important.log   # but keep this one
    #   private/         # ignore a directory
    #   !private/public/ # but not this subdirectory
    """

    // MARK: - File-size cap

    func setFileSizeCap(_ mb: Double) {
        fileSizeCapMB = mb
        guard let client = rpcClient else { return }
        Task {
            do {
                let _: SetWorkdirSyncPolicyResult = try await client.call(
                    "set_workdir_sync_policy",
                    params: SetWorkdirSyncPolicyParams(file_size_cap_mb: mb))
            } catch let error as RPCClientError {
                if case .remoteError(-32601, _) = error { return }
                EchoLogger.app.warning("set_workdir_sync_policy failed: \(error.localizedDescription)")
            } catch {}
        }
    }

    // MARK: - Re-index

    func triggerReindex() {
        guard let client = rpcClient else {
            reindexResult = "Brain is not connected. Cannot re-index."
            return
        }
        isReindexing = true
        reindexResult = nil
        Task {
            do {
                // paths=null signals a full workdir re-index to the brain.
                let result: SyncWorkdirBatchResult = try await client.call(
                    "sync_workdir_batch",
                    params: SyncWorkdirBatchParams(paths: nil))
                self.isReindexing = false
                self.reindexResult = "Done: \(result.indexed) indexed, \(result.skipped) skipped, \(result.embed_calls_used) embed calls."
                if !result.failed.isEmpty {
                    self.reindexResult = (self.reindexResult ?? "") + " \(result.failed.count) file(s) failed."
                }
                // Refresh status row after a successful index.
                self.loadStatus()
            } catch let error as RPCClientError {
                self.isReindexing = false
                if case .remoteError(-32601, _) = error {
                    self.reindexResult = "Re-index not yet available — coming in the next brain update."
                    return
                }
                self.reindexResult = "Re-index failed: \(error.localizedDescription)"
            } catch {
                self.isReindexing = false
                self.reindexResult = "Re-index failed."
            }
        }
    }

    // MARK: - Helpers

    /// Convert an ISO-8601 timestamp into a friendly relative string.
    private static func relativeTime(from iso: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: iso)
            ?? ISO8601DateFormatter().date(from: iso) else { return iso }
        let rel = RelativeDateTimeFormatter()
        rel.unitsStyle = .full
        return rel.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - WorkdirSyncPane

struct WorkdirSyncPane: View {
    @StateObject private var viewModel: WorkdirSyncViewModel

    init(rpcClient: RPCClient? = nil) {
        _viewModel = StateObject(wrappedValue: WorkdirSyncViewModel(rpcClient: rpcClient))
    }

    var body: some View {
        Form {

            // ── 1. Workdir ───────────────────────────────────────────────────
            WorkdirPathSection(viewModel: viewModel)

            // ── 2. Index Status ──────────────────────────────────────────────
            IndexStatusSection(viewModel: viewModel)

            // ── 3. File-Size Cap ─────────────────────────────────────────────
            FileSizeCapSection(viewModel: viewModel)

            // ── 4. .echoignore ───────────────────────────────────────────────
            EchoignoreSection(viewModel: viewModel)

            // ── 5. Re-index ──────────────────────────────────────────────────
            ReindexSection(viewModel: viewModel)

            // ── 6. How It Works ──────────────────────────────────────────────
            HowItWorksSection()
        }
        .formStyle(.grouped)
        .navigationTitle("Workdir Index")
        .task { viewModel.loadStatus() }
        .alert("Re-index Entire Workdir?", isPresented: $viewModel.showReindexConfirmation) {
            Button("Re-index", role: .destructive) {
                viewModel.triggerReindex()
            }
            .accessibilityLabel("Confirm re-index entire workdir")
            Button("Cancel", role: .cancel) {}
                .accessibilityLabel("Cancel re-index")
        } message: {
            Text("This will scan all eligible files, generate L0/L1 summaries, and embed them. A cost estimate will appear before any LLM calls are made.")
        }
    }
}

// MARK: - Section 1: Workdir Path

private struct WorkdirPathSection: View {
    @ObservedObject var viewModel: WorkdirSyncViewModel

    var body: some View {
        Section {
            if let url = viewModel.workdirPath {
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(Color(nsColor: .controlAccentColor))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent)
                            .font(.body)
                            .lineLimit(1)
                        Text(url.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button("Change\u{2026}") {
                        viewModel.pickWorkdir()
                    }
                    .accessibilityLabel("Change the indexed project directory")
                    .accessibilityHint("Opens a folder picker to choose the directory Echo watches for changes and indexes for semantic search.")
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Indexed directory: \(url.path). Tap Change to pick a different folder.")
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "folder.badge.questionmark")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("No directory chosen")
                            .font(.headline)
                        Text("Choose a project directory and Echo will index it for semantic search.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button("Choose\u{2026}") {
                        viewModel.pickWorkdir()
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Choose a project directory to index")
                    .accessibilityHint("Opens a folder picker. Echo will watch the chosen directory for changes and index files for semantic search.")
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("No directory chosen. Tap Choose to pick a project folder to index.")
            }
        } header: {
            Text("Project Directory")
        } footer: {
            Text("Echo watches this directory for file changes and indexes files for semantic search. Changes are not auto-synced \u{2014} a banner will ask before any files are indexed.")
        }
    }
}

// MARK: - Section 2: Index Status

private struct IndexStatusSection: View {
    @ObservedObject var viewModel: WorkdirSyncViewModel

    var body: some View {
        Section {
            if !viewModel.workdirIndexAvailable {
                WorkdirFeatureUnavailableBanner()
            } else if viewModel.isLoadingStatus {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading index status\u{2026}")
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Loading index status")
            } else if let err = viewModel.statusError {
                Text(err)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .accessibilityLabel("Error: \(err)")
            } else {
                // Stats row
                HStack {
                    Label {
                        Text("\(viewModel.indexedFileCount) files indexed")
                            .font(.body)
                    } icon: {
                        Image(systemName: "doc.text.magnifyingglass")
                            .foregroundStyle(Color(nsColor: .controlAccentColor))
                    }
                    Spacer()
                    Text(String(format: "%.1f MB", viewModel.totalIndexedSizeMB))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(viewModel.indexedFileCount) files indexed, \(String(format: "%.1f", viewModel.totalIndexedSizeMB)) MB total")

                // Last sync row
                HStack {
                    Image(systemName: "clock")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    if let ts = viewModel.lastSyncAt {
                        Text("Last sync: \(ts)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Last sync: \(ts)")
                    } else {
                        Text("Never synced")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Never synced")
                    }
                }
            }

            Button("Reload") {
                viewModel.loadStatus()
            }
            .accessibilityLabel("Reload index status from brain")
            .accessibilityHint("Fetches the current file count and last-sync time from the brain.")
        } header: {
            Text("Index Status")
        }
    }
}

// MARK: - Section 3: File-Size Cap

private struct FileSizeCapSection: View {
    @ObservedObject var viewModel: WorkdirSyncViewModel

    // Local copy for the slider so the live drag value doesn't trigger an RPC
    // on every tick. The RPC fires on drag release (onEditingChanged: false).
    @State private var localCap: Double = 1.0

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Max file size")
                        .font(.body)
                    Spacer()
                    Text(String(format: "%.1f MB", localCap))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .frame(minWidth: 56, alignment: .trailing)
                }

                Slider(
                    value: $localCap,
                    in: 0.1...10.0,
                    step: 0.1,
                    onEditingChanged: { editing in
                        if !editing {
                            // Commit to view model and push RPC only on release.
                            viewModel.setFileSizeCap(localCap)
                        }
                    }
                )
                .accessibilityLabel("Maximum file size to index")
                .accessibilityValue(String(format: "%.1f megabytes", localCap))
                .accessibilityHint("Drag to set the largest file Echo will index automatically. Files above this limit can still be read manually.")

                HStack(spacing: 4) {
                    Text("0.1 MB")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Text("10 MB")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .accessibilityHidden(true)
            }
            .padding(.vertical, 2)
            .onAppear { localCap = viewModel.fileSizeCapMB }
            .onChange(of: viewModel.fileSizeCapMB) { _, newCap in localCap = newCap }
        } header: {
            Text("File-Size Cap")
        } footer: {
            Text("Files larger than this limit won\u{2019}t be indexed automatically. You can still ask Echo to read them directly with \u{2018}files.read\u{2019}.")
        }
    }
}

// MARK: - Section 4: .echoignore

private struct EchoignoreSection: View {
    @ObservedObject var viewModel: WorkdirSyncViewModel

    var body: some View {
        Section {
            if let ignoreURL = viewModel.echoignorePath {
                // Show the resolved path.
                HStack(spacing: 6) {
                    Image(systemName: "doc.plaintext")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(ignoreURL.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityLabel(".echoignore path: \(ignoreURL.path)")
                }

                if viewModel.echoignoreExists {
                    Button {
                        viewModel.openEchoignoreInEditor()
                    } label: {
                        Label("Open in Default Editor", systemImage: "arrow.up.right.square")
                            .font(.callout)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Open .echoignore in your default text editor")
                    .accessibilityHint("Edits are picked up automatically when you save the file.")
                } else {
                    Button("Create with Defaults") {
                        viewModel.createDefaultEchoignore()
                    }
                    .accessibilityLabel("Create a default .echoignore file in the project directory")
                    .accessibilityHint("Writes a template .echoignore with common patterns pre-filled. You can edit it afterward.")
                }
            } else {
                Text("Choose a project directory first.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("No project directory selected. Choose one above to configure .echoignore.")
            }
        } header: {
            Text(".echoignore")
        } footer: {
            Text("Echo-specific ignore rules. Syntax is identical to .gitignore. Combined with Echo\u{2019}s built-in defaults and any existing .gitignore.")
        }
    }
}

// MARK: - Section 5: Re-index

private struct ReindexSection: View {
    @ObservedObject var viewModel: WorkdirSyncViewModel

    var body: some View {
        Section {
            if viewModel.isReindexing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Re-indexing\u{2026}")
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Re-indexing workdir, please wait")
            } else {
                Button("Re-index Entire Workdir Now") {
                    viewModel.showReindexConfirmation = true
                }
                .disabled(viewModel.workdirPath == nil)
                .accessibilityLabel("Re-index entire workdir")
                .accessibilityHint("Shows a confirmation before scanning all eligible files, generating summaries, and embedding them. A cost estimate appears before any LLM calls.")
            }

            if let result = viewModel.reindexResult {
                Text(result)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(result)
            }
        } header: {
            Text("Re-index")
        } footer: {
            Text("Forces a full scan of all eligible files. Echo will show a cost estimate before making any LLM or embedding calls.")
        }
    }
}

// MARK: - Section 6: How It Works

private struct HowItWorksSection: View {
    @State private var isExpanded: Bool = false

    var body: some View {
        Section {
            DisclosureGroup(
                isExpanded: $isExpanded,
                content: {
                    VStack(alignment: .leading, spacing: 8) {
                        WorkdirBehaviourRow(
                            icon: "eye",
                            text: "FSEvents watches your project directory for changes. Each save or rename is detected in real time.")
                        WorkdirBehaviourRow(
                            icon: "bubble.left.and.bubble.right",
                            text: "Each detected change shows an inline banner above the chat input, asking whether to sync the modified files.")
                        WorkdirBehaviourRow(
                            icon: "dollarsign.circle",
                            text: "Embedding and summary (Haiku) costs count toward your monthly Spend Cap. A pre-flight estimate appears before any LLM calls.")
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .contain)
                },
                label: {
                    Label("How It Works", systemImage: "info.circle")
                        .font(.body)
                        .accessibilityLabel("How it works — \(isExpanded ? "expanded" : "collapsed")")
                        .accessibilityHint("Expand to read a brief explanation of how Echo indexes your project directory.")
                }
            )
        }
    }
}

// MARK: - WorkdirBehaviourRow helper

private struct WorkdirBehaviourRow: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.callout)
                .foregroundStyle(Color(nsColor: .controlAccentColor))
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - WorkdirFeatureUnavailableBanner

private struct WorkdirFeatureUnavailableBanner: View {
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "clock.badge.exclamationmark")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("WorkdirIndex not yet active")
                    .font(.callout)
                    .fontWeight(.medium)
                Text("Coming in the next brain update. The index status, re-index trigger, and file-size cap will be available once the brain is updated.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("WorkdirIndex not yet active. Coming in the next brain update.")
    }
}
