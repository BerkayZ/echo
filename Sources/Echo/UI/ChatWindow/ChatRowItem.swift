/// UI/ChatWindow/ChatRowItem.swift
/// Render-time grouping of ChatMessages into displayable rows.
///
/// Tool calls emit as `.toolCall` + `.toolResult` pairs in `ChatMessage`.
/// At render time, consecutive tool-call/result runs are collapsed into a single
/// `ChatRowItem.toolGroup` row that renders as `ToolGroupPill`.
///
/// A "tool run" is a maximal contiguous sub-sequence of `.toolCall` and
/// `.toolResult` messages. Any `.user`, `.assistant`, `.system`, `.artifact`,
/// or `.recoverableError` message breaks the run.
///
/// `groupedMessages(_:)` is a pure function called by `ChatViewModel.computeRenderRows()`.
/// Groups with any failed tool result are auto-expanded on first appearance.

import SwiftUI
import Foundation

// MARK: - ChatRowItem

/// A render-time row in the message list.  Produced by `groupedMessages(_:)`.
enum ChatRowItem: Identifiable {

    /// A single non-tool message (user, assistant, system, artifact, recoverableError).
    case message(ChatMessage)

    /// A collapsed/expanded pill grouping N consecutive tool messages.
    ///
    /// - `id`:    Stable UUID derived from the first toolCall UUID in the group,
    ///            so ForEach does not flash on incremental appends.
    /// - `calls`: Ordered pairs of (toolCall, toolResult?).
    ///            The result is nil when stream.tool_result has not yet arrived
    ///            (i.e., the call is still in flight).
    case toolGroup(id: UUID, calls: [(call: ChatMessage, result: ChatMessage?)])

    var id: UUID {
        switch self {
        case .message(let m):          return m.id
        case .toolGroup(let id, _):    return id
        }
    }
}

// MARK: - Grouping logic

/// Produce a flat array of `ChatRowItem` from the raw messages array.
///
/// - Complexity: O(n) single pass.
/// - Consecutive `.toolCall` / `.toolResult` messages are folded into one
///   `ChatRowItem.toolGroup`.  Each `.toolCall` is paired with the immediately
///   following `.toolResult` of the same tool name within the same run.
///   Un-paired calls (still streaming) appear with `result: nil`.
func groupedMessages(_ messages: [ChatMessage]) -> [ChatRowItem] {
    var result: [ChatRowItem] = []
    result.reserveCapacity(messages.count)

    var i = 0
    while i < messages.count {
        let msg = messages[i]

        if isToolMessage(msg) {
            // Begin accumulating a tool-group run.
            var pairs: [(call: ChatMessage, result: ChatMessage?)] = []
            var groupID: UUID? = nil

            // Scan forward consuming adjacent toolCall / toolResult messages.
            // Uses a labeled loop so we can `break toolScan` from within a switch.
            toolScan: while i < messages.count {
                let current = messages[i]

                switch current {
                case .toolCall(let callID, let callTool, _):
                    // Track the first callID as the stable group id.
                    if groupID == nil { groupID = callID }
                    // Peek ahead for a matching toolResult.
                    let nextIdx = i + 1
                    if nextIdx < messages.count,
                       case .toolResult(_, let resultTool, _, _) = messages[nextIdx],
                       resultTool == callTool {
                        pairs.append((call: current, result: messages[nextIdx]))
                        i += 2  // consume both (toolCall + toolResult)
                    } else {
                        pairs.append((call: current, result: nil))
                        i += 1
                    }

                case .toolResult:
                    // Orphaned toolResult: its toolCall was already consumed as part
                    // of a mis-matched peek, or it arrived without a preceding call.
                    // Surface as a standalone message to avoid silent data loss.
                    result.append(.message(current))
                    i += 1

                default:
                    // Non-tool message - stop consuming the tool run.
                    break toolScan
                }
            }

            if !pairs.isEmpty {
                let stableID = groupID ?? UUID()
                result.append(.toolGroup(id: stableID, calls: pairs))
            }

        } else {
            // Non-tool message: emit as-is.
            result.append(.message(msg))
            i += 1
        }
    }

    return result
}

/// Returns true if `message` is a `.toolCall` or `.toolResult`.
private func isToolMessage(_ message: ChatMessage) -> Bool {
    switch message {
    case .toolCall, .toolResult: return true
    default: return false
    }
}

// MARK: - ToolGroupPillState

/// Per-group expand/collapse state stored in `ChatViewModel`.
/// Keyed by the `ChatRowItem.toolGroup` stable `id`.
struct ToolGroupPillState {
    /// Whether the pill is currently expanded.
    var isExpanded: Bool
    /// Whether the initial auto-expand decision has been applied.
    var didAutoExpand: Bool
}

// MARK: - ToolGroupPill (view)

/// A collapsed/expanded pill that groups N consecutive tool calls.
///
/// Collapsed: [icon(s)] "Used N tools"  [optional "· M failed"]  [outcome-dot] [chevron]
/// Expanded: same header (tap to collapse) + vertical list of per-tool rows.
///
/// All-success groups show a primary tint chevron and a green dot.
/// Any failure tints the label and chevron orange/red and auto-expands on first appearance.
struct ToolGroupPill: View {

    // MARK: - Inputs

    let groupID: UUID
    let calls: [(call: ChatMessage, result: ChatMessage?)]

    /// Binding to the expand/collapse state in the view model's dictionary.
    @Binding var pillState: ToolGroupPillState

    // MARK: - Hover state

    @State private var isHovered: Bool = false

    /// Local expansion state drives the view directly (more reliable across LazyVStack
    /// re-renders than reading straight from the @Published binding). Synced to
    /// `pillState` so expand/collapse persists if the row is recycled.
    @State private var localExpanded: Bool = false

    // MARK: - Computed properties

    private var toolCount: Int { calls.count }

    private var failureCount: Int {
        calls.filter { _, result in
            guard let r = result else { return false }
            if case .toolResult(_, _, _, let outcome) = r {
                switch outcome {
                case .success: return false
                case .error, .blocked, .cancelled: return true
                }
            }
            return false
        }.count
    }

    private var hasFailures: Bool { failureCount > 0 }

    private var isExpanded: Bool { localExpanded }

    /// Aggregate outcome color for the trailing dot.
    private var outcomeColor: Color {
        guard !calls.isEmpty else { return EchoTokens.Colors.onSurfaceVariant }
        var hasError = false
        var hasBlocked = false
        var hasCancelled = false

        for (_, result) in calls {
            guard let r = result else { continue }
            if case .toolResult(_, _, _, let outcome) = r {
                switch outcome {
                case .success:   break
                case .error:     hasError = true
                case .blocked:   hasBlocked = true
                case .cancelled: hasCancelled = true
                }
            }
        }

        if hasBlocked  { return EchoTokens.Colors.systemRed }
        if hasError    { return Color.orange }
        if hasCancelled { return EchoTokens.Colors.onSurfaceVariant }
        return EchoTokens.Colors.systemGreen
    }

    /// Color for the label and chevron when any failure is present.
    private var labelColor: Color {
        hasFailures ? Color.orange : EchoTokens.Colors.onSurfaceVariant
    }

    /// Summary text.
    private var summaryText: String {
        if failureCount == 0 {
            return "Used \(toolCount) \(toolCount == 1 ? "tool" : "tools")"
        }
        return "Used \(toolCount) \(toolCount == 1 ? "tool" : "tools") · \(failureCount) failed"
    }

    /// SF Symbol name for the chevron - filled circle variants when there are failures.
    private var chevronName: String {
        if hasFailures {
            return isExpanded
                ? "chevron.up.circle.fill"
                : "chevron.down.circle.fill"
        }
        return isExpanded ? "chevron.up" : "chevron.down"
    }

    // MARK: - Body

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // ── Pill header ──────────────────────────────────────────────────
            pillHeader

            // ── Expanded per-tool rows ────────────────────────────────────
            if isExpanded {
                expandedRows
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(EdgeInsets(top: 3, leading: 8, bottom: 3, trailing: 8))
        .background(
            RoundedRectangle(cornerRadius: EchoTokens.Radius.lg, style: .continuous)
                .fill(isHovered
                      ? EchoTokens.Colors.glassHighlight.opacity(2.0)  // bump on hover
                      : EchoTokens.Colors.glassHighlight)
        )
        .overlay(
            RoundedRectangle(cornerRadius: EchoTokens.Radius.lg, style: .continuous)
                .strokeBorder(EchoTokens.Colors.glassBorder, lineWidth: 1)
        )
        .padding(EdgeInsets(top: 2, leading: 44, bottom: 2, trailing: 12))
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) { isHovered = hovering }
        }
        .onAppear {
            // Auto-expand on first appearance if the group has any failures.
            if !pillState.didAutoExpand {
                pillState.didAutoExpand = true
                if hasFailures {
                    pillState.isExpanded = true
                }
            }
            // Mirror the persisted state into the local driver.
            localExpanded = pillState.isExpanded
        }
        .accessibilityElement(children: isExpanded ? .contain : .combine)
        .accessibilityLabel(
            isExpanded
                ? summaryText
                : "\(summaryText). Double-tap to expand."
        )
    }

    // MARK: - Pill header row

    private var pillHeader: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                localExpanded.toggle()
            }
            // Persist so the state survives row recycling.
            pillState.isExpanded = localExpanded
        } label: {
            HStack(spacing: 6) {
                // Leading icon(s): up to 3 tool icons stacked, or a single wrench
                leadingIcons
                    .accessibilityHidden(true)

                // Summary label
                Text(summaryText)
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(labelColor)
                    .lineLimit(1)

                Spacer(minLength: 4)

                // Outcome aggregate dot
                Circle()
                    .fill(outcomeColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)

                // Chevron
                Image(systemName: chevronName)
                    .font(.caption2)
                    .foregroundStyle(labelColor)
                    .accessibilityHidden(true)
            }
            .frame(height: 28)
            .frame(maxWidth: .infinity)
            // Guarantee the whole header row (incl. the Spacer gap) is hittable.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isExpanded ? "Collapse tool details" : "Expand tool details")
        .accessibilityHint(summaryText)
    }

    // MARK: - Leading icons

    @ViewBuilder
    private var leadingIcons: some View {
        let uniqueTools = Array(
            calls.prefix(3).compactMap { call, _ -> String? in
                if case .toolCall(_, let tool, _) = call { return tool }
                return nil
            }
        )

        if uniqueTools.count <= 1 {
            Image(systemName: toolIconName(uniqueTools.first ?? ""))
                .font(.caption2)
                .foregroundStyle(labelColor)
        } else {
            // Overlapping stack of up to 3 icons
            ZStack {
                ForEach(Array(uniqueTools.enumerated()), id: \.offset) { idx, tool in
                    Image(systemName: toolIconName(tool))
                        .font(.caption2)
                        .foregroundStyle(labelColor.opacity(1.0 - Double(idx) * 0.25))
                        .offset(x: CGFloat(idx) * 2, y: CGFloat(idx) * 2)
                }
            }
            .frame(width: 18, height: 18)
        }
    }

    /// Returns an SF Symbol name appropriate for the tool name.
    private func toolIconName(_ tool: String) -> String {
        switch tool {
        case "exec.terminal":        return "terminal.fill"
        case "exec.js":              return "curlybraces"
        case "files.read":           return "doc.text"
        case "files.write":          return "square.and.pencil"
        case "files.edit":           return "pencil.and.outline"
        case "files.list":           return "folder"
        case "files.search":         return "magnifyingglass"
        case "files.delete":         return "trash"
        case "screen.capture":       return "camera"
        case "screen.analyze":       return "eye"
        case "screen.get_ax_tree":   return "rectangle.and.text.magnifyingglass"
        case "input.execute_macro":  return "bolt.fill"
        case "ui.notification":      return "bell"
        case "ui.confirm":           return "questionmark.circle"
        case "ui.ask_user":          return "bubble.left"
        case "ui.show_in_chat":      return "ellipsis.bubble"
        case "ui.get_clipboard":     return "clipboard"
        case "ui.set_clipboard":     return "clipboard.fill"
        default:                     return "wrench.and.screwdriver.fill"
        }
    }

    // MARK: - Expanded rows

    private var expandedRows: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(calls.enumerated()), id: \.offset) { _, pair in
                ToolGroupExpandedRow(call: pair.call, result: pair.result)
            }
        }
        .padding(.top, 4)
    }
}

// MARK: - ToolGroupExpandedRow

/// One tool row inside an expanded `ToolGroupPill`.
/// Layout: [icon] tool.name  argSummary  [outcome icon] outcome summary
struct ToolGroupExpandedRow: View {

    let call: ChatMessage
    let result: ChatMessage?

    private var toolName: String {
        if case .toolCall(_, let tool, _) = call { return tool }
        return ""
    }

    private var argsSummary: String {
        if case .toolCall(_, _, let args) = call { return args }
        return ""
    }

    var body: some View {
        HStack(spacing: 6) {
            // Outcome icon (or spinner if no result yet)
            outcomeIcon
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)

            // Tool name
            Text(toolName)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(EchoTokens.Colors.onSurface)
                .lineLimit(1)

            // Args summary
            if !argsSummary.isEmpty {
                Text(argsSummary)
                    .font(.caption)
                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            // Outcome summary
            if let r = result {
                outcomeText(for: r)
            } else {
                Text("running…")
                    .font(.caption2)
                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
            }
        }
        .frame(height: 28)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(rowAccessibilityLabel)
    }

    @ViewBuilder
    private var outcomeIcon: some View {
        if let r = result,
           case .toolResult(_, _, _, let outcome) = r {
            switch outcome {
            case .success:
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(EchoTokens.Colors.systemGreen)
            case .error:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(Color.orange)
            case .blocked:
                Image(systemName: "nosign")
                    .font(.caption2)
                    .foregroundStyle(EchoTokens.Colors.systemRed)
            case .cancelled:
                Image(systemName: "xmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
            }
        } else {
            // In-flight: subtle spinner substitute (animated dot)
            Image(systemName: "circle.dotted")
                .font(.caption2)
                .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
        }
    }

    @ViewBuilder
    private func outcomeText(for result: ChatMessage) -> some View {
        if case .toolResult(_, _, let summary, let outcome) = result {
            let (text, color) = outcomeDisplayValues(summary: summary, outcome: outcome)
            Text(text)
                .font(.caption2)
                .foregroundStyle(color)
                .lineLimit(1)
        }
    }

    /// Compute display text and color for a tool result outcome.
    private func outcomeDisplayValues(
        summary: String,
        outcome: ChatMessage.ToolResultOutcome
    ) -> (text: String, color: Color) {
        switch outcome {
        case .success:
            return (summary.isEmpty ? "ok" : summary, EchoTokens.Colors.onSurfaceVariant)
        case .error:
            return (summary.isEmpty ? "error" : summary, Color.orange)
        case .blocked(let reason):
            let hint = reason.flatMap { $0.isEmpty ? nil : $0 } ?? "blocked"
            return (hint, EchoTokens.Colors.systemRed)
        case .cancelled:
            return ("cancelled", EchoTokens.Colors.onSurfaceVariant)
        }
    }

    private var rowAccessibilityLabel: String {
        var parts = [toolName]
        if !argsSummary.isEmpty { parts.append(argsSummary) }
        if let r = result,
           case .toolResult(_, _, let s, let outcome) = r {
            switch outcome {
            case .success:   parts.append("succeeded: \(s)")
            case .error:     parts.append("error: \(s)")
            case .blocked(let reason): parts.append("blocked: \(reason ?? "permission denied")")
            case .cancelled: parts.append("cancelled")
            }
        } else {
            parts.append("running")
        }
        return parts.joined(separator: ", ")
    }
}
