/// UI/ChatWindow/AskUserPanel.swift
/// Ask-user slide-up panel.
///
/// The panel is rendered by `AskUserPanelAnimated`, placed as an `.overlay` inside
/// `ChatContentArea` - a SwiftUI view in the host window tree. It is NOT inside the
/// message ScrollView or any WKWebView, so artifact HTML cannot impersonate it.
///
/// Layout in ChatContentArea (safeAreaInset composition):
///   [banner + message list / empty state]   <- VStack filling full frame
///     .safeAreaInset(edge: .bottom):
///       [AskUserPanelAnimated]              <- stacked above input bar when pending != nil
///       [FloatingInputBar]                  <- always rendered, muted when panel is up
///
/// The panel has no Esc binding, no countdown, and no Cancel/Dismiss button - the
/// user must answer before the brain can proceed.

import SwiftUI
import AppKit

// MARK: - AskUserPanelAnimated

/// Thin animation driver.  Wraps `AskUserPanelContainer` in a Group so that
/// SwiftUI's `animation(_:value:)` can drive the appear/disappear transition
/// based on the panel's stable `id`.
///
/// Place inside the `.safeAreaInset(edge: .bottom)` VStack in `ChatContentArea`,
/// stacked above `FloatingInputBar`.
struct AskUserPanelAnimated: View {

    /// Non-nil while the brain is waiting for user input.
    let pending: PendingAskUser?
    /// Called with the user's answer - routes to `AskUserCoordinator.submit(_:)`.
    let onSubmit: (String) -> Void

    var body: some View {
        Group {
            if let p = pending {
                AskUserPanelContainer(pending: p, onSubmit: onSubmit)
                    // Slide-up entrance / slide-down exit.
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // Asymmetric curve: easeOut (decelerate) when the panel appears so it
        // settles crisply into position; easeIn (accelerate) when it dismisses
        // so it exits quickly rather than hanging. pending == nil → dismissing.
        .animation(
            pending == nil ? .easeIn(duration: 0.20) : .easeOut(duration: 0.20),
            value: pending?.id
        )
    }
}

// MARK: - AskUserPanelContainer

/// Stateful container that owns the text/multiline input values and routes
/// to the correct content view based on `pending.params.kind`.
///
/// Accessibility root: `.accessibilityElement(children: .contain)`,
/// label "Echo is asking for input".
struct AskUserPanelContainer: View {

    let pending: PendingAskUser
    let onSubmit: (String) -> Void

    // Text-kind state.
    @State private var textValue: String = ""
    // Multiline-kind state.
    @State private var multilineValue: String = ""

    var body: some View {
        VStack(spacing: 0) {
            cardContent
        }
        // Outer horizontal padding matches the input bar (lg = 24pt).
        .padding(.horizontal, EchoTokens.Spacing.lg)
        // Small gap above the input bar so the two cards don't touch.
        .padding(.bottom, EchoTokens.Spacing.sm)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Echo is asking for input")
        .onAppear {
            // Pre-fill from params.default.
            if let def = pending.params.default {
                textValue = def
                multilineValue = def
            }
        }
    }

    // MARK: Card

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: EchoTokens.Spacing.md) {
            promptHeader
            kindContent
        }
        // Internal padding: spaceLg = 24pt (spec uses "EchoTokens.Spacing.spaceLg";
        // the actual token is EchoTokens.Spacing.lg = 24pt).
        .padding(EchoTokens.Spacing.lg)
        // Max width aligns with the input bar (both 720pt).
        .frame(maxWidth: 720)
        // Glass popover tier, xl corner radius (matches input bar).
        .glassMaterial(tier: .popover, cornerRadius: EchoTokens.Radius.xl)
        .frame(maxWidth: .infinity)
    }

    // MARK: Prompt

    private var promptHeader: some View {
        Text(pending.params.prompt)
            .textStyle(.bodyLg)
            .foregroundStyle(EchoTokens.Colors.onSurface)
            // Max 3 lines per spec; lineLimit clamps visually but accessibility
            // reads the full string.
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Kind routing

    @ViewBuilder
    private var kindContent: some View {
        switch pending.params.kind {
        case "text":
            textKindView
        case "multiline":
            multilineKindView
        case "choice":
            choiceKindView
        default:
            // Unknown kind: fall back to single-line text (defensive).
            textKindView
        }
    }

    // MARK: - text kind

    private var textKindView: some View {
        HStack(alignment: .center, spacing: EchoTokens.Spacing.sm) {
            GlassSingleLineAskField(
                text: $textValue,
                placeholder: pending.params.placeholder ?? "Type your answer\u{2026}",
                onSubmit: submitText
            )
            primarySendButton(action: submitText)
        }
    }

    private func submitText() {
        let v = textValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return }
        onSubmit(v)
    }

    // MARK: - multiline kind

    private var multilineKindView: some View {
        VStack(alignment: .trailing, spacing: EchoTokens.Spacing.sm) {
            GlassMultilineAskField(
                text: $multilineValue,
                placeholder: pending.params.placeholder ?? "Type your answer\u{2026}",
                onCmdReturnSubmit: submitMultiline
            )
            primarySendButton(action: submitMultiline)
        }
    }

    private func submitMultiline() {
        let v = multilineValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return }
        onSubmit(v)
    }

    // MARK: - choice kind

    private var choiceKindView: some View {
        VStack(spacing: EchoTokens.Spacing.xs) {
            let choices = pending.params.choices ?? []
            ForEach(Array(choices.enumerated()), id: \.offset) { index, choice in
                ChoiceButton(
                    label: choice,
                    keyHint: index < 6 ? "\(index + 1)" : nil,
                    isDefault: isDefaultChoice(choice, index: index),
                    onTap: { onSubmit(choice) }
                )
            }
        }
        // Digit-key 1-6 shortcuts (visual hints shown in ChoiceButton chips).
        .onKeyPress { keyPress in
            let choices = pending.params.choices ?? []
            if let digit = Int(keyPress.characters),
               digit >= 1,
               digit <= min(choices.count, 6) {
                onSubmit(choices[digit - 1])
                return .handled
            }
            return .ignored
        }
    }

    private func isDefaultChoice(_ choice: String, index: Int) -> Bool {
        if let def = pending.params.default {
            return choice == def
        }
        // No explicit default: treat index 0 as the default (primary-filled style).
        return index == 0
    }

    // MARK: - Shared primary send button

    private func primarySendButton(action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            Text("Send")
                .textStyle(.labelMd)
                .foregroundStyle(EchoTokens.Colors.onPrimary)
                .padding(.horizontal, EchoTokens.Spacing.md)
                .padding(.vertical, 6)
                .background(
                    EchoTokens.Colors.primary,
                    in: RoundedRectangle(cornerRadius: EchoTokens.Radius.default, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Send answer")
        .accessibilityHint("Submit your answer to Echo")
    }
}

// MARK: - GlassSingleLineAskField

/// Glass-carded NSTextField for single-line text input (the "text" kind).
///
/// - Height: ~32pt. Background: glass card. Focus ring: 1pt primary at 40% opacity.
/// - Return key submits; Esc is not intercepted.
struct GlassSingleLineAskField: View {

    @Binding var text: String
    let placeholder: String
    let onSubmit: () -> Void

    // isFocused is written by the NSTextField coordinator via the binding.
    @State private var isFocused: Bool = false

    var body: some View {
        SingleLineNSTextField(
            text: $text,
            placeholder: placeholder,
            isFocused: $isFocused,
            onSubmit: onSubmit
        )
        .frame(height: 32)
        .padding(.horizontal, EchoTokens.Spacing.sm)
        .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.default)
        .overlay(
            RoundedRectangle(cornerRadius: EchoTokens.Radius.default, style: .continuous)
                .strokeBorder(EchoTokens.Colors.primary.opacity(0.40), lineWidth: 1)
                .opacity(isFocused ? 1 : 0)
                .animation(.easeInOut(duration: 0.15), value: isFocused)
        )
        .frame(maxWidth: .infinity)
    }
}

// MARK: - SingleLineNSTextField (NSViewRepresentable)

/// NSTextField-backed single-line input. Delegate intercepts Return and tracks focus.
private struct SingleLineNSTextField: NSViewRepresentable {

    @Binding var text: String
    let placeholder: String
    @Binding var isFocused: Bool
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, isFocused: $isFocused, onSubmit: onSubmit)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.isBordered = false
        field.drawsBackground = false
        field.backgroundColor = .clear
        field.font = NSFont.systemFont(ofSize: 14, weight: .regular)
        field.isEditable = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilityLabel("Answer input")
        field.setAccessibilityRoleDescription("Single-line answer field. Press Return to submit.")
        context.coordinator.field = field
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        if field.stringValue != text {
            field.stringValue = text
        }
        field.placeholderString = placeholder
    }

    // MARK: Coordinator

    final class Coordinator: NSObject, NSTextFieldDelegate {
        @Binding var text: String
        @Binding var isFocused: Bool
        let onSubmit: () -> Void
        weak var field: NSTextField?

        init(text: Binding<String>, isFocused: Binding<Bool>, onSubmit: @escaping () -> Void) {
            _text = text
            _isFocused = isFocused
            self.onSubmit = onSubmit
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let f = obj.object as? NSTextField else { return }
            text = f.stringValue
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            isFocused = true
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            isFocused = false
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy selector: Selector
        ) -> Bool {
            // Return submits; Esc is not intercepted (the user must answer).
            if selector == #selector(NSResponder.insertNewline(_:)) {
                Task { @MainActor in self.onSubmit() }
                return true
            }
            return false
        }
    }
}

// MARK: - GlassMultilineAskField

/// Glass-carded NSTextView-backed multi-line input (the "multiline" kind).
///
/// - Min height: 60pt, max height: 200pt (auto-grows within range).
/// - Cmd+Return submits; plain Return inserts a newline.
/// - Esc is not intercepted.
struct GlassMultilineAskField: View {

    @Binding var text: String
    let placeholder: String
    let onCmdReturnSubmit: () -> Void

    @State private var isFocused: Bool = false

    var body: some View {
        MultilineNSTextView(
            text: $text,
            placeholder: placeholder,
            isFocused: $isFocused,
            onCmdReturnSubmit: onCmdReturnSubmit
        )
        .frame(minHeight: 60, maxHeight: 200)
        .padding(.horizontal, EchoTokens.Spacing.sm)
        .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.default)
        .overlay(
            RoundedRectangle(cornerRadius: EchoTokens.Radius.default, style: .continuous)
                .strokeBorder(EchoTokens.Colors.primary.opacity(0.40), lineWidth: 1)
                .opacity(isFocused ? 1 : 0)
                .animation(.easeInOut(duration: 0.15), value: isFocused)
        )
    }
}

// MARK: - MultilineNSTextView (NSViewRepresentable)

/// NSTextView-backed multi-line input. Auto-grows height (min 60pt, max 200pt).
/// Plain Return inserts a newline; Cmd+Return calls `onCmdReturnSubmit`.
private struct MultilineNSTextView: NSViewRepresentable {

    @Binding var text: String
    let placeholder: String
    @Binding var isFocused: Bool
    let onCmdReturnSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, isFocused: $isFocused, onCmdReturnSubmit: onCmdReturnSubmit)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else {
            return scrollView
        }
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.font = NSFont.systemFont(ofSize: 14, weight: .regular)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled  = false
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.isEditable = true
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.insertionPointColor = NSColor(EchoTokens.Colors.primary)
        textView.setAccessibilityLabel("Answer input")
        textView.setAccessibilityRoleDescription(
            "Multi-line answer field. Press Command Return to submit.")

        scrollView.hasVerticalScroller = false
        scrollView.backgroundColor = .clear
        scrollView.drawsBackground = false

        context.coordinator.textView = textView
        updateHeightConstraint(scrollView, lineCount: 1)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.string != text {
            textView.string = text
        }
        let lineCount = max(1, text.components(separatedBy: "\n").count)
        updateHeightConstraint(scrollView, lineCount: lineCount)
    }

    private func updateHeightConstraint(_ scrollView: NSScrollView, lineCount: Int) {
        let lineH: CGFloat = 18
        let minH:  CGFloat = 60
        let maxH:  CGFloat = 200
        let target = min(max(minH, CGFloat(lineCount) * lineH + 16), maxH)
        scrollView.hasVerticalScroller = target >= maxH
        if let c = scrollView.constraints.first(where: { $0.identifier == "askMultiH" }) {
            c.constant = target
        } else {
            let c = scrollView.heightAnchor.constraint(equalToConstant: target)
            c.identifier = "askMultiH"
            c.isActive = true
        }
    }

    // MARK: Coordinator

    final class Coordinator: NSObject, NSTextViewDelegate {
        @Binding var text: String
        @Binding var isFocused: Bool
        let onCmdReturnSubmit: () -> Void
        weak var textView: NSTextView?

        init(text: Binding<String>, isFocused: Binding<Bool>, onCmdReturnSubmit: @escaping () -> Void) {
            _text = text
            _isFocused = isFocused
            self.onCmdReturnSubmit = onCmdReturnSubmit
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            text = tv.string
        }

        func textDidBeginEditing(_ notification: Notification) {
            isFocused = true
        }

        func textDidEndEditing(_ notification: Notification) {
            isFocused = false
        }

        func textView(
            _ textView: NSTextView,
            doCommandBy selector: Selector
        ) -> Bool {
            // Cmd+Return submits; plain Return inserts newline (no interception).
            // Esc is NOT intercepted - the user must answer.
            if selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
                let event = NSApp.currentEvent
                if event?.modifierFlags.contains(.command) == true {
                    Task { @MainActor in self.onCmdReturnSubmit() }
                    return true
                }
            }
            return false
        }
    }
}

// MARK: - ChoiceButton

/// Full-width button for a single entry in the "choice" kind.
///
/// Default choice (or index-0 when no explicit default) uses primary-filled style.
/// Non-default choices use glass-card background with 1pt glassBorder.
/// Keyboard digit hints (1-6) are shown left of the label.
/// Height: 40pt. Hover state: slight opacity bump, no shadow.
struct ChoiceButton: View {

    let label: String
    /// Digit hint shown as a small chip (nil if beyond position 6).
    let keyHint: String?
    let isDefault: Bool
    let onTap: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button {
            onTap()
        } label: {
            HStack(spacing: EchoTokens.Spacing.sm) {
                if let hint = keyHint {
                    keyHintChip(hint)
                }

                Text(label)
                    .textStyle(.labelMd)
                    .foregroundStyle(
                        isDefault
                            ? EchoTokens.Colors.onPrimary
                            : EchoTokens.Colors.onSurface
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, EchoTokens.Spacing.md)
            .frame(height: 40)
            .background(
                choiceBackgroundColor,
                in: RoundedRectangle(cornerRadius: EchoTokens.Radius.default, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: EchoTokens.Radius.default, style: .continuous)
                    .strokeBorder(
                        isDefault
                            ? EchoTokens.Colors.primary
                            : EchoTokens.Colors.glassBorder,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { hovered in
            withAnimation(.easeOut(duration: 0.10)) {
                isHovered = hovered
            }
        }
        .accessibilityLabel("Answer: \(label)")
        .accessibilityHint(isDefault ? "Default choice. Press Return to select." : "")
    }

    // MARK: - Subviews

    @ViewBuilder
    private func keyHintChip(_ hint: String) -> some View {
        Text(hint)
            .textStyle(.labelMd)
            .foregroundStyle(
                isDefault
                    ? EchoTokens.Colors.onPrimary.opacity(0.75)
                    : EchoTokens.Colors.onSurfaceVariant
            )
            .frame(width: 18, height: 18)
            .background(
                isDefault
                    ? EchoTokens.Colors.onPrimary.opacity(0.15)
                    : EchoTokens.Colors.glassHighlight,
                in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm)
            )
    }

    private var choiceBackgroundColor: Color {
        if isDefault {
            return EchoTokens.Colors.primary.opacity(isHovered ? 0.82 : 1.0)
        } else {
            return EchoTokens.Colors.glassHighlight.opacity(isHovered ? 0.20 : 1.0)
        }
    }
}
