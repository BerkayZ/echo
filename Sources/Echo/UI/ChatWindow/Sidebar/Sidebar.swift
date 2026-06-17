/// UI/ChatWindow/Sidebar/Sidebar.swift
/// Left sidebar for the Echo app-shell chat window.
///
/// Width: 240pt, glass-tier .base.
/// Conversation list fills to bottom. No Library, Help, or Feedback in v1.
///
/// Brand header: Echo glyph + "Echo" headlineMd.
/// New Chat button: primary-fill, full-width, 32pt height, radius .lg.
///
/// Active row: 2pt primary leading border, glassHighlight background, primary tint.
///
/// All NavRows (Soul, Settings, Chat) have been removed from the bottom nav footer.
/// SidebarSelection (.soul, .settings) and the placeholder panes are preserved
/// because other code references them, but they are not reachable from the sidebar.
///
/// Layout:
///   1. Brand header (Echo glyph + name)
///   2. "New Chat" button
///   3. ConversationListView (scrollable, fills remaining space)
///
/// Active row: glass-highlight + 2pt primary leading border. Shimmer placeholders
/// are shown while isLoadingConversations is true and the list is empty.

import SwiftUI

// MARK: - Sidebar selection enum

/// Represents the currently active pane in the app-shell.
public enum SidebarSelection: Hashable {
    case chat
    case soul
    case settings
}

// MARK: - SidebarView

public struct SidebarView: View {

    @Binding public var selection: SidebarSelection
    /// Called when the user taps "New Chat". Wired to viewModel.newConversation().
    public var onNewChat: () -> Void
    /// View model - provides the conversation list, active id, and loading state
    /// to the ConversationListView embedded in the sidebar.
    @ObservedObject var viewModel: ChatViewModel

    init(
        selection: Binding<SidebarSelection>,
        onNewChat: @escaping () -> Void = {},
        viewModel: ChatViewModel
    ) {
        _selection = selection
        self.onNewChat = onNewChat
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {

            // MARK: Brand header
            BrandHeader()
                .padding(.horizontal, EchoTokens.Spacing.lg)
                .padding(.top, EchoTokens.Spacing.lg)
                .padding(.bottom, EchoTokens.Spacing.xl)

            // MARK: New Chat button
            Button(action: onNewChat) {
                HStack(spacing: EchoTokens.Spacing.sm) {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .medium))
                        .accessibilityHidden(true)
                    Text("New Chat")
                        .textStyle(.labelMd)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .foregroundStyle(EchoTokens.Colors.onPrimary)
                .background(EchoTokens.Colors.primary, in: RoundedRectangle(cornerRadius: EchoTokens.Radius.lg, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, EchoTokens.Spacing.md)
            .padding(.bottom, EchoTokens.Spacing.sm)
            .accessibilityLabel("New Chat")
            .accessibilityHint("Start a new conversation with Echo")

            // MARK: Conversation list
            // Scrollable; takes all remaining vertical space to the bottom of the
            // sidebar (above the 1pt right-edge glass border). No nav footer rows.
            ConversationListView(
                conversations: viewModel.conversations,
                activeConversationID: viewModel.activeConversationID,
                isLoading: viewModel.isLoadingConversations,
                onSelect: { id in
                    viewModel.loadConversation(id: id)
                    // Switch sidebar to chat pane when the user picks a thread.
                    selection = .chat
                }
            )
            .padding(.bottom, EchoTokens.Spacing.sm)
        }
        .frame(width: 240)
        .frame(maxHeight: .infinity)
        .glassMaterial(tier: .base)
        .overlay(alignment: .trailing) {
            // 1pt right-edge glass border separating sidebar from main content
            Rectangle()
                .fill(EchoTokens.Colors.glassBorder)
                .frame(width: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar navigation")
    }
}

// MARK: - ConversationListView

/// Scrollable list of past conversations displayed between the New Chat button
/// and the nav footer rows.
///
/// Layout contract:
/// - Each row: 44pt height, EchoTokens.Spacing.sm vertical padding,
///     EchoTokens.Spacing.md horizontal padding.
/// - Active row: glass-highlight background + 2pt primary leading border,
///     primary tint on title.
/// - Inactive row: onSurfaceVariant title; hover increases background opacity.
/// - isLoading && conversations.isEmpty: three shimmer placeholder rows.
/// - loaded && conversations.isEmpty: nothing (only the New Chat button is visible).
///
/// Accessibility: each row has an accessibilityLabel and isButton trait.
/// Shimmer rows are hidden from the accessibility tree.
struct ConversationListView: View {
    let conversations: [ConversationSummary]
    let activeConversationID: String?
    let isLoading: Bool
    let onSelect: (String) -> Void

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 2) {
                if isLoading && conversations.isEmpty {
                    // Three shimmer placeholders while the initial load is in flight.
                    ForEach(0..<3, id: \.self) { _ in
                        ShimmerConversationRow()
                    }
                } else {
                    ForEach(conversations) { conv in
                        ConversationRow(
                            conversation: conv,
                            isActive: conv.id == activeConversationID,
                            onSelect: { onSelect(conv.id) }
                        )
                    }
                }
            }
            .padding(.horizontal, EchoTokens.Spacing.md)
            .padding(.vertical, EchoTokens.Spacing.xs)
        }
        .frame(maxHeight: .infinity)
    }
}

// MARK: - ConversationRow

private struct ConversationRow: View {
    let conversation: ConversationSummary
    let isActive: Bool
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 0) {
                // 2pt primary leading border when active
                Rectangle()
                    .fill(isActive ? EchoTokens.Colors.primary : Color.clear)
                    .frame(width: 2)
                    .clipShape(
                        RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(conversation.title)
                        .textStyle(.labelMd)
                        .foregroundStyle(
                            isActive
                                ? EchoTokens.Colors.primary
                                : EchoTokens.Colors.onSurfaceVariant
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(relativeTimestamp(from: conversation.last_active_at))
                        .textStyle(.bodySm)
                        .foregroundStyle(EchoTokens.Colors.onSurfaceVariant.opacity(0.70))
                        .lineLimit(1)
                }
                .padding(.leading, EchoTokens.Spacing.sm)
                .padding(.vertical, EchoTokens.Spacing.sm)

                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .background(rowBackground)
            .clipShape(RoundedRectangle(cornerRadius: EchoTokens.Radius.default, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered in
            withAnimation(.easeOut(duration: 0.10)) { isHovered = hovered }
        }
        .accessibilityLabel("\(conversation.title), \(relativeTimestamp(from: conversation.last_active_at))")
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(isActive ? "Currently active conversation" : "Load this conversation")
    }

    @ViewBuilder
    private var rowBackground: some View {
        if isActive {
            RoundedRectangle(cornerRadius: EchoTokens.Radius.default, style: .continuous)
                .fill(EchoTokens.Colors.glassHighlight)
        } else if isHovered {
            RoundedRectangle(cornerRadius: EchoTokens.Radius.default, style: .continuous)
                .fill(EchoTokens.Colors.glassHighlight.opacity(0.60))
        } else {
            Color.clear
        }
    }

    /// Format the ISO-8601 `last_active_at` string into a concise relative label.
    /// Falls back to the raw string if parsing fails.
    private func relativeTimestamp(from isoString: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = formatter.date(from: isoString)
        if date == nil {
            // Try without fractional seconds
            formatter.formatOptions = [.withInternetDateTime]
            date = formatter.date(from: isoString)
        }
        guard let d = date else { return isoString }

        let now = Date()
        let diff = now.timeIntervalSince(d)

        if diff < 60 {
            return "Just now"
        } else if diff < 3600 {
            let mins = Int(diff / 60)
            return "\(mins)m ago"
        } else if diff < 86400 {
            let hours = Int(diff / 3600)
            return "\(hours)h ago"
        } else if diff < 86400 * 2 {
            return "Yesterday"
        } else if diff < 86400 * 7 {
            let days = Int(diff / 86400)
            return "\(days) days ago"
        } else {
            // Older than a week: show the date.
            let cal = Calendar.current
            let components = cal.dateComponents([.year, .month, .day], from: d)
            let yr = components.year ?? 0
            let mo = components.month ?? 1
            let dy = components.day ?? 1
            let months = ["Jan","Feb","Mar","Apr","May","Jun",
                          "Jul","Aug","Sep","Oct","Nov","Dec"]
            let monthName = mo >= 1 && mo <= 12 ? months[mo - 1] : "\(mo)"
            // Omit year if same year as today.
            let todayYear = Calendar.current.component(.year, from: now)
            if yr == todayYear {
                return "\(monthName) \(dy)"
            } else {
                return "\(monthName) \(dy), \(yr)"
            }
        }
    }
}

// MARK: - ShimmerConversationRow

/// Placeholder row shown while conversations are loading. Three rows fill the
/// sidebar where real items will appear. Hidden from the VoiceOver tree.
private struct ShimmerConversationRow: View {
    @State private var phase: CGFloat = 0.0

    var body: some View {
        HStack(spacing: EchoTokens.Spacing.sm) {
            VStack(alignment: .leading, spacing: 4) {
                // Title placeholder
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(shimmerGradient)
                    .frame(maxWidth: .infinity)
                    .frame(height: 12)

                // Timestamp placeholder
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(shimmerGradient)
                    .frame(width: 60, height: 10)
            }
            .padding(.horizontal, EchoTokens.Spacing.md)
            .padding(.vertical, EchoTokens.Spacing.sm)
        }
        .frame(minHeight: 44)
        .onAppear {
            withAnimation(
                .linear(duration: 1.4).repeatForever(autoreverses: false)
            ) { phase = 1.0 }
        }
        .accessibilityHidden(true)
    }

    private var shimmerGradient: LinearGradient {
        LinearGradient(
            gradient: Gradient(colors: [
                EchoTokens.Colors.glassHighlight,
                EchoTokens.Colors.glassBorder.opacity(0.30),
                EchoTokens.Colors.glassHighlight,
            ]),
            startPoint: UnitPoint(x: phase - 0.4, y: 0.5),
            endPoint:   UnitPoint(x: phase + 0.4, y: 0.5)
        )
    }
}

// MARK: - BrandHeader

private struct BrandHeader: View {
    var body: some View {
        HStack(alignment: .center, spacing: EchoTokens.Spacing.sm) {
            // Echo glyph mark
            ZStack {
                RoundedRectangle(cornerRadius: EchoTokens.Radius.default, style: .continuous)
                    .fill(EchoTokens.Colors.primaryContainer)
                    .frame(width: 32, height: 32)
                EchoLogo()
                    .frame(width: 18, height: 18)
                    .foregroundStyle(EchoTokens.Colors.onPrimaryContainer)
            }
            .accessibilityHidden(true)

            Text("Echo")
                .textStyle(.headlineMd)
                .foregroundStyle(EchoTokens.Colors.onSurface)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Echo")
    }
}

// MARK: - Placeholder panes

/// Shown in the main content area when the user selects "Soul" in the sidebar.
public struct SoulPlaceholderView: View {
    public init() {}

    public var body: some View {
        VStack(spacing: EchoTokens.Spacing.md) {
            Image(systemName: "brain")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                .accessibilityHidden(true)
            Text("Soul")
                .textStyle(.headlineMd)
                .foregroundStyle(EchoTokens.Colors.onSurface)
            Text("Soul (coming home from its own window soon)")
                .textStyle(.bodyMd)
                .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Soul pane - coming soon")
    }
}

/// Shown in the main content area when the user selects "Settings" in the sidebar.
public struct SettingsPlaceholderView: View {
    public init() {}

    public var body: some View {
        VStack(spacing: EchoTokens.Spacing.md) {
            Image(systemName: "gearshape.2")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                .accessibilityHidden(true)
            Text("Settings")
                .textStyle(.headlineMd)
                .foregroundStyle(EchoTokens.Colors.onSurface)
            Text("Settings (coming home from its own window soon)")
                .textStyle(.bodyMd)
                .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Settings pane - coming soon")
    }
}

// MARK: - Sidebar Preview

#if DEBUG

#Preview("Sidebar - Chat selected (dark)") {
    @MainActor
    struct Preview: View {
        @State private var selection: SidebarSelection = .chat
        @StateObject private var vm: ChatViewModel = {
            let v = ChatViewModel(rpcClient: RPCClient())
            v.conversations = [
                ConversationSummary(
                    id: "c1",
                    started_at: "2026-05-25T08:00:00+00:00",
                    last_active_at: "2026-05-25T12:00:00+00:00",
                    title: "What's the weather in Paris?"
                ),
                ConversationSummary(
                    id: "c2",
                    started_at: "2026-05-24T20:00:00+00:00",
                    last_active_at: "2026-05-24T21:30:00+00:00",
                    title: "Help me write a cover letter"
                ),
                ConversationSummary(
                    id: "c3",
                    started_at: "2026-05-23T10:00:00+00:00",
                    last_active_at: "2026-05-23T10:05:00+00:00",
                    title: "New conversation"
                ),
            ]
            v.activeConversationID = "c1"
            return v
        }()
        var body: some View {
            SidebarView(selection: $selection, onNewChat: {}, viewModel: vm)
                .frame(height: 700)
                .preferredColorScheme(.dark)
        }
    }
    return Preview()
}

#Preview("Sidebar - Soul selected (light)") {
    @MainActor
    struct Preview: View {
        @State private var selection: SidebarSelection = .soul
        @StateObject private var vm: ChatViewModel = {
            let v = ChatViewModel(rpcClient: RPCClient())
            v.conversations = [
                ConversationSummary(
                    id: "c1",
                    started_at: "2026-05-25T08:00:00+00:00",
                    last_active_at: "2026-05-25T12:00:00+00:00",
                    title: "What's the weather in Paris?"
                ),
            ]
            v.activeConversationID = "c1"
            return v
        }()
        var body: some View {
            SidebarView(selection: $selection, onNewChat: {}, viewModel: vm)
                .frame(height: 700)
                .preferredColorScheme(.light)
        }
    }
    return Preview()
}

#Preview("Sidebar - Loading shimmer (dark)") {
    @MainActor
    struct Preview: View {
        @State private var selection: SidebarSelection = .chat
        @StateObject private var vm: ChatViewModel = {
            let v = ChatViewModel(rpcClient: RPCClient())
            v.isLoadingConversations = true
            return v
        }()
        var body: some View {
            SidebarView(selection: $selection, onNewChat: {}, viewModel: vm)
                .frame(height: 700)
                .preferredColorScheme(.dark)
        }
    }
    return Preview()
}
#endif
