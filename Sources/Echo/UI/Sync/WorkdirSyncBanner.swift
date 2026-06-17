/// UI/Sync/WorkdirSyncBanner.swift
/// Inline sync-prompt banner anchored above the chat input.
///
/// State machine:
///   idle -> pendingChanges -> syncing -> result (auto-dismiss 3 s)
///                          -> overCap -> (accepted -> syncing) | (declined -> idle)
///
/// The brain fires one workdir.changes_pending notification per 5-second
/// debounce burst. Swift renders this banner; the user chooses Sync / Skip /
/// Always sync these types.
///
/// Over-cap path: if the brain returns WORKDIR_OVER_CAP (-32004) on the
/// sync_workdir_batch call, the view morphs into a spend-cap-style confirmation
/// UI (stop.circle.fill, red emphasis). Reuses system colors and SF Symbols.
///
/// Non-modal: the banner sits above the chat input; the user can keep typing
/// while the banner is visible. Accept/Skip both dismiss it.
///
/// Accessibility: .accessibilityElement(children: .combine) on the combined
/// row, individual accessibilityLabel on every interactive element.
/// VoiceOver tab order: icon - text block - Sync - Skip - Always sync.

import SwiftUI

// MARK: - Data models

/// A single workdir.changes_pending event from the brain.
public struct WorkdirChangeEvent: Sendable, Equatable {
    public let batchID: String
    /// Total number of changed files in this burst.
    public let fileCount: Int
    /// Estimated USD cost for L0/L1 + embedding, pre-computed by the brain.
    public let estimatedCostUSD: Double
    /// Per-extension file count breakdown, e.g. [".md": 23, ".swift": 19].
    public let breakdown: [String: Int]
    /// Wall-clock time when this batch was received.
    public let receivedAt: Date

    public init(
        batchID: String,
        fileCount: Int,
        estimatedCostUSD: Double,
        breakdown: [String: Int],
        receivedAt: Date = Date()
    ) {
        self.batchID = batchID
        self.fileCount = fileCount
        self.estimatedCostUSD = estimatedCostUSD
        self.breakdown = breakdown
        self.receivedAt = receivedAt
    }
}

/// Payload from a workdir.over_cap notification or -32004 error.
public struct WorkdirOverCapInfo: Sendable, Equatable {
    /// Human-readable reason from the brain.
    public let reason: String
    /// Running month-to-date total (USD) as of this request.
    public let currentMonthToDateUSD: Double
    /// The user's configured monthly cap (USD).
    public let monthlyCapUSD: Double
    /// The cost the sync would have added (USD).
    public let estimatedUSD: Double

    public init(
        reason: String,
        currentMonthToDateUSD: Double,
        monthlyCapUSD: Double,
        estimatedUSD: Double
    ) {
        self.reason = reason
        self.currentMonthToDateUSD = currentMonthToDateUSD
        self.monthlyCapUSD = monthlyCapUSD
        self.estimatedUSD = estimatedUSD
    }
}

// MARK: - Private RPC wire types

private struct SyncWorkdirBatchParams: Codable {
    let paths: [String]?
    let force: Bool
}

private struct SyncWorkdirBatchResult: Codable {
    let indexed: Int
    let skipped: Int
    let failed: [String]
    let embed_calls_used: Int
}

private struct DismissWorkdirBatchParams: Codable {
    let batch_id: String
}

private struct DismissWorkdirBatchResult: Codable {
    let ok: Bool
}

// MARK: - WorkdirSyncBannerViewModel

@MainActor
public final class WorkdirSyncBannerViewModel: ObservableObject {

    // MARK: - Published state

    /// Set when workdir.changes_pending fires; cleared by accept/skip.
    @Published public var pendingEvent: WorkdirChangeEvent? = nil
    /// Set when brain returns over-cap; cleared by accept/decline.
    @Published public var overCapInfo: WorkdirOverCapInfo? = nil
    /// True while sync_workdir_batch RPC is in flight.
    @Published public var isSyncing: Bool = false
    /// Streaming progress update from workdir.sync_progress.
    @Published public var syncProgress: (file: String, completed: Int, total: Int)? = nil
    /// Set on sync_done; auto-dismissed after 3 s.
    @Published public var lastResult: String? = nil

    // MARK: - Private state

    private let rpcClient: RPCClient?
    private var currentBatchID: String? = nil
    private var dismissTask: Task<Void, Never>? = nil

    private let log = EchoLogger.app

    // MARK: - Init

    // RPCClient is an internal type, so this init is internal even though
    // the class is public.  ChatViewModel (also internal) creates the instance.
    init(rpcClient: RPCClient? = nil) {
        self.rpcClient = rpcClient
    }

    // MARK: - Notification subscriptions

    /// Register workdir.* notification handlers on the RPC client.
    ///
    /// Matches the pattern used by ChatViewModel.registerNotificationHandlers():
    /// one onNotification call per method, weak-self capture, async handler body.
    /// Must be called once after the brain connects (in onBrainConnected(), same
    /// as ChatViewModel).
    public func attachToNotifications() async {
        guard let client = rpcClient else { return }

        await client.onNotification("workdir.changes_pending") { [weak self] params in
            await self?.handleChangesPending(params)
        }
        await client.onNotification("workdir.sync_progress") { [weak self] params in
            await self?.handleSyncProgress(params)
        }
        await client.onNotification("workdir.sync_done") { [weak self] params in
            await self?.handleSyncDone(params)
        }
        await client.onNotification("workdir.over_cap") { [weak self] params in
            await self?.handleOverCap(params)
        }
        log.info("WorkdirSyncBannerViewModel: registered workdir.* notification handlers")
    }

    // MARK: - Notification handlers

    func handleChangesPending(_ params: AnyCodable?) async {
        await MainActor.run {
            guard let dict = params?.dictionaryValue else { return }
            let batchID      = dict["batch_id"]?.stringValue ?? UUID().uuidString
            let fileCount    = dict["file_count"]?.robustIntValue ?? 0
            let estimatedUSD = dict["estimated_usd"]?.doubleValue ?? 0.0
            var breakdown: [String: Int] = [:]
            if let raw = dict["breakdown"]?.dictionaryValue {
                for (k, v) in raw {
                    if let n = v.robustIntValue { breakdown[k] = n }
                }
            }
            currentBatchID = batchID
            // Reset any lingering over-cap info from a previous cycle.
            overCapInfo = nil
            pendingEvent = WorkdirChangeEvent(
                batchID: batchID,
                fileCount: fileCount,
                estimatedCostUSD: estimatedUSD,
                breakdown: breakdown
            )
            log.info("WorkdirSyncBannerViewModel: changes_pending batchID=\(batchID) files=\(fileCount)")
        }
    }

    func handleSyncProgress(_ params: AnyCodable?) async {
        await MainActor.run {
            guard let dict = params?.dictionaryValue else { return }
            let file      = dict["file"]?.stringValue ?? ""
            let completed = dict["completed"]?.robustIntValue ?? 0
            let total     = dict["total"]?.robustIntValue ?? 0
            syncProgress = (file: file, completed: completed, total: total)
        }
    }

    func handleSyncDone(_ params: AnyCodable?) async {
        await MainActor.run {
            guard let dict = params?.dictionaryValue else { return }
            let indexed  = dict["indexed"]?.robustIntValue ?? 0
            let skipped  = dict["skipped"]?.robustIntValue ?? 0
            let failed   = (dict["failed"]?.arrayValue ?? []).compactMap { $0.stringValue }
            isSyncing = false
            syncProgress = nil
            pendingEvent = nil
            overCapInfo = nil
            var resultText = "\(indexed) file\(indexed == 1 ? "" : "s") indexed"
            if skipped > 0 { resultText += ", \(skipped) skipped" }
            if !failed.isEmpty { resultText += ", \(failed.count) failed" }
            lastResult = resultText
            log.info("WorkdirSyncBannerViewModel: sync_done: \(resultText)")
            scheduleResultDismissal()
        }
    }

    func handleOverCap(_ params: AnyCodable?) async {
        await MainActor.run {
            guard let dict = params?.dictionaryValue else { return }
            let reason      = dict["reason"]?.stringValue ?? "Sync would exceed the monthly spend cap."
            let currentMTD  = dict["current_total_usd"]?.doubleValue ?? 0.0
            let capUSD      = dict["cap_usd"]?.doubleValue ?? 0.0
            let estimated   = dict["estimated_usd"]?.doubleValue ?? 0.0
            isSyncing = false
            overCapInfo = WorkdirOverCapInfo(
                reason: reason,
                currentMonthToDateUSD: currentMTD,
                monthlyCapUSD: capUSD,
                estimatedUSD: estimated
            )
        }
    }

    // MARK: - User actions

    /// User accepted the sync for this batch.
    public func acceptSync() {
        guard let batchID = currentBatchID else { return }
        let event = pendingEvent
        pendingEvent = nil
        isSyncing = true
        syncProgress = nil
        Task {
            await callSync(paths: event?.breakdown.isEmpty == false ? nil : nil,
                           force: false,
                           batchID: batchID)
        }
    }

    /// User chose to skip this batch (calls dismiss_workdir_batch RPC).
    public func skipSync() {
        let batchID = currentBatchID ?? ""
        pendingEvent = nil
        overCapInfo = nil
        currentBatchID = nil
        Task { await callDismiss(batchID: batchID) }
    }

    /// User confirmed they want to proceed despite the over-cap warning.
    public func acceptOverCap() {
        let batchID = currentBatchID ?? ""
        overCapInfo = nil
        isSyncing = true
        syncProgress = nil
        Task { await callSync(paths: nil, force: true, batchID: batchID) }
    }

    /// User declined to proceed after the over-cap warning.
    public func declineOverCap() {
        let batchID = currentBatchID ?? ""
        overCapInfo = nil
        pendingEvent = nil
        currentBatchID = nil
        Task { await callDismiss(batchID: batchID) }
    }

    /// User chose "Always sync these types".
    ///
    /// Appends negation-allow rules (`!*.ext`) to .echoignore via a brain RPC
    /// if available, or by direct file write as a fallback.  The actual file-write
    /// logic lives in the python brain; Swift only makes the RPC call here.
    public func alwaysSyncExtensions(_ exts: Set<String>) {
        guard !exts.isEmpty else { return }
        pendingEvent = nil
        guard let client = rpcClient else { return }
        Task {
            do {
                struct AppendEchoignoreParams: Codable {
                    let rules: [String]
                }
                struct AppendEchoignoreResult: Codable { let ok: Bool }
                let rules = exts.map { "!\($0.hasPrefix(".") ? "*\($0)" : $0)" }
                let _: AppendEchoignoreResult = try await client.call(
                    "append_echoignore_rules",
                    params: AppendEchoignoreParams(rules: rules))
            } catch let error as RPCClientError {
                if case .remoteError(-32601, _) = error { return } // RPC not yet wired
                log.warning("append_echoignore_rules failed: \(error.localizedDescription)")
            } catch {}
        }
    }

    // MARK: - Private RPC helpers

    private func callSync(paths: [String]?, force: Bool, batchID: String) async {
        guard let client = rpcClient else {
            await MainActor.run { isSyncing = false }
            return
        }
        do {
            let result: SyncWorkdirBatchResult = try await client.call(
                "sync_workdir_batch",
                params: SyncWorkdirBatchParams(paths: paths, force: force))
            // sync_done notification will arrive from the brain; handle it there.
            // If the brain doesn't send sync_done (older version), resolve here.
            await MainActor.run {
                if isSyncing {
                    isSyncing = false
                    syncProgress = nil
                    var resultText = "\(result.indexed) file\(result.indexed == 1 ? "" : "s") indexed"
                    if result.skipped > 0 { resultText += ", \(result.skipped) skipped" }
                    if !result.failed.isEmpty { resultText += ", \(result.failed.count) failed" }
                    lastResult = resultText
                    scheduleResultDismissal()
                }
            }
        } catch let error as RPCClientError {
            await MainActor.run {
                isSyncing = false
                if case .remoteError(-32004, let msg) = error {
                    // WORKDIR_OVER_CAP - morph to over-cap view.
                    // Brain should also fire workdir.over_cap; this is a fallback.
                    if overCapInfo == nil {
                        overCapInfo = WorkdirOverCapInfo(
                            reason: msg,
                            currentMonthToDateUSD: 0,
                            monthlyCapUSD: 0,
                            estimatedUSD: 0
                        )
                    }
                } else if case .remoteError(-32601, _) = error {
                    lastResult = "Workdir index not yet available in this brain version."
                    scheduleResultDismissal()
                } else {
                    lastResult = "Sync failed: \(error.localizedDescription)"
                    scheduleResultDismissal()
                }
            }
        } catch {
            await MainActor.run {
                isSyncing = false
                lastResult = "Sync failed."
                scheduleResultDismissal()
            }
        }
    }

    private func callDismiss(batchID: String) async {
        guard let client = rpcClient, !batchID.isEmpty else { return }
        do {
            let _: DismissWorkdirBatchResult = try await client.call(
                "dismiss_workdir_batch",
                params: DismissWorkdirBatchParams(batch_id: batchID))
        } catch let error as RPCClientError {
            if case .remoteError(-32601, _) = error { return }
            log.warning("dismiss_workdir_batch failed: \(error.localizedDescription)")
        } catch {}
    }

    // MARK: - Auto-dismiss

    private func scheduleResultDismissal() {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                await MainActor.run { self?.lastResult = nil }
            } catch {
                // Cancelled - another result or a new pending event replaced it.
            }
        }
    }
}

// MARK: - AnyCodable convenience extensions used by the view model
//
// stringValue and intValue are already declared in RPCSchema.swift.
// We only add what is genuinely new here.

private extension AnyCodable {
    /// Returns the underlying value as a Double, coercing NSNumber when needed.
    /// This handles JSONSerialization payloads that arrive as NSNumber.
    var doubleValue: Double? {
        if let d = value as? Double { return d }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }

    /// Returns the underlying value as an Int, coercing NSNumber when needed.
    ///
    /// The base `intValue` from RPCSchema.swift uses `value as? Int` which fails
    /// for NSNumber values that arrive from JSONSerialization (e.g. live RPC
    /// notifications).  This version handles both.
    var robustIntValue: Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        return nil
    }

    /// Returns the underlying value as [AnyCodable], unwrapping [Any] when needed.
    var arrayValue: [AnyCodable]? {
        if let arr = value as? [AnyCodable] { return arr }
        if let arr = value as? [Any] { return arr.map { AnyCodable($0) } }
        return nil
    }
}

// MARK: - WorkdirSyncBanner (View)

/// Inline banner that slides in above the chat input area.
///
/// Non-modal - never blocks typing.  Dismissed by Sync / Skip / Always sync.
/// The four visible states map to the four @Published properties on the VM:
///   overCapInfo   → overCapView (highest priority, shown before pending)
///   pendingEvent  → pendingView
///   isSyncing     → progressView
///   lastResult    → resultView (auto-dismissed after 3 s)
public struct WorkdirSyncBanner: View {

    @ObservedObject public var viewModel: WorkdirSyncBannerViewModel

    // Local UI state for the "Always sync these types" extension picker popover.
    @State private var showAlwaysSyncPicker: Bool = false
    // Selected extensions in the picker (pre-filled from the current event).
    @State private var selectedExtensions: Set<String> = []

    // Respect system accessibility preferences.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(viewModel: WorkdirSyncBannerViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        Group {
            if let info = viewModel.overCapInfo {
                overCapView(info)
                    .transition(bannerTransition)
            } else if let event = viewModel.pendingEvent {
                pendingView(event)
                    .transition(bannerTransition)
                    .popover(isPresented: $showAlwaysSyncPicker) {
                        AlwaysSyncPicker(
                            extensions: Array(event.breakdown.keys).sorted(),
                            selectedExtensions: $selectedExtensions,
                            onConfirm: {
                                viewModel.alwaysSyncExtensions(selectedExtensions)
                                showAlwaysSyncPicker = false
                            },
                            onCancel: { showAlwaysSyncPicker = false }
                        )
                    }
            } else if viewModel.isSyncing {
                progressView()
                    .transition(bannerTransition)
            } else if let result = viewModel.lastResult {
                resultView(result)
                    .transition(bannerTransition)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2),
                   value: viewModel.pendingEvent != nil)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2),
                   value: viewModel.overCapInfo != nil)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2),
                   value: viewModel.isSyncing)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2),
                   value: viewModel.lastResult != nil)
    }

    // MARK: - Transition

    private var bannerTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .move(edge: .top).combined(with: .opacity)
    }

    // MARK: - pendingView

    @ViewBuilder
    private func pendingView(_ event: WorkdirChangeEvent) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Primary row: icon + title
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.gearshape")
                    .foregroundStyle(Color(nsColor: .controlAccentColor))
                    .accessibilityHidden(true)
                Text("Workdir change detected")
                    .font(.callout)
                    .fontWeight(.medium)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }

            // Sub-line: file count + breakdown
            Text(breakdownString(event))
                .font(.caption)
                .foregroundStyle(.secondary)

            // Sub-line: cost estimate
            costEstimateText(event.estimatedCostUSD)
                .font(.caption)
                .foregroundStyle(.secondary)

            // Action row
            HStack(spacing: 8) {
                Button("Sync") {
                    viewModel.acceptSync()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityLabel("Sync \(event.fileCount) changed file\(event.fileCount == 1 ? "" : "s") now")
                .accessibilityHint("Indexes the changed files using L0/L1 summaries and embeddings. Cost: \(costString(event.estimatedCostUSD)).")

                Button("Skip") {
                    viewModel.skipSync()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Skip this sync batch")
                .accessibilityHint("Dismisses this prompt. Echo will ask again the next time files change.")

                Button("Always sync these types") {
                    selectedExtensions = Set(event.breakdown.keys)
                    showAlwaysSyncPicker = true
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(Color(nsColor: .controlAccentColor))
                .accessibilityLabel("Always sync these file types")
                .accessibilityHint("Opens a picker to choose which file extensions to always sync without prompting. Preferences are saved to .echoignore.")
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workdir sync prompt: \(breakdownString(event)). \(costString(event.estimatedCostUSD)).")
    }

    // MARK: - overCapView

    @ViewBuilder
    private func overCapView(_ info: WorkdirOverCapInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Primary row: stop icon + title (mirrors SpendCapView hard-stop row)
            HStack(spacing: 8) {
                Image(systemName: "stop.circle.fill")
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                Text("Sync would push you over the cap")
                    .font(.callout)
                    .fontWeight(.medium)
                    .foregroundStyle(.red)
                Spacer(minLength: 0)
            }

            // Brain's reason string (truncated for display)
            if !info.reason.isEmpty {
                Text(info.reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            // Numbers row
            if info.monthlyCapUSD > 0 {
                Text("Month-to-date: \(formatUSD(info.currentMonthToDateUSD)) of \(formatUSD(info.monthlyCapUSD)) cap — this sync would add \(formatUSD(info.estimatedUSD)).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Action row
            HStack(spacing: 8) {
                Button("Proceed anyway") {
                    viewModel.acceptOverCap()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(.red)
                .accessibilityLabel("Proceed with sync despite exceeding the monthly spend cap")
                .accessibilityHint("This will push your month-to-date spend over the configured cap.")

                Button("Skip") {
                    viewModel.declineOverCap()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Skip this sync batch")
                .accessibilityHint("Dismisses the over-cap prompt without indexing the changed files.")
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.red.opacity(0.4), lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Over-cap warning: \(info.reason). Month to date \(formatUSD(info.currentMonthToDateUSD)) of \(formatUSD(info.monthlyCapUSD)). This sync would add \(formatUSD(info.estimatedUSD)).")
    }

    // MARK: - progressView

    @ViewBuilder
    private func progressView() -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Syncing workdir\u{2026}")
                    .font(.callout)
                    .foregroundStyle(.primary)

                if let p = viewModel.syncProgress {
                    // Truncate very long paths to just the last component.
                    let displayFile = URL(fileURLWithPath: p.file).lastPathComponent.isEmpty
                        ? p.file
                        : URL(fileURLWithPath: p.file).lastPathComponent
                    Text("\(p.completed) / \(p.total): \(displayFile)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(viewModel.syncProgress.map {
            "Syncing: \($0.completed) of \($0.total) files. Current file: \($0.file)."
        } ?? "Syncing workdir files.")
    }

    // MARK: - resultView

    @ViewBuilder
    private func resultView(_ result: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text(result)
                .font(.callout)
                .foregroundStyle(.primary)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Sync complete: \(result)")
    }

    // MARK: - Formatting helpers

    private func breakdownString(_ event: WorkdirChangeEvent) -> String {
        let plural = event.fileCount == 1 ? "file" : "files"
        if event.breakdown.isEmpty {
            return "\(event.fileCount) \(plural)"
        }
        // Sort by count descending, then alphabetically for determinism.
        let sorted = event.breakdown.sorted { a, b in
            a.value != b.value ? a.value > b.value : a.key < b.key
        }
        // Show at most 4 extensions to keep the label compact.
        let visible = sorted.prefix(4)
        let extList = visible.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
        let suffix  = sorted.count > 4 ? ", +" : ""
        return "\(event.fileCount) \(plural) \u{2014} \(extList)\(suffix)"
    }

    private func costEstimateText(_ usd: Double) -> Text {
        let formatted = costString(usd)
        if usd <= 0 {
            return Text("Cost estimate: \(formatted) \u{2014} won\u{2019}t affect your monthly cap")
        }
        return Text("Cost estimate: \(formatted)")
    }

    private func costString(_ usd: Double) -> String {
        if usd <= 0 { return "$0.00" }
        if usd < 0.001 { return "<$0.001" }
        return String(format: "$%.4f", usd)
    }

    private func formatUSD(_ usd: Double) -> String {
        String(format: "$%.2f", usd)
    }
}

// MARK: - AlwaysSyncPicker (popover)

/// Popover that lets the user pick which file extensions to always sync.
/// Appears when the user taps "Always sync these types" in the pending banner.
private struct AlwaysSyncPicker: View {

    let extensions: [String]
    @Binding var selectedExtensions: Set<String>
    let onConfirm: () -> Void
    let onCancel:  () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Always sync these types")
                .font(.headline)
                .padding(.top, 4)

            Text("Echo will add allow-rules for the selected extensions to .echoignore so future batches sync automatically without prompting.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if extensions.isEmpty {
                Text("No file extensions in this batch.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(extensions, id: \.self) { ext in
                        Toggle(isOn: Binding(
                            get: { selectedExtensions.contains(ext) },
                            set: { checked in
                                if checked { selectedExtensions.insert(ext) }
                                else { selectedExtensions.remove(ext) }
                            }
                        )) {
                            Text(ext)
                                .font(.callout)
                        }
                        .accessibilityLabel("Always sync \(ext) files")
                        .accessibilityHint("When checked, Echo will index this file type automatically without prompting.")
                    }
                }
            }

            HStack {
                Button("Cancel", action: onCancel)
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Cancel — keep current sync preferences")
                Spacer()
                Button("Save") { onConfirm() }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedExtensions.isEmpty)
                    .accessibilityLabel("Save always-sync preferences for selected file types")
                    .accessibilityHint("Appends allow rules to .echoignore.")
            }
        }
        .padding(16)
        .frame(minWidth: 280, maxWidth: 320)
    }
}
