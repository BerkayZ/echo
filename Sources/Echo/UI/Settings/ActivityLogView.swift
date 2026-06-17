/// UI/Settings/ActivityLogView.swift
/// Activity Log Settings pane.
///
/// Queryable, scrollable view of events.db.
///
/// Filter bar:
///   - Free-text search on tool name (prefix match)
///   - Outcome picker: all / success / error / blocked / cancelled / would_have
///   - Date range: last hour / today / last 7 days / all
///   - Turn ID text field (clearable)
///
/// Table columns: timestamp (short), tool, args_summary, outcome badge, duration_ms.
/// Row click opens a detail sheet with full args/result, command_full (if present),
///   reason, and prev_hash (first 8 chars).
///
/// "Revoke Always Allow" action on rows where the tool currently has a persistent .allow policy.
///
/// Pagination: page size 100; load-more button at bottom.
///
/// Accessibility: table rows have a combined accessibilityLabel.
///   Outcome badges are color-coded with matching accessibilityLabel text.
///
/// macOS HIG: List with selection, system colors, SF Symbols.

import SwiftUI

// MARK: - Date range

enum ActivityLogDateRange: String, CaseIterable, Identifiable {
    case lastHour  = "Last Hour"
    case today     = "Today"
    case last7Days = "Last 7 Days"
    case all       = "All"

    var id: String { rawValue }

    func sinceDate() -> Date? {
        let now = Date()
        switch self {
        case .lastHour:  return now.addingTimeInterval(-3600)
        case .today:     return Calendar.current.startOfDay(for: now)
        case .last7Days: return now.addingTimeInterval(-7 * 86400)
        case .all:       return nil
        }
    }
}

// MARK: - ActivityLogViewModel

@MainActor
final class ActivityLogViewModel: ObservableObject {
    @Published var rows: [EventRow] = []
    @Published var isLoading = false
    @Published var errorMessage: String? = nil
    @Published var hasMore = false

    // Filters (each change triggers a reload)
    @Published var toolFilter: String = "" {
        didSet { scheduleReload() }
    }
    @Published var outcomeFilter: String = "" {
        didSet { scheduleReload() }
    }
    @Published var dateRange: ActivityLogDateRange = .all {
        didSet { scheduleReload() }
    }
    @Published var turnIdFilter: String = "" {
        didSet { scheduleReload() }
    }

    // Detail selection
    @Published var selectedRow: EventRow? = nil
    @Published var showDetail = false

    // Policy override availability (keyed by tool id)
    @Published var toolPolicies: [String: ToolPolicy] = [:]

    // var (not let) so the parent view can swap in the real coordinator-owned
    // EventLog / ActionGate after construction. The @StateObject pattern
    // forces us to build with placeholders that point at an unopened DB.
    // Without `connect(...)` the inner ActivityLogContent's .task hits
    // EventLogError.notOpen the moment the user opens the pane.
    private var eventLog: EventLog
    private var actionGate: ActionGate
    private let pageSize = 100
    private var reloadTask: Task<Void, Never>? = nil

    init(eventLog: EventLog, actionGate: ActionGate) {
        self.eventLog   = eventLog
        self.actionGate = actionGate
    }

    /// Replace the placeholder EventLog / ActionGate with the live coordinator
    /// instances. Must be called before `load()` for the view to read rows.
    func connect(eventLog: EventLog, actionGate: ActionGate) {
        self.eventLog   = eventLog
        self.actionGate = actionGate
    }

    func load() async {
        isLoading = true
        errorMessage = nil
        do {
            let toolArg   = toolFilter.isEmpty ? nil : toolFilter
            let outcomeArg = outcomeFilter.isEmpty ? nil : outcomeFilter
            let turnArg   = turnIdFilter.isEmpty ? nil : turnIdFilter
            let since     = dateRange.sinceDate()
            let fetched = try await eventLog.query(
                turnId: turnArg,
                tool: toolArg,
                since: since,
                outcome: outcomeArg,
                limit: pageSize + 1   // fetch one extra to detect more pages
            )
            if fetched.count > pageSize {
                rows = Array(fetched.prefix(pageSize))
                hasMore = true
            } else {
                rows = fetched
                hasMore = false
            }
            // Load current policies so we can show "Revoke Always Allow" contextually.
            var policies: [String: ToolPolicy] = [:]
            let tools = Set(rows.map { $0.tool })
            for tool in tools {
                policies[tool] = await actionGate.policy(for: tool)
            }
            toolPolicies = policies
        } catch {
            errorMessage = "Could not load activity log: \(error.localizedDescription)"
        }
        isLoading = false
    }

    func loadMore() async {
        guard !isLoading, hasMore else { return }
        isLoading = true
        errorMessage = nil
        do {
            let toolArg    = toolFilter.isEmpty ? nil : toolFilter
            let outcomeArg = outcomeFilter.isEmpty ? nil : outcomeFilter
            let turnArg    = turnIdFilter.isEmpty ? nil : turnIdFilter
            let since      = dateRange.sinceDate()
            // Fetch from the oldest row's timestamp going back further.
            // Since query is ordered newest-first, fetch more with offset=rows.count.
            // EventLog.query doesn't support OFFSET, so we replicate it by fetching
            // rows.count + pageSize and taking the tail slice.
            let fetched = try await eventLog.query(
                turnId: turnArg,
                tool: toolArg,
                since: since,
                outcome: outcomeArg,
                limit: rows.count + pageSize + 1
            )
            let newSlice = Array(fetched.dropFirst(rows.count))
            if newSlice.count > pageSize {
                rows += Array(newSlice.prefix(pageSize))
                hasMore = true
            } else {
                rows += newSlice
                hasMore = false
            }
            let tools = Set(rows.map { $0.tool })
            for tool in tools where toolPolicies[tool] == nil {
                toolPolicies[tool] = await actionGate.policy(for: tool)
            }
        } catch {
            errorMessage = "Load more failed: \(error.localizedDescription)"
        }
        isLoading = false
    }

    func revokeAlwaysAllow(for tool: String) async {
        await actionGate.setPolicy(tool: tool, policy: .confirm)
        toolPolicies[tool] = .confirm
    }

    func clearTurnIdFilter() {
        turnIdFilter = ""
    }

    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000) // 300ms debounce
            guard !Task.isCancelled else { return }
            await load()
        }
    }
}

// MARK: - ActivityLogView

struct ActivityLogView: View {
    @EnvironmentObject private var coordinator: SettingsCoordinator
    @StateObject private var viewModel = ActivityLogViewModel(
        eventLog: EventLog(),    // placeholder, replaced in onAppear
        actionGate: ActionGate() // placeholder
    )
    @State private var vmReady = false

    var body: some View {
        Group {
            if !vmReady {
                ProgressView("Loading…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ActivityLogContent(viewModel: viewModel)
            }
        }
        .task {
            if !vmReady {
                // Swap the placeholder EventLog/ActionGate for the real ones
                // before loading. This also fixes the inner ActivityLogContent
                // .task which previously re-loaded against the unopened
                // placeholder EventLog and threw EventLogError.notOpen.
                viewModel.connect(
                    eventLog: coordinator.eventLog,
                    actionGate: coordinator.actionGate
                )
                await viewModel.load()
                vmReady = true
            }
        }
        .navigationTitle("Activity Log")
    }
}

// MARK: - ActivityLogContent

struct ActivityLogContent: View {
    @ObservedObject var viewModel: ActivityLogViewModel
    @EnvironmentObject private var coordinator: SettingsCoordinator
    @State private var selectedRow: EventRow? = nil

    var body: some View {
        VStack(spacing: 0) {
            // ── Filter bar ──────────────────────────────────────────────────
            ActivityLogFilterBar(viewModel: viewModel)
                .padding(EdgeInsets(top: 8, leading: 12, bottom: 4, trailing: 12))

            Divider()

            // ── Table ───────────────────────────────────────────────────────
            if viewModel.isLoading && viewModel.rows.isEmpty {
                ProgressView("Loading events…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = viewModel.errorMessage {
                Text(err)
                    .foregroundStyle(.red)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.rows.isEmpty {
                Text("No events match the current filters.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ActivityLogTable(
                    rows: viewModel.rows,
                    toolPolicies: viewModel.toolPolicies,
                    selectedRow: $selectedRow,
                    onRevokeAlwaysAllow: { tool in
                        Task {
                            await viewModel.revokeAlwaysAllow(for: tool)
                        }
                    }
                )
                if viewModel.hasMore {
                    Button("Load More") {
                        Task { await viewModel.loadMore() }
                    }
                    .buttonStyle(.borderless)
                    .padding(8)
                    .accessibilityLabel("Load more activity log entries")
                }
            }
        }
        .sheet(item: $selectedRow) { row in
            ActivityLogDetailSheet(
                row: row,
                currentPolicy: viewModel.toolPolicies[row.tool],
                onRevokeAlwaysAllow: {
                    Task { await viewModel.revokeAlwaysAllow(for: row.tool) }
                }
            )
        }
        .task {
            await viewModel.load()
        }
    }
}

// MARK: - ActivityLogFilterBar

struct ActivityLogFilterBar: View {
    @ObservedObject var viewModel: ActivityLogViewModel

    private let outcomeOptions: [(label: String, value: String)] = [
        ("All",        ""),
        ("Success",    "success"),
        ("Error",      "error"),
        ("Blocked",    "blocked"),
        ("Cancelled",  "cancelled"),
        ("Would have", "would_have"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                // Tool name filter
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Filter by tool", text: $viewModel.toolFilter)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Filter by tool name")
                }
                .padding(6)
                .background(Color(nsColor: .controlBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 6))
                .frame(maxWidth: 200)

                // Turn ID filter
                HStack {
                    TextField("Turn ID", text: $viewModel.turnIdFilter)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Filter by turn ID")
                    if !viewModel.turnIdFilter.isEmpty {
                        Button {
                            viewModel.clearTurnIdFilter()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear turn ID filter")
                    }
                }
                .padding(6)
                .background(Color(nsColor: .controlBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 6))
                .frame(maxWidth: 200)

                Spacer()

                // Refresh
                Button {
                    Task { await viewModel.load() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Refresh activity log")
            }

            HStack(spacing: 12) {
                // Date range picker
                Picker("Time range", selection: $viewModel.dateRange) {
                    ForEach(ActivityLogDateRange.allCases) { range in
                        Text(range.rawValue).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Date range filter")
                .frame(maxWidth: 320)

                // Outcome picker
                Picker("Outcome", selection: $viewModel.outcomeFilter) {
                    ForEach(outcomeOptions, id: \.value) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityLabel("Outcome filter: \(viewModel.outcomeFilter.isEmpty ? "all" : viewModel.outcomeFilter)")
                .frame(maxWidth: 160)

                Spacer()
            }
        }
    }
}

// MARK: - ActivityLogTable

struct ActivityLogTable: View {
    let rows: [EventRow]
    let toolPolicies: [String: ToolPolicy]
    @Binding var selectedRow: EventRow?
    let onRevokeAlwaysAllow: (String) -> Void

    /// Selected row id (Int64), used as the List selection binding.
    @State private var selectedId: Int64? = nil

    private let isoFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, HH:mm:ss"
        return f
    }()

    var body: some View {
        List(rows, id: \.id, selection: $selectedId) { row in
            ActivityLogRow(
                row: row,
                currentPolicy: toolPolicies[row.tool],
                onRevokeAlwaysAllow: { onRevokeAlwaysAllow(row.tool) }
            )
            .tag(row.id)
            .accessibilityLabel(accessibilityLabel(for: row))
        }
        .listStyle(.inset)
        .onChange(of: selectedId) { _, newId in
            selectedRow = rows.first { $0.id == newId }
        }
    }

    private func accessibilityLabel(for row: EventRow) -> String {
        let timeStr = parseTimestamp(row.ts)
        return "\(row.tool), \(row.outcome), \(timeStr)\(row.durationMs.map { ", \($0) milliseconds" } ?? "")"
    }

    private func parseTimestamp(_ ts: String) -> String {
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: ts) {
            return isoFormatter.string(from: date)
        }
        return ts
    }
}

// MARK: - ActivityLogRow

struct ActivityLogRow: View {
    let row: EventRow
    let currentPolicy: ToolPolicy?
    let onRevokeAlwaysAllow: () -> Void

    private let isoFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // Timestamp
                Text(formattedTimestamp)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                // Tool name
                Text(row.tool)
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(.primary)

                // Args summary
                if let args = row.argsSummary, !args.isEmpty {
                    Text(args)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                // Outcome badge
                OutcomeBadge(outcome: row.outcome)

                // Duration
                if let dur = row.durationMs {
                    Text("\(dur) ms")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                // Revoke "always allow" action
                if currentPolicy == .allow {
                    Button("Revoke Allow") {
                        onRevokeAlwaysAllow()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Revoke always-allow policy for \(row.tool)")
                    .accessibilityHint("Resets the policy to Confirm, so this tool will require approval each time")
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var formattedTimestamp: String {
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: row.ts) {
            return isoFormatter.string(from: date)
        }
        return row.ts
    }
}

// MARK: - OutcomeBadge

struct OutcomeBadge: View {
    let outcome: String

    private var color: Color {
        switch outcome {
        case "success":         return .green
        case "error":           return .orange
        case "blocked":         return .red
        case "cancelled":       return Color(nsColor: .disabledControlTextColor)
        case "would_have":      return .blue
        case "background_skipped": return .purple
        default:                return .secondary
        }
    }

    private var label: String {
        switch outcome {
        case "success":         return "Success"
        case "error":           return "Error"
        case "blocked":         return "Blocked"
        case "cancelled":       return "Cancelled"
        case "would_have":      return "Would Have"
        case "background_skipped": return "Skipped"
        default:                return outcome
        }
    }

    var body: some View {
        Text(label)
            .font(.caption2)
            .fontWeight(.medium)
            .foregroundStyle(color)
            .padding(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
            .background(color.opacity(0.12), in: Capsule())
            .accessibilityLabel("Outcome: \(label)")
    }
}

// MARK: - ActivityLogDetailSheet

struct ActivityLogDetailSheet: View {
    let row: EventRow
    let currentPolicy: ToolPolicy?
    let onRevokeAlwaysAllow: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Title bar
            HStack {
                Text(row.tool)
                    .font(.headline)
                Spacer()
                OutcomeBadge(outcome: row.outcome)
                Button("Done") { dismiss() }
                    .accessibilityLabel("Close detail")
            }
            .padding()
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Metadata grid
                    DetailGrid(row: row)

                    // Args summary
                    if let args = row.argsSummary, !args.isEmpty {
                        DetailSection(title: "Arguments") {
                            Text(args)
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                        }
                    }

                    // Result summary
                    if let result = row.resultSummary, !result.isEmpty {
                        DetailSection(title: "Result") {
                            Text(result)
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                        }
                    }

                    // Full command (exec.terminal / exec.js only)
                    if let cmd = row.commandFull, !cmd.isEmpty {
                        DetailSection(title: "Full Command") {
                            Text(cmd)
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                        }
                    }

                    // Reason
                    if let reason = row.reason, !reason.isEmpty {
                        DetailSection(title: "Reason") {
                            Text(reason)
                                .font(.callout)
                                .textSelection(.enabled)
                        }
                    }

                    // prev_hash (first 8 chars for visual chain continuity)
                    if let hash = row.prevHash {
                        DetailSection(title: "Chain Hash") {
                            Text(String(hash.prefix(8)) + "…")
                                .font(.body.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }

                    // Revoke action
                    if currentPolicy == .allow {
                        Divider()
                        Button("Revoke \"Always Allow\" for \(row.tool)") {
                            onRevokeAlwaysAllow()
                            dismiss()
                        }
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Revoke always-allow policy for \(row.tool)")
                        .accessibilityHint("Resets the policy to Confirm")
                    }
                }
                .padding()
            }
        }
        .frame(minWidth: 480, minHeight: 340)
    }
}

// MARK: - Detail sub-components

private struct DetailGrid: View {
    let row: EventRow

    private let iso = ISO8601DateFormatter()
    private let display: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .medium
        return f
    }()

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 6) {
            GridRow {
                Text("Timestamp")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(formattedTs)
                    .font(.callout)
                    .textSelection(.enabled)
            }
            GridRow {
                Text("Turn ID")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(row.turnId ?? "-")
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
            }
            GridRow {
                Text("User Confirmed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(confirmedText)
                    .font(.callout)
            }
            if let dur = row.durationMs {
                GridRow {
                    Text("Duration")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("\(dur) ms")
                        .font(.callout)
                }
            }
        }
    }

    private var formattedTs: String {
        iso.date(from: row.ts).map { display.string(from: $0) } ?? row.ts
    }

    private var confirmedText: String {
        switch row.userConfirmed {
        case .some(1): return "Yes"
        case .some(0): return "No"
        default:       return "-"
        }
    }
}

private struct DetailSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            content()
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 6))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(String(describing: content))")
    }
}

// MARK: - EventRow: Identifiable conformance for sheet(item:)
// EventRow.id is Int64 which already satisfies Identifiable when
// the struct declares `var id: Int64`. The extension is a safeguard
// so Xcode doesn't infer a different id property.
extension EventRow: Identifiable { }
