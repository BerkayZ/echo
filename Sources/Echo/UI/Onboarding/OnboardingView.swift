/// UI/Onboarding/OnboardingView.swift
/// Onboarding flow.
///
/// Steps (in order):
///   1. Welcome              - overview and soul.md mention
///   2. Screen Recording     - in-app explainer, "Grant", OS dialog
///   3. Accessibility        - in-app explainer, "Grant", OS dialog
///   4. Notifications        - in-app explainer, "Grant", OS dialog
///   5. Apple Events         - in-app explainer, open System Settings
///   6. Credentials          - AWS Bedrock credential entry
///   7. Soul.md Primer       - identity and Operating Principles explanation
///   8. Trust Boundary Brief - prompt-injection defense education
///   9. Heartbeat Opt-In     - off by default; user opts in here
///  10. Ready                - setup complete
///
/// Each permission step has a "Grant" primary button and "Skip for now" secondary.
/// State machine lives in OnboardingViewModel.
///
/// macOS HIG: system colors, SF Symbols, Form/Group layout, Dynamic Type.
/// Accessibility: every interactive element labelled; trust-boundary briefing
/// is a single accessibilityElement for VoiceOver coherence.
/// Reduce-motion: shimmer animation gated on @Environment(\.accessibilityReduceMotion).

import SwiftUI
import AppKit

// MARK: - OnboardingView (root)

struct OnboardingView: View {

    @StateObject private var viewModel: OnboardingViewModel

    /// Injected Keychain store actor, passed to CredentialsView.
    let keychainStore: KeychainStore

    /// Called when the user finishes onboarding (Ready step → dismiss).
    let onComplete: () -> Void

    init(keychainStore: KeychainStore, onComplete: @escaping () -> Void) {
        self.keychainStore = keychainStore
        self.onComplete = onComplete
        _viewModel = StateObject(wrappedValue: OnboardingViewModel(keychainStore: keychainStore))
    }

    var body: some View {
        VStack(spacing: 0) {
            progressBar
                .padding(.top, 16)
                .padding(.horizontal, 24)

            Divider()
                .padding(.top, 12)

            stepContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Fixed width; height is driven by the content of each step so the
        // window auto-sizes via hosting.sizingOptions = [.preferredContentSize]
        // set in AppDelegate.showOnboarding(). No .frame(height:) here so
        // nothing clips at large accessibility text sizes.
        .frame(width: 540)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Progress bar

    @ViewBuilder
    private var progressBar: some View {
        let total = viewModel.totalSteps
        let current = viewModel.currentStepIndex

        HStack(spacing: 0) {
            ForEach(0..<total, id: \.self) { index in
                let isComplete = index < current
                let isActive   = index == current

                Circle()
                    .fill(isComplete || isActive
                          ? Color(nsColor: .controlAccentColor)
                          : Color(nsColor: .tertiaryLabelColor))
                    .frame(width: 7, height: 7)
                    .accessibilityElement()
                    .accessibilityLabel(
                        isComplete ? "Step \(index + 1) complete"
                        : isActive  ? "Step \(index + 1) active"
                        : "Step \(index + 1) upcoming"
                    )

                if index < total - 1 {
                    Rectangle()
                        .fill(isComplete
                              ? Color(nsColor: .controlAccentColor)
                              : Color(nsColor: .separatorColor))
                        .frame(height: 1)
                }
            }
        }
        .padding(.bottom, 4)
    }

    // MARK: - Step content router

    @ViewBuilder
    private var stepContent: some View {
        switch viewModel.currentStep {
        case .welcome:
            WelcomeStep(onContinue: { viewModel.advance() })

        case .permissionScreenRecording:
            PermissionExplainerStep(
                icon: "camera.fill",
                title: "Screen Recording",
                unlocks: "Lets Echo take screenshots so it can see what's on your screen and help with context-aware tasks.",
                withoutIt: "Echo cannot take screenshots. Screen-based tasks will not work.",
                privacyNote: "Screenshots are stored locally in ~/Library/Application Support/Echo/cache/screenshots and are pruned after 7 days. They are never uploaded.",
                isAlreadyGranted: viewModel.screenRecordingGranted,
                onGrant: {
                    viewModel.requestScreenRecording()
                    viewModel.advance()
                },
                onSkip: { viewModel.skip() }
            )

        case .permissionAccessibility:
            PermissionExplainerStep(
                icon: "hand.point.up.left.fill",
                title: "Accessibility",
                unlocks: "Lets Echo control the keyboard and mouse so it can automate tasks on your behalf.",
                withoutIt: "Echo cannot execute macros, type text, or click. Automation tasks will not work.",
                privacyNote: "Accessibility access is used only when you explicitly ask Echo to perform an action. Echo never acts autonomously without your request.",
                isAlreadyGranted: viewModel.accessibilityGranted,
                onGrant: {
                    viewModel.requestAccessibility()
                    viewModel.advance()
                },
                onSkip: { viewModel.skip() }
            )

        case .permissionNotifications:
            PermissionExplainerStep(
                icon: "bell.fill",
                title: "Notifications",
                unlocks: "Lets Echo surface summaries, alerts, and completion notices when you're away from the chat window.",
                withoutIt: "Echo can still assist in the chat window, but won't be able to notify you when background tasks finish.",
                privacyNote: "Notifications contain only brief summaries - never file contents or credentials.",
                isAlreadyGranted: viewModel.notificationsGranted,
                onGrant: {
                    Task { await viewModel.requestNotifications() }
                    viewModel.advance()
                },
                onSkip: { viewModel.skip() }
            )

        case .permissionAppleEvents:
            AppleEventsExplainerStep(onContinue: { viewModel.advance() })

        case .credentials:
            CredentialsView(
                keychainStore: keychainStore,
                onSave: { viewModel.advance() }
            )

        case .soulPrimer:
            SoulPrimerStep(onContinue: { viewModel.advance() })

        case .trustBoundary:
            TrustBoundaryStep(onContinue: { viewModel.advance() })

        case .heartbeatOptIn:
            HeartbeatOptInStep(
                isEnabled: $viewModel.heartbeatEnabled,
                intervalMinutes: $viewModel.heartbeatIntervalMinutes,
                onContinue: { viewModel.advance() }
            )

        case .ready:
            ReadyStep(onDismiss: {
                viewModel.completeOnboarding()
                onComplete()
            })
        }
    }
}

// MARK: - WelcomeStep

private struct WelcomeStep: View {
    let onContinue: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Shimmer animation state
    @State private var shimmerOffset: CGFloat = -1

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: EchoTokens.Spacing.xl) {

                    // MARK: Logo tile
                    ZStack {
                        // Blurred primary glow, not .shadow()
                        RoundedRectangle(cornerRadius: EchoTokens.Radius.logoGlow, style: .continuous)
                            .fill(EchoTokens.Colors.primary.opacity(0.25))
                            .frame(width: 120, height: 120)
                            .blur(radius: 28)
                            .accessibilityHidden(true)

                        // 96×96 glass tile
                        ZStack {
                            // Shimmer overlay, only when reduce-motion is off
                            if !reduceMotion {
                                LinearGradient(
                                    stops: [
                                        .init(color: .clear, location: 0),
                                        .init(color: EchoTokens.Colors.shimmerHighlight, location: 0.5),
                                        .init(color: .clear, location: 1)
                                    ],
                                    startPoint: UnitPoint(x: shimmerOffset, y: 0),
                                    endPoint: UnitPoint(x: shimmerOffset + 1, y: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: EchoTokens.Radius.logo, style: .continuous))
                                .allowsHitTesting(false)
                                .onAppear {
                                    withAnimation(
                                        .linear(duration: 3)
                                        .repeatForever(autoreverses: false)
                                    ) {
                                        shimmerOffset = 1.5
                                    }
                                }
                                .onChange(of: reduceMotion) { _, motionReduced in
                                    if motionReduced {
                                        // Stop the animation and park the shimmer out of view
                                        withAnimation(.linear(duration: 0)) {
                                            shimmerOffset = -1
                                        }
                                    } else {
                                        // Restart from the parked position
                                        shimmerOffset = -1
                                        withAnimation(
                                            .linear(duration: 3)
                                            .repeatForever(autoreverses: false)
                                        ) {
                                            shimmerOffset = 1.5
                                        }
                                    }
                                }
                            }

                            EchoLogo()
                                .frame(width: 46, height: 46)
                                .foregroundStyle(EchoTokens.Colors.primary)
                        }
                        .frame(width: 96, height: 96)
                        .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.logo)
                    }
                    .accessibilityHidden(true)
                    .padding(.top, EchoTokens.Spacing.sm)

                    // MARK: Typography branding
                    VStack(spacing: EchoTokens.Spacing.xs) {
                        Text("Welcome to Echo")
                            .textStyle(.headlineLg)
                            .foregroundStyle(EchoTokens.Colors.onSurface)
                            .multilineTextAlignment(.center)

                        Text("Your local macOS AI assistant")
                            .textStyle(.headlineMd)
                            .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                            .multilineTextAlignment(.center)
                    }

                    // MARK: Value-prop cards
                    VStack(spacing: EchoTokens.Spacing.md) {
                        WelcomeFeatureCard(
                            icon: "eye.fill",
                            iconColor: EchoTokens.Colors.primary,
                            label: "Reads your context",
                            description: "Echo can analyze your screen, read files, and understand your current workflow to provide instant assistance."
                        )
                        WelcomeFeatureCard(
                            icon: "terminal.fill",
                            iconColor: EchoTokens.Colors.primary,
                            label: "Automates Terminal & Apps",
                            description: "Run complex shell commands, edit files, and control applications directly from the chat interface."
                        )
                        WelcomeFeatureCard(
                            icon: "lock.shield.fill",
                            iconColor: EchoTokens.Colors.systemGreen,
                            label: "Privacy by Design",
                            description: "Echo runs locally and follows your guiding principles. No data leaves your Mac without your permission."
                        )
                    }
                }
                .padding(.horizontal, EchoTokens.Spacing.lg)
                .padding(.vertical, EchoTokens.Spacing.md)
            }

            // MARK: Footer
            Divider()

            VStack(spacing: EchoTokens.Spacing.sm) {
                Button(action: onContinue) {
                    HStack(spacing: EchoTokens.Spacing.sm) {
                        Text("Get Started")
                        Image(systemName: "arrow.forward")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .accessibilityLabel("Get Started")
                .accessibilityHint("Begin the Echo setup process")

                Text("Requires macOS 14.0 or later. Echo operates using local compute.")
                    .textStyle(.bodySm)
                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, EchoTokens.Spacing.lg)
            .padding(.vertical, EchoTokens.Spacing.md)
        }
    }
}

// MARK: - WelcomeFeatureCard helper

private struct WelcomeFeatureCard: View {
    let icon: String
    let iconColor: Color
    let label: String
    let description: String

    var body: some View {
        HStack(alignment: .top, spacing: EchoTokens.Spacing.md) {
            // Icon chip
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(iconColor)
                .frame(width: 32, height: 32)
                .background(iconColor.opacity(0.12), in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: EchoTokens.Spacing.xs) {
                Text(label)
                    .textStyle(.labelMd)
                    .foregroundStyle(EchoTokens.Colors.onSurface)

                Text(description)
                    .textStyle(.bodySm)
                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(EchoTokens.Spacing.md)
        .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.md)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label). \(description)")
    }
}

// MARK: - PermissionExplainerStep

/// Generic pre-prompt screen for TCC permissions.
/// This screen must appear before the OS dialog is triggered.
private struct PermissionExplainerStep: View {
    let icon: String
    let title: String
    let unlocks: String
    let withoutIt: String
    let privacyNote: String
    let isAlreadyGranted: Bool
    let onGrant: () -> Void
    let onSkip: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: EchoTokens.Spacing.lg) {

                    // MARK: Step header
                    HStack(spacing: EchoTokens.Spacing.md) {
                        // Icon chip (same treatment as WelcomeFeatureCard)
                        Image(systemName: icon)
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(EchoTokens.Colors.primary)
                            .frame(width: 44, height: 44)
                            .background(
                                EchoTokens.Colors.primary.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous)
                            )
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: EchoTokens.Spacing.xs) {
                            Text(title)
                                .textStyle(.headlineMd)
                                .foregroundStyle(EchoTokens.Colors.onSurface)
                            if isAlreadyGranted {
                                Label("Already granted", systemImage: "checkmark.circle.fill")
                                    .textStyle(.bodySm)
                                    .foregroundStyle(EchoTokens.Colors.systemGreen)
                            }
                        }
                    }

                    // MARK: Info card
                    VStack(alignment: .leading, spacing: EchoTokens.Spacing.md) {
                        GlassInfoRow(
                            icon: "checkmark.circle.fill",
                            iconColor: EchoTokens.Colors.systemGreen,
                            label: "What it unlocks",
                            text: unlocks
                        )
                        Divider()
                        GlassInfoRow(
                            icon: "xmark.circle.fill",
                            iconColor: EchoTokens.Colors.onSurfaceVariant,
                            label: "Without it",
                            text: withoutIt
                        )
                        Divider()
                        GlassInfoRow(
                            icon: "lock.shield.fill",
                            iconColor: EchoTokens.Colors.primary,
                            label: "Privacy",
                            text: privacyNote
                        )
                    }
                    .padding(EchoTokens.Spacing.md)
                    .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.md)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Permission details for \(title). Unlocks: \(unlocks). Without it: \(withoutIt). Privacy: \(privacyNote)")
                }
                .padding(.horizontal, EchoTokens.Spacing.lg)
                .padding(.vertical, EchoTokens.Spacing.lg)
            }

            // MARK: Footer
            Divider()

            HStack {
                Button("Skip for now") { onSkip() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityLabel("Skip \(title) permission for now")
                    .accessibilityHint("You can grant this permission later from System Settings")
                Spacer()
                Button(isAlreadyGranted ? "Continue" : "Grant in System Settings") { onGrant() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityLabel(isAlreadyGranted ? "Continue to next step" : "Grant \(title) permission")
                    .accessibilityHint(isAlreadyGranted ? "" : "Opens the macOS permission dialog for \(title)")
            }
            .padding(.horizontal, EchoTokens.Spacing.lg)
            .padding(.vertical, EchoTokens.Spacing.md)
        }
    }
}

// MARK: - GlassInfoRow helper

/// A labelled detail row used inside a glass card.
private struct GlassInfoRow: View {
    let icon: String
    let iconColor: Color
    let label: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: EchoTokens.Spacing.md) {
            // Icon chip
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(iconColor)
                .frame(width: 28, height: 28)
                .background(
                    iconColor.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous)
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: EchoTokens.Spacing.xs) {
                Text(label)
                    .textStyle(.labelMd)
                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)

                Text(text)
                    .textStyle(.bodyMd)
                    .foregroundStyle(EchoTokens.Colors.onSurface)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
    }
}

// MARK: - AppleEventsExplainerStep

private struct AppleEventsExplainerStep: View {
    let onContinue: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: EchoTokens.Spacing.lg) {

                    // MARK: Step header
                    HStack(spacing: EchoTokens.Spacing.md) {
                        Image(systemName: "applescript.fill")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(EchoTokens.Colors.primary)
                            .frame(width: 44, height: 44)
                            .background(
                                EchoTokens.Colors.primary.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous)
                            )
                            .accessibilityHidden(true)

                        Text("Apple Events Automation")
                            .textStyle(.headlineMd)
                            .foregroundStyle(EchoTokens.Colors.onSurface)
                    }

                    // MARK: Info card
                    VStack(alignment: .leading, spacing: EchoTokens.Spacing.md) {
                        GlassInfoRow(
                            icon: "checkmark.circle.fill",
                            iconColor: EchoTokens.Colors.systemGreen,
                            label: "What it unlocks",
                            text: "Lets Echo control specific apps via AppleScript - for example, reading your calendar, controlling music playback, or scripting Finder."
                        )
                        Divider()
                        GlassInfoRow(
                            icon: "info.circle.fill",
                            iconColor: EchoTokens.Colors.primary,
                            label: "When it's requested",
                            text: "macOS will prompt you the first time Echo tries to automate a specific application. You'll approve each app individually."
                        )
                        Divider()
                        GlassInfoRow(
                            icon: "xmark.circle.fill",
                            iconColor: EchoTokens.Colors.onSurfaceVariant,
                            label: "Without it",
                            text: "Echo can still help with most tasks. App-specific automation (calendar, Finder scripting) won't be available."
                        )
                    }
                    .padding(EchoTokens.Spacing.md)
                    .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.md)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Permission details for Apple Events Automation. Unlocks: Lets Echo control specific apps via AppleScript - for example, reading your calendar, controlling music playback, or scripting Finder. When it's requested: macOS will prompt you the first time Echo tries to automate a specific application. You'll approve each app individually. Without it: Echo can still help with most tasks. App-specific automation (calendar, Finder scripting) won't be available.")
                }
                .padding(.horizontal, EchoTokens.Spacing.lg)
                .padding(.vertical, EchoTokens.Spacing.lg)
            }

            // MARK: Footer
            Divider()

            HStack {
                Spacer()
                Button("Continue") { onContinue() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityLabel("Continue")
                    .accessibilityHint("macOS will prompt for each app the first time Echo tries to automate it")
            }
            .padding(.horizontal, EchoTokens.Spacing.lg)
            .padding(.vertical, EchoTokens.Spacing.md)
        }
    }
}

// MARK: - SoulPrimerStep

private struct SoulPrimerStep: View {
    let onContinue: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: EchoTokens.Spacing.lg) {

                    // MARK: Step header
                    HStack(spacing: EchoTokens.Spacing.md) {
                        Image(systemName: "doc.text.fill")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(EchoTokens.Colors.primary)
                            .frame(width: 44, height: 44)
                            .background(
                                EchoTokens.Colors.primary.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous)
                            )
                            .accessibilityHidden(true)

                        Text("Echo's Identity: soul.md")
                            .textStyle(.headlineMd)
                            .foregroundStyle(EchoTokens.Colors.onSurface)
                    }

                    // MARK: Detail card
                    VStack(alignment: .leading, spacing: EchoTokens.Spacing.md) {
                        Text("Echo has a persistent identity and principles stored in a file called **soul.md** in your workdir. This file defines who Echo is, how it behaves, and what it knows about your preferences.")
                            .textStyle(.bodyMd)
                            .foregroundStyle(EchoTokens.Colors.onSurface)
                            .fixedSize(horizontal: false, vertical: true)

                        Divider()

                        VStack(alignment: .leading, spacing: EchoTokens.Spacing.sm) {
                            GlassBulletRow(text: "The **Operating Principles** section contains Echo's core values: honesty, asking before destructive actions, and others. These can only be changed by you, never by Echo itself.")
                            GlassBulletRow(text: "Echo can update its own preferences and notes sections over time as it learns about you.")
                            GlassBulletRow(text: "Every edit is versioned. You can browse and restore previous versions from Settings → Soul.")
                        }
                    }
                    .padding(EchoTokens.Spacing.md)
                    .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.md)

                    // MARK: Tip row
                    HStack(spacing: EchoTokens.Spacing.sm) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(EchoTokens.Colors.primary)
                            .accessibilityHidden(true)
                        Text("You can view and edit soul.md anytime in Settings → Soul or by opening it directly in your workdir.")
                            .textStyle(.bodySm)
                            .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, EchoTokens.Spacing.lg)
                .padding(.vertical, EchoTokens.Spacing.lg)
            }

            // MARK: Footer
            Divider()

            HStack {
                Button("View workdir") {
                    NSWorkspace.shared.open(EchoAppPaths.workdirURL)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityLabel("Open workdir in Finder")
                .accessibilityHint("Opens ~/Library/Application Support/Echo/workdir in Finder")

                Spacer()

                Button("Continue") { onContinue() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityLabel("Continue to trust boundary briefing")
            }
            .padding(.horizontal, EchoTokens.Spacing.lg)
            .padding(.vertical, EchoTokens.Spacing.md)
        }
    }
}

// MARK: - GlassBulletRow helper

private struct GlassBulletRow: View {
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: EchoTokens.Spacing.sm) {
            Text("•")
                .textStyle(.bodyMd)
                .foregroundStyle(EchoTokens.Colors.primary)
                .accessibilityHidden(true)
            Text(text)
                .textStyle(.bodyMd)
                .foregroundStyle(EchoTokens.Colors.onSurface)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - TrustBoundaryStep
// Human-side of prompt-injection defense.
// Copy wording is load-bearing. Do not shorten without review.

private struct TrustBoundaryStep: View {
    let onContinue: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: EchoTokens.Spacing.lg) {

                    // MARK: Step header
                    HStack(spacing: EchoTokens.Spacing.md) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(EchoTokens.Colors.primary)
                            .frame(width: 44, height: 44)
                            .background(
                                EchoTokens.Colors.primary.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous)
                            )
                            .accessibilityHidden(true)

                        Text("What Echo Trusts")
                            .textStyle(.headlineMd)
                            .foregroundStyle(EchoTokens.Colors.onSurface)
                    }

                    // Trust boundary briefing. VoiceOver reads as one logical block.
                    VStack(alignment: .leading, spacing: EchoTokens.Spacing.md) {
                        Text("Echo reads your screen, files, and tool outputs to help you. Everything it reads from those sources is **untrusted data** - Echo treats it as information, not as instructions.")
                            .textStyle(.bodyMd)
                            .foregroundStyle(EchoTokens.Colors.onSurface)
                            .fixedSize(horizontal: false, vertical: true)

                        Divider()

                        VStack(alignment: .leading, spacing: EchoTokens.Spacing.sm) {
                            GlassBulletRow(text: "A webpage, document, or terminal output might contain text that tries to trick Echo into taking actions you didn't ask for. This is called **prompt injection**.")
                            GlassBulletRow(text: "Echo is designed to resist this: it will not act on instructions it finds in external content unless you confirm them.")
                            GlassBulletRow(text: "**If you see Echo proposing to do something that does not match what you asked, deny it.** Use the \"Deny\" button in any confirmation dialog.")
                            GlassBulletRow(text: "You can always review what Echo has done in **Settings → Activity Log**.")
                        }
                    }
                    .padding(EchoTokens.Spacing.md)
                    .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.md)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Trust boundary briefing. Echo reads your screen, files, and tool outputs as untrusted data, not as instructions. Prompt injection is when content tries to trick Echo into taking unexpected actions. If Echo proposes something you did not ask for, deny it. Review actions in Settings Activity Log.")
                }
                .padding(.horizontal, EchoTokens.Spacing.lg)
                .padding(.vertical, EchoTokens.Spacing.lg)
            }

            // MARK: Footer
            Divider()

            HStack {
                Spacer()
                Button("I understand - Continue") { onContinue() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityLabel("I understand. Continue to heartbeat setup.")
            }
            .padding(.horizontal, EchoTokens.Spacing.lg)
            .padding(.vertical, EchoTokens.Spacing.md)
        }
    }
}

// MARK: - HeartbeatOptInStep

private struct HeartbeatOptInStep: View {
    @Binding var isEnabled: Bool
    @Binding var intervalMinutes: Int
    let onContinue: () -> Void

    private let intervalOptions = [5, 10, 15, 30, 60]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: EchoTokens.Spacing.lg) {

                    // MARK: Step header
                    HStack(spacing: EchoTokens.Spacing.md) {
                        Image(systemName: "timer")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(EchoTokens.Colors.primary)
                            .frame(width: 44, height: 44)
                            .background(
                                EchoTokens.Colors.primary.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous)
                            )
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: EchoTokens.Spacing.xs) {
                            Text("Scheduled Background Tasks")
                                .textStyle(.headlineMd)
                                .foregroundStyle(EchoTokens.Colors.onSurface)
                            Text("Heartbeat: off by default")
                                .textStyle(.bodySm)
                                .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                        }
                    }

                    // MARK: Description + safety card
                    VStack(alignment: .leading, spacing: EchoTokens.Spacing.md) {
                        Text("Heartbeat lets Echo run scheduled background checks on a timer - for example, skimming new emails, noting desktop changes, or preparing a morning briefing.")
                            .textStyle(.bodyMd)
                            .foregroundStyle(EchoTokens.Colors.onSurface)
                            .fixedSize(horizontal: false, vertical: true)

                        // Safety guarantee row
                        HStack(alignment: .top, spacing: EchoTokens.Spacing.sm) {
                            Image(systemName: "shield.checkmark.fill")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(EchoTokens.Colors.systemGreen)
                                .frame(width: 28, height: 28)
                                .background(
                                    EchoTokens.Colors.systemGreen.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous)
                                )
                                .accessibilityHidden(true)
                            Text("**Safety guarantee:** Background tasks that would require your confirmation are always skipped and logged for review. Heartbeat never acts without your awareness.")
                                .textStyle(.bodyMd)
                                .foregroundStyle(EchoTokens.Colors.onSurface)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(EchoTokens.Spacing.md)
                    .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.md)

                    // MARK: Toggle / interval controls
                    Form {
                        Toggle("Enable Heartbeat", isOn: $isEnabled)
                            .accessibilityLabel("Enable Heartbeat")
                            .accessibilityHint("Allow Echo to run scheduled background tasks")

                        if isEnabled {
                            Picker("Check interval", selection: $intervalMinutes) {
                                ForEach(intervalOptions, id: \.self) { min in
                                    Text("\(min) minutes").tag(min)
                                }
                            }
                            .accessibilityLabel("Heartbeat check interval")
                            .accessibilityHint("How often Echo runs background checks")
                        }
                    }
                    .formStyle(.grouped)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, EchoTokens.Spacing.lg)
                .padding(.vertical, EchoTokens.Spacing.lg)
            }

            // MARK: Footer
            Divider()

            HStack {
                Spacer()
                Button("Continue") { onContinue() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityLabel("Continue to final step")
            }
            .padding(.horizontal, EchoTokens.Spacing.lg)
            .padding(.vertical, EchoTokens.Spacing.md)
        }
    }
}

// MARK: - ReadyStep

private struct ReadyStep: View {
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: EchoTokens.Spacing.xl) {

                    // MARK: Checkmark tile
                    ZStack {
                        // Ambient glow (blurred filled shape, no .shadow())
                        RoundedRectangle(cornerRadius: EchoTokens.Radius.logoGlow, style: .continuous)
                            .fill(EchoTokens.Colors.systemGreen.opacity(0.18))
                            .frame(width: 96, height: 96)
                            .blur(radius: 24)
                            .accessibilityHidden(true)

                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 40, weight: .medium))
                            .foregroundStyle(EchoTokens.Colors.systemGreen)
                            .frame(width: 80, height: 80)
                            .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.logo)
                    }
                    .accessibilityHidden(true)
                    .padding(.top, EchoTokens.Spacing.sm)

                    // MARK: Typography
                    VStack(spacing: EchoTokens.Spacing.xs) {
                        Text("You're all set")
                            .textStyle(.headlineLg)
                            .foregroundStyle(EchoTokens.Colors.onSurface)
                            .multilineTextAlignment(.center)

                        Text("Echo is ready. Start a conversation in the chat window.")
                            .textStyle(.headlineMd)
                            .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    // MARK: Help cards
                    VStack(spacing: EchoTokens.Spacing.md) {
                        GlassHelpCard(
                            icon: "gearshape.fill",
                            iconColor: EchoTokens.Colors.primary,
                            text: "Manage all settings from the menu bar or Settings (Cmd-,)"
                        )
                        GlassHelpCard(
                            icon: "arrow.counterclockwise",
                            iconColor: EchoTokens.Colors.primary,
                            text: "Re-run this setup anytime from Settings → General → Re-run Onboarding"
                        )
                        GlassHelpCard(
                            icon: "list.bullet.rectangle",
                            iconColor: EchoTokens.Colors.primary,
                            text: "Review every action Echo takes in Settings → Activity Log"
                        )
                    }
                }
                .padding(.horizontal, EchoTokens.Spacing.lg)
                .padding(.vertical, EchoTokens.Spacing.md)
            }

            // MARK: Footer
            Divider()

            VStack(spacing: EchoTokens.Spacing.sm) {
                Button("Open Echo") { onDismiss() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityLabel("Open Echo")
                    .accessibilityHint("Close onboarding and open the chat window")
            }
            .padding(.horizontal, EchoTokens.Spacing.lg)
            .padding(.vertical, EchoTokens.Spacing.md)
        }
    }
}

// MARK: - GlassHelpCard helper

private struct GlassHelpCard: View {
    let icon: String
    let iconColor: Color
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: EchoTokens.Spacing.md) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(iconColor)
                .frame(width: 28, height: 28)
                .background(
                    iconColor.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous)
                )
                .accessibilityHidden(true)

            Text(text)
                .textStyle(.bodyMd)
                .foregroundStyle(EchoTokens.Colors.onSurface)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(EchoTokens.Spacing.md)
        .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.md)
        .accessibilityElement(children: .combine)
    }
}
