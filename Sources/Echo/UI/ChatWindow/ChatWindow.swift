/// UI/ChatWindow/ChatWindow.swift
/// App-shell chat window.
///
/// Window: 1100x760 default, 880x600 minimum. Standard macOS title bar.
/// NSVisualEffectView root for system vibrancy / blur compositing.
/// Layout: HStack(SidebarView | ChatContentArea).
///
/// Markdown: AssistantBubble uses StreamingMarkdownView with idle-gap throttling,
/// a plain-text fallback for messages > 8000 chars while streaming, and link safety
/// (only http/https/mailto open; all other schemes blocked).
///
/// Ask-user overlay: AskUserPanelAnimated is stacked above FloatingInputBar inside
/// .safeAreaInset(edge: .bottom). It is outside the message ScrollView, so artifact
/// HTML cannot impersonate it. FloatingInputBar is muted and disabled while pending != nil.
///
/// Scroll: safeAreaInset ensures the last message is never hidden behind the input bar.
/// Scroll detection uses a GeometryReader on the bottom-anchor (the .scrollPosition API
/// requires macOS 15+). Streaming scrolls are rate-limited to 20 Hz to avoid jitter.
/// A "Jump to latest" pill appears when the user scrolls up; tapping it returns to bottom.
///
/// Accessibility: all interactive elements have accessibilityLabel. VoiceOver order is
/// sidebar, message list, ask-user panel (when present), input bar.

import SwiftUI
import AppKit

// MARK: - ChatWindowController

/// Manages the NSWindow for the chat app-shell.
/// Instantiated by AppDelegate; holds a strong reference so the window lives.
@MainActor
final class ChatWindowController: NSObject, NSWindowDelegate {

    private var window: NSWindow?
    private var viewModel: ChatViewModel?

    func show(viewModel: ChatViewModel, coordinator: AskUserCoordinator) {
        self.viewModel = viewModel

        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = AppShellView(viewModel: viewModel, coordinator: coordinator)
        let hosting  = NSHostingController(rootView: rootView)

        // 1100x760 default, 880x600 minimum. Standard title bar.
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Echo"
        win.minSize = NSSize(width: 880, height: 600)

        // Standard opaque title bar. Normal macOS chrome.
        win.titlebarAppearsTransparent = false
        win.isOpaque = false          // keep for vibrancy compositing
        win.titleVisibility = .visible

        // NSVisualEffectView root provides system vibrancy / blur for .ultraThinMaterial.
        let visualEffect = NSVisualEffectView()
        visualEffect.material = .underWindowBackground
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.frame = NSRect(x: 0, y: 0, width: 1100, height: 760)
        visualEffect.autoresizingMask = [.width, .height]
        visualEffect.addSubview(hosting.view)
        hosting.view.frame = visualEffect.bounds
        hosting.view.autoresizingMask = [.width, .height]
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor

        win.contentView = visualEffect
        win.delegate = self
        win.center()
        win.setFrameAutosaveName("EchoChatWindow")
        // Keep ARC in charge of window lifetime. Default NSWindow behavior releases
        // the object on close, leaving `window` dangling. We nil it in windowWillClose instead.
        win.isReleasedWhenClosed = false
        window = win

        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        // Do not quit when the chat window closes. Drop our reference so a later
        // show() builds a fresh window. Pairs with isReleasedWhenClosed=false above.
        window = nil
        viewModel = nil
    }

    /// Bring the existing chat window to the front and activate the app.
    func bringToFrontIfOpen() {
        guard let win = window, win.isVisible else { return }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - AppShellView

/// Root view for the app-shell: sidebar + main content area side-by-side.
struct AppShellView: View {
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var coordinator: AskUserCoordinator
    @State private var sidebarSelection: SidebarSelection = .chat

    var body: some View {
        HStack(spacing: 0) {
            // Left sidebar: onNewChat wired to viewModel.newConversation();
            // viewModel passed so the ConversationListView shows past threads.
            SidebarView(
                selection: $sidebarSelection,
                onNewChat: { viewModel.newConversation() },
                viewModel: viewModel
            )
            .accessibilityElement(children: .contain)

            // Main content area
            ZStack {
                // Background: solid surface + radial gradient tint
                EchoTokens.Colors.surface
                    .ignoresSafeArea()

                // Radial gradient background
                RadialGradient(
                    gradient: Gradient(colors: [
                        EchoTokens.Colors.bgGradientTint,
                        Color.clear
                    ]),
                    center: .topTrailing,
                    startRadius: 0,
                    endRadius: 600
                )
                .ignoresSafeArea()

                // Pane content
                switch sidebarSelection {
                case .chat:
                    ChatContentArea(viewModel: viewModel, coordinator: coordinator)
                case .soul:
                    SoulPlaceholderView()
                case .settings:
                    SettingsPlaceholderView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // .ignoresSafeArea() is not used here: without .fullSizeContentView, the
        // content view is already constrained to below the title bar.
    }
}

// MARK: - ChatContentArea

/// Main chat pane: banner + message list + ask-user panel (when present) + floating input bar.
///
/// `.safeAreaInset(edge: .bottom)` reserves dynamic space for the input bar so the
/// message list is never obscured, even at multi-line input heights (~120pt).
///
/// Inside the safeAreaInset (bottom-to-top):
///   [FloatingInputBar] - always rendered; muted when the ask-user panel is up
///   [AskUserPanelAnimated] - appears above the input bar when pending != nil
///
/// AskUserPanelAnimated is outside the message ScrollView, so artifact cards cannot
/// impersonate it.
struct ChatContentArea: View {
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var coordinator: AskUserCoordinator

    /// True when the brain is waiting for user input via ui.ask_user.
    private var isAwaitingInput: Bool { coordinator.pending != nil }

    var body: some View {
        // Banner + content fill the full frame.
        VStack(spacing: 0) {
            // Optional error/info banner
            if let banner = viewModel.bannerMessage {
                BannerView(
                    message: banner,
                    isError: viewModel.bannerIsError,
                    onDismiss: { viewModel.clearBanner() }
                )
            }

            // Message list - or empty state
            if viewModel.messages.isEmpty {
                EmptyStateView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MessageListView(viewModel: viewModel)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // safeAreaInset reserves space for the bottom bar(s); no manual spacer needed.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                // Ask-user panel: slides up when pending != nil, stacked above
                // the input bar. AskUserPanelContainer's own .padding(.bottom, sm)
                // provides the visual gap between the panel and the input bar.
                AskUserPanelAnimated(
                    pending: coordinator.pending,
                    onSubmit: { value in coordinator.submit(value) }
                )

                // Floating glass input bar: muted and disabled while the ask-user
                // panel is visible (the user must answer before sending a new message).
                FloatingInputBar(viewModel: viewModel)
                    .padding(.bottom, EchoTokens.Spacing.lg)
                    .padding(.horizontal, EchoTokens.Spacing.lg)
                    .opacity(isAwaitingInput ? 0.4 : 1.0)
                    .disabled(isAwaitingInput)
                    .animation(.easeInOut(duration: 0.15), value: isAwaitingInput)
                    .overlay(
                        // Subtle label replacing the input hint while waiting.
                        Group {
                            if isAwaitingInput {
                                Text("Echo is waiting for your answer above")
                                    .textStyle(.bodySm)
                                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                                    .allowsHitTesting(false)
                            }
                        },
                        alignment: .center
                    )
            }
        }
    }
}

// MARK: - EmptyStateView

/// Shown when the message list is empty.
/// Shows only the Echo glyph and "Ask Echo anything". No feature card.
struct EmptyStateView: View {
    var body: some View {
        VStack(spacing: EchoTokens.Spacing.md) {
            // Echo glyph
            ZStack {
                Circle()
                    .fill(EchoTokens.Colors.primaryContainer.opacity(0.20))
                    .frame(width: 64, height: 64)
                EchoLogo(strokeRatio: 1.2 / 24.0)
                    .frame(width: 32, height: 32)
                    .foregroundStyle(EchoTokens.Colors.primary)
            }
            .accessibilityHidden(true)

            Text("Ask Echo anything")
                .textStyle(.headlineMd)
                .foregroundStyle(EchoTokens.Colors.onSurface)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Ask Echo anything. Type a message below to get started.")
    }
}

// MARK: - BannerView

struct BannerView: View {
    let message: String
    let isError: Bool
    let onDismiss: () -> Void

    private var accentColor: Color { isError ? EchoTokens.Colors.systemRed : EchoTokens.Colors.primary }
    private var bgColor: Color {
        isError
            ? EchoTokens.Colors.systemRed.opacity(0.08)
            : EchoTokens.Colors.primary.opacity(0.08)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(accentColor)
                .accessibilityHidden(true)
            ScrollView(.vertical) {
                Text(message)
                    .textStyle(.bodyMd)
                    .foregroundStyle(isError ? EchoTokens.Colors.systemRed : EchoTokens.Colors.onSurface)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 72)
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notification")
        }
        .padding(EdgeInsets(top: 8, leading: EchoTokens.Spacing.md, bottom: 8, trailing: EchoTokens.Spacing.md))
        .background(bgColor)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isError ? "Error: \(message)" : "Notice: \(message)")
    }
}

// MARK: - MessageListView

/// Renders the chat transcript by iterating `viewModel.renderRows`.
///
/// Auto-scrolls to bottom on new rows (animated) and during streaming (no animation,
/// rate-limited to 20 Hz). When the user scrolls up more than 80pt from the bottom,
/// auto-scroll is suppressed and a "Jump to latest" pill appears.
///
/// Scroll detection uses a GeometryReader on the bottom-anchor. The .scrollPosition
/// binding API requires macOS 15+ and is not available here (macOS 14 floor).
struct MessageListView: View {
    @ObservedObject var viewModel: ChatViewModel

    // MARK: Scroll state

    /// True when the user has manually scrolled up, hiding the bottom anchor.
    /// Auto-scroll is suppressed while this is true.
    @State private var userScrolledAway: Bool = false

    /// Timestamp of the last programmatic scroll triggered by streaming.
    /// Used to rate-limit streaming scrolls to ~20 Hz (every 50ms).
    @State private var lastStreamScrollTime: Date = .distantPast

    /// Frame of the scroll container in global coordinates (populated via GeometryReader).
    @State private var scrollContainerFrame: CGRect = .zero

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            // Scroll container frame capture (zero-size overlay at the root).
            GeometryReader { geo in
                Color.clear
                    .onAppear { scrollContainerFrame = geo.frame(in: .global) }
                    .onChange(of: geo.frame(in: .global)) { _, newFrame in
                        scrollContainerFrame = newFrame
                    }
            }
            .frame(width: 0, height: 0)

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(viewModel.renderRows) { row in
                            chatRowView(for: row)
                                .id(row.id)
                        }

                        // Zero-height bottom anchor for scroll targeting and detection.
                        Color.clear
                            .frame(height: 1)
                            .id("bottom-anchor")
                            .background(
                                GeometryReader { anchorGeo in
                                    Color.clear
                                        .onChange(of: anchorGeo.frame(in: .global)) { _, anchorFrame in
                                            updateScrolledAway(anchorFrame: anchorFrame)
                                        }
                                        .onAppear {
                                            updateScrolledAway(
                                                anchorFrame: anchorGeo.frame(in: .global))
                                        }
                                }
                            )
                    }
                    .padding(.top, EchoTokens.Spacing.md)
                    .padding(.horizontal, EchoTokens.Spacing.lg)
                }
                // New row: animated scroll to bottom.
                .onChange(of: viewModel.renderRows.count) { _, _ in
                    guard !userScrolledAway else { return }
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                }
                // Streaming tokens: scroll without animation, rate-limited to 20 Hz
                // (animation at this rate causes jitter).
                .onChange(of: viewModel.streamingTextLength) { _, _ in
                    guard !userScrolledAway else { return }
                    let now = Date()
                    guard now.timeIntervalSince(lastStreamScrollTime) >= 0.05 else { return }
                    lastStreamScrollTime = now
                    proxy.scrollTo("bottom-anchor", anchor: .bottom)
                }
                .overlay(alignment: .bottomTrailing) {
                    if userScrolledAway {
                        JumpToLatestPill {
                            withAnimation(.easeOut(duration: 0.15)) {
                                userScrolledAway = false
                            }
                            withAnimation(.easeOut(duration: 0.20)) {
                                proxy.scrollTo("bottom-anchor", anchor: .bottom)
                            }
                        }
                        .padding(.trailing, EchoTokens.Spacing.md)
                        .padding(.bottom, EchoTokens.Spacing.md)
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                    }
                }
            }
        }
    }

    // MARK: - Scroll-away detection

    /// Set userScrolledAway based on the bottom-anchor's position relative to the
    /// scroll container. Triggers when the anchor is more than 80pt below the visible area.
    private func updateScrolledAway(anchorFrame: CGRect) {
        guard scrollContainerFrame != .zero else { return }
        // anchorFrame.minY is the top of the 1pt anchor view in global coords.
        // scrollContainerFrame.maxY is the bottom of the scroll container.
        let distanceBelowVisible = anchorFrame.minY - scrollContainerFrame.maxY
        if distanceBelowVisible > 80 {
            if !userScrolledAway {
                withAnimation(.easeOut(duration: 0.15)) { userScrolledAway = true }
            }
        } else {
            if userScrolledAway {
                withAnimation(.easeOut(duration: 0.15)) { userScrolledAway = false }
            }
        }
    }

    // MARK: - Row builder

    @ViewBuilder
    private func chatRowView(for row: ChatRowItem) -> some View {
        switch row {
        case .message(let message):
            MessageRow(message: message, viewModel: viewModel)
                .accessibilityLabel(message.accessibilityText)

        case .toolGroup(let id, let calls):
            let bindingState = Binding<ToolGroupPillState>(
                get: {
                    viewModel.pillStates[id] ?? ToolGroupPillState(isExpanded: false, didAutoExpand: false)
                },
                set: { newState in
                    viewModel.pillStates[id] = newState
                }
            )
            ToolGroupPill(groupID: id, calls: calls, pillState: bindingState)
        }
    }
}

// MARK: - JumpToLatestPill

/// Small floating pill shown when the user scrolls away from the bottom.
/// Tapping it returns to the latest message.
private struct JumpToLatestPill: View {
    let onTap: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                Text("Latest")
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(EchoTokens.Colors.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                EchoTokens.Colors.primary.opacity(isHovered ? 0.15 : 0.09),
                in: Capsule(style: .continuous)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(EchoTokens.Colors.primary.opacity(0.30), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovered in
            withAnimation(.easeOut(duration: 0.10)) { isHovered = hovered }
        }
        .accessibilityLabel("Jump to latest message")
        .accessibilityHint("Scroll to the most recent message and resume auto-scroll")
    }
}

// MARK: - MessageRow

/// Renders a single `ChatMessage` as the appropriate view.
///
/// Renders a single `ChatMessage`. The `toolCall` and `toolResult` cases handle
/// orphaned rows that the grouping logic emits as `.message` rather than folding
/// into a `ToolGroupPill`.
struct MessageRow: View {
    let message: ChatMessage
    /// View model reference - needed to wire `RecoverableErrorRow.onRetry`.
    let viewModel: ChatViewModel

    var body: some View {
        Group {
            switch message {
            case .user(_, let text):
                UserBubble(text: text)
            case .assistant(_, let text, let isStreaming):
                AssistantBubble(text: text, isStreaming: isStreaming)
            case .toolCall(_, let tool, let args):
                ToolCallChip(tool: tool, argsSummary: args)
            case .toolResult(_, let tool, let summary, let outcome):
                ToolResultChip(tool: tool, summary: summary, outcome: outcome)
            case .system(_, let text, let isError):
                SystemMessageRow(text: text, isError: isError)
            case .artifact(_, _, _, let params):
                // 44pt leading indent matches tool-chip alignment (anchored under avatar).
                ArtifactCard(params: params)
                    .padding(EdgeInsets(top: 8, leading: 44, bottom: 8, trailing: 12))
            case .recoverableError(_, let text, let errorKind, let retryPrompt):
                RecoverableErrorRow(
                    errorKind: errorKind,
                    text: text,
                    retryPrompt: retryPrompt,
                    onRetry: { viewModel.retryLastTurn() }
                )
            }
        }
        .accessibilityLabel(message.accessibilityText)
    }
}

// MARK: - UserBubble

struct UserBubble: View {
    let text: String

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            Text(text)
                .textSelection(.enabled)
                .textStyle(.bodyMd)
                .padding(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                .foregroundStyle(EchoTokens.Colors.onUserBubble)
                .background(
                    EchoTokens.Colors.userBubble,
                    in: RoundedRectangle(cornerRadius: EchoTokens.Radius.lg, style: .continuous)
                )
        }
        .padding(.vertical, 4)
    }
}

// MARK: - AssistantBubble

/// Renders an assistant message with full GFM markdown support.
///
/// Rendering path:
/// - Empty and streaming:        ThinkingIndicator (no text yet)
/// - Non-empty, streaming:       StreamingMarkdownView (idle-gap throttled)
/// - Non-empty, not streaming:   StreamingMarkdownView (always full parse)
///
/// Only AssistantBubble uses markdown rendering. UserBubble, SystemMessageRow,
/// and ToolResult/ToolCallChips remain plain text.
struct AssistantBubble: View {
    let text: String
    let isStreaming: Bool

    var body: some View {
        HStack(alignment: .top, spacing: EchoTokens.Spacing.sm) {
            // Avatar: decorative, hidden from accessibility tree
            ZStack {
                Circle()
                    .fill(EchoTokens.Colors.primaryContainer.opacity(0.20))
                    .frame(width: 28, height: 28)
                EchoLogo()
                    .frame(width: 16, height: 16)
                    .foregroundStyle(EchoTokens.Colors.primary)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                if text.isEmpty && isStreaming {
                    ThinkingIndicator()
                } else {
                    // Markdown-rendered body. StreamingMarkdownView handles throttled
                    // re-parsing during streaming and the long-message plain-text fallback.
                    StreamingMarkdownView(text: text, isStreaming: isStreaming)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if isStreaming {
                        CursorBlink()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 60)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - ThinkingIndicator

struct ThinkingIndicator: View {
    @State private var dotCount = 1

    private let timer = Timer.publish(every: 0.45, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(String(repeating: ".", count: dotCount))
            .textStyle(.bodyMd)
            .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
            .frame(width: 24, alignment: .leading)
            .onReceive(timer) { _ in
                dotCount = dotCount % 3 + 1
            }
            .accessibilityLabel("Echo is thinking")
    }
}

// MARK: - CursorBlink

struct CursorBlink: View {
    @State private var visible = true

    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        Rectangle()
            .fill(EchoTokens.Colors.primary.opacity(visible ? 0.7 : 0.0))
            .frame(width: 2, height: 14)
            .onReceive(timer) { _ in visible.toggle() }
            .accessibilityHidden(true)
    }
}

// MARK: - ToolCallChip

struct ToolCallChip: View {
    let tool: String
    let argsSummary: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "wrench.and.screwdriver.fill")
                .font(.caption2)
                .foregroundStyle(EchoTokens.Colors.primary)
                .accessibilityHidden(true)
            Text(tool)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(EchoTokens.Colors.primary)
            if !argsSummary.isEmpty {
                Text("(\(argsSummary))")
                    .font(.caption)
                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                    .lineLimit(1)
            }
        }
        .padding(EdgeInsets(top: 3, leading: 8, bottom: 3, trailing: 8))
        .background(EchoTokens.Colors.primary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous))
        .padding(EdgeInsets(top: 2, leading: 44, bottom: 2, trailing: 0))
    }
}

// MARK: - ToolResultChip

struct ToolResultChip: View {
    let tool: String
    let summary: String
    let outcome: ChatMessage.ToolResultOutcome

    private var iconName: String {
        switch outcome {
        case .success:   return "checkmark.circle.fill"
        case .error:     return "exclamationmark.circle.fill"
        case .blocked:   return "nosign"
        case .cancelled: return "xmark.circle.fill"
        }
    }

    private var iconColor: Color {
        switch outcome {
        case .success:   return EchoTokens.Colors.systemGreen
        case .error:     return EchoTokens.Colors.systemOrange
        case .blocked:   return EchoTokens.Colors.systemRed
        case .cancelled: return EchoTokens.Colors.onSurfaceVariant
        }
    }

    private var bgColor: Color {
        switch outcome {
        case .success:   return EchoTokens.Colors.systemGreen.opacity(0.07)
        case .error:     return EchoTokens.Colors.systemOrange.opacity(0.07)
        case .blocked:   return EchoTokens.Colors.systemRed.opacity(0.08)
        case .cancelled: return EchoTokens.Colors.glassHighlight
        }
    }

    private var displayText: String {
        switch outcome {
        case .success, .error:
            return summary
        case .blocked(let reason):
            let hint = reason.flatMap { r in r.isEmpty ? nil : r } ?? "permission denied"
            return "Blocked: \(hint)"
        case .cancelled:
            return "Cancelled"
        }
    }

    private var isSuccess: Bool {
        if case .success = outcome { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: iconName)
                .font(.caption2)
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)
            Text(displayText)
                .font(.caption)
                .foregroundStyle(isSuccess ? AnyShapeStyle(EchoTokens.Colors.onSurfaceVariant) : AnyShapeStyle(iconColor))
                .lineLimit(2)
        }
        .padding(EdgeInsets(top: 3, leading: 8, bottom: 3, trailing: 8))
        .background(bgColor, in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous))
        .padding(EdgeInsets(top: 2, leading: 44, bottom: 2, trailing: 0))
    }
}

// MARK: - SystemMessageRow

struct SystemMessageRow: View {
    let text: String
    let isError: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.caption)
                .foregroundStyle(isError ? EchoTokens.Colors.systemRed : EchoTokens.Colors.primary)
                .accessibilityHidden(true)
            Text(text)
                .textStyle(.bodyMd)
                .foregroundStyle(isError ? EchoTokens.Colors.systemRed : EchoTokens.Colors.onSurfaceVariant)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - FloatingInputBar

/// Glass-tier card input bar, floating above the message list.
/// Max width 720pt, centered. Layout: [textarea] [send/stop button].
/// Focus ring is driven by AppKit delegate callbacks (not SwiftUI @FocusState,
/// which does not fire for NSViewRepresentable-wrapped views).
struct FloatingInputBar: View {
    @ObservedObject var viewModel: ChatViewModel

    /// Tracks first-responder state of the embedded NSTextView via AppKit delegate
    /// callbacks (textDidBeginEditing / textDidEndEditing). Drives the focus ring.
    @State private var isTextFieldFocused: Bool = false

    /// Content-driven height of the text area, reported by MultilineInputField.
    /// SwiftUI drives the .frame height since NSScrollView ignores its own anchor inside SwiftUI.
    @State private var inputHeight: CGFloat = 28

    var hasText: Bool {
        !viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: EchoTokens.Spacing.sm) {

                // Text input (NSTextView-backed). isFocused bridges first-responder
                // status back to SwiftUI to drive the focus-ring overlay.
                MultilineInputField(
                    text: $viewModel.inputText,
                    isDisabled: viewModel.isSubmitting,
                    dynamicHeight: $inputHeight,
                    isFocused: $isTextFieldFocused,
                    onSubmit: { viewModel.send() }
                )
                .frame(height: inputHeight)

                // Send / Stop button
                if viewModel.isSubmitting {
                    Button {
                        viewModel.stopStreaming()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(EchoTokens.Colors.onPrimary)
                            .frame(width: 32, height: 32)
                            .background(EchoTokens.Colors.systemRed,
                                        in: RoundedRectangle(cornerRadius: EchoTokens.Radius.default, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop")
                    .accessibilityHint("Stop the current response")
                    .keyboardShortcut(.escape, modifiers: [])
                } else {
                    Button {
                        viewModel.send()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(hasText ? EchoTokens.Colors.onPrimary : EchoTokens.Colors.onSurfaceVariant)
                            .frame(width: 32, height: 32)
                            .background(
                                hasText ? EchoTokens.Colors.primary : EchoTokens.Colors.glassHighlight,
                                in: RoundedRectangle(cornerRadius: EchoTokens.Radius.default, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!hasText)
                    .accessibilityLabel("Send")
                    .accessibilityHint("Send your message to Echo. Keyboard shortcut: Command Return.")
                }
            }
            .padding(.horizontal, EchoTokens.Spacing.sm)
            .padding(.vertical, 6)

            // TODO: context pills - tied to workdir/skills surfaces, planned for a later release
        }
        .frame(maxWidth: 720)
        .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.xl)
        .overlay(
            // Adaptive focus ring: 1pt primary at 40% opacity
            RoundedRectangle(cornerRadius: EchoTokens.Radius.xl, style: .continuous)
                .strokeBorder(EchoTokens.Colors.primary.opacity(0.40), lineWidth: 1)
                .opacity(isTextFieldFocused ? 1 : 0)
                .animation(.easeInOut(duration: 0.15), value: isTextFieldFocused)
        )
        .frame(maxWidth: .infinity)
    }
}

// MARK: - MultilineInputField

/// NSTextView-backed multi-line input field.
/// Return inserts a newline; Cmd+Return submits. Grows up to ~120pt, then scrolls.
/// `isFocused` is written by the Coordinator via AppKit delegate methods.
struct MultilineInputField: NSViewRepresentable {

    @Binding var text: String
    let isDisabled: Bool
    /// Reported back to SwiftUI so the parent can size the field to its content.
    @Binding var dynamicHeight: CGFloat
    /// Bridges AppKit first-responder status to SwiftUI for the focus-ring overlay.
    @Binding var isFocused: Bool
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, isFocused: $isFocused, onSubmit: onSubmit)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else {
            return scrollView
        }
        textView.delegate = context.coordinator
        textView.isRichText = false
        // System font matching bodyMd token size
        textView.font = NSFont.systemFont(ofSize: 14, weight: .regular)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled  = false
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.isEditable = !isDisabled
        textView.textContainerInset = NSSize(width: 2, height: 3)
        textView.setAccessibilityLabel("Message input")
        textView.setAccessibilityRoleDescription("Message input field. Press Command Return to send.")
        textView.insertionPointColor = NSColor(EchoTokens.Colors.primary)

        scrollView.hasVerticalScroller = false
        scrollView.backgroundColor = .clear
        scrollView.drawsBackground = false

        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.string != text {
            textView.string = text
        }
        textView.isEditable = !isDisabled

        // Measure laid-out text height. Report to FloatingInputBar.inputHeight
        // so SwiftUI can size the frame (NSScrollView ignores its own height anchor).
        let inset = textView.textContainerInset.height * 2
        let lineHeight = textView.font?.boundingRectForFont.height ?? 16
        var contentHeight = lineHeight
        if let lm = textView.layoutManager, let tc = textView.textContainer {
            lm.ensureLayout(for: tc)
            let used = lm.usedRect(for: tc).height
            contentHeight = max(used, lineHeight)
        }
        let desired = (contentHeight + inset).rounded(.up)
        let clamped = min(max(desired, 28), 120)
        scrollView.hasVerticalScroller = desired > 120

        if abs(clamped - dynamicHeight) > 0.5 {
            // Defer to avoid mutating SwiftUI state during a view update.
            DispatchQueue.main.async { dynamicHeight = clamped }
        }
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSTextViewDelegate {
        @Binding var text: String
        @Binding var isFocused: Bool
        let onSubmit: () -> Void
        weak var textView: NSTextView?

        init(text: Binding<String>, isFocused: Binding<Bool>, onSubmit: @escaping () -> Void) {
            _text = text
            _isFocused = isFocused
            self.onSubmit = onSubmit
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            text = tv.string
        }

        // Bridge AppKit first-responder status to isFocused. SwiftUI's @FocusState
        // does not fire for NSViewRepresentable-wrapped views.
        func textDidBeginEditing(_ notification: Notification) {
            isFocused = true
        }

        func textDidEndEditing(_ notification: Notification) {
            isFocused = false
        }

        func textView(
            _ textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
                let event = NSApp.currentEvent
                if event?.modifierFlags.contains(.command) == true {
                    Task { @MainActor in self.onSubmit() }
                    return true
                }
            }
            return false
        }
    }
}
