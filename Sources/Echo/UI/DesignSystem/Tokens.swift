/// UI/DesignSystem/Tokens.swift
/// Design token definitions for the Echo Luminous design system.
///
/// Sources of truth:
/// - DESIGN.md (Luminous macOS) for dark-mode values
/// - Light-mode glass tokens: glass-surface rgba(255,255,255,0.72),
///     glass-border rgba(0,0,0,0.10), glass-highlight rgba(0,0,0,0.04)
/// - DESIGN.md for corner radii and spacing scale
///
/// Adaptive colors use Color.adaptive(light:dark:) via a private extension.
/// Never reference Color.black or Color.white directly from UI code -
/// always go through a token here or Color.adaptive(light:dark:).

import SwiftUI

// MARK: - Color adaptive() helper
//
// NOTE: we previously declared `Color.init(light:dark:)` as an extension here,
// but MarkdownUI ships its own public `Color.init(light:dark:)` with a
// `@autoclosure () -> Color` signature. Because Swift overload resolution
// cannot disambiguate between the two when call sites use `Color(light:dark:)`
// directly, all Token references became ambiguous. Renamed to a named helper
// `Color.adaptive(light:dark:)` to eliminate the collision unambiguously.

extension Color {
    /// Adaptive color that switches between light and dark mode values.
    /// Use this instead of `Color(light:dark:)` - MarkdownUI exports a same-named
    /// initializer; ours is namespaced under `adaptive` to avoid the clash.
    static func adaptive(light lightColor: Color, dark darkColor: Color) -> Color {
        Color(NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(darkColor)
                : NSColor(lightColor)
        })
    }
}

// MARK: - Color Tokens

/// The full Luminous token palette.
/// All properties are static; reference as `EchoTokens.Colors.primary` etc.
public enum EchoTokens {

    public enum Colors {

        // MARK: - Glass surface tokens (adaptive)

        /// Main glass surface.
        /// Dark:  rgba(28, 28, 30, 0.75)   (from DESIGN.md)
        /// Light: rgba(255, 255, 255, 0.72) (light mode)
        public static let glassSurface = Color.adaptive(
            light: Color(red: 1.0, green: 1.0, blue: 1.0, opacity: 0.72),
            dark:  Color(red: 28/255, green: 28/255, blue: 30/255, opacity: 0.75)
        )

        /// Glass border / edge definition.
        /// Dark:  rgba(255, 255, 255, 0.12) (from DESIGN.md)
        /// Light: rgba(0, 0, 0, 0.10)        (light mode)
        public static let glassBorder = Color.adaptive(
            light: Color(red: 0, green: 0, blue: 0, opacity: 0.10),
            dark:  Color(red: 1.0, green: 1.0, blue: 1.0, opacity: 0.12)
        )

        /// Glass highlight / pressed / selected background.
        /// Dark:  rgba(255, 255, 255, 0.05) (from DESIGN.md)
        /// Light: rgba(0, 0, 0, 0.04)        (light mode)
        public static let glassHighlight = Color.adaptive(
            light: Color(red: 0, green: 0, blue: 0, opacity: 0.04),
            dark:  Color(red: 1.0, green: 1.0, blue: 1.0, opacity: 0.05)
        )

        // MARK: - Brand / Primary

        /// Primary brand blue for text, icons, accents.
        /// Dark:  #adc6ff (from DESIGN.md)
        /// Light: #005bc1 (inverse-primary, legible on white)
        public static let primary = Color.adaptive(
            light: Color(red: 0/255, green: 91/255, blue: 193/255),
            dark:  Color(red: 173/255, green: 198/255, blue: 255/255)
        )

        /// On-primary text (used inside solid primary-background buttons).
        /// Dark:  #002e69 (from DESIGN.md)
        /// Light: white
        public static let onPrimary = Color.adaptive(
            light: .white,
            dark:  Color(red: 0/255, green: 46/255, blue: 105/255)
        )

        /// Primary container (avatar / badge background).
        /// Dark:  #4b8eff
        /// Light: #005bc1 at 0.15 opacity handled at call site via `.opacity(0.15)`
        public static let primaryContainer = Color.adaptive(
            light: Color(red: 0/255, green: 91/255, blue: 193/255),
            dark:  Color(red: 75/255, green: 142/255, blue: 255/255)
        )

        /// On-primary-container icon/text.
        public static let onPrimaryContainer = Color.adaptive(
            light: .white,
            dark:  Color(red: 0/255, green: 40/255, blue: 92/255)
        )

        // MARK: - Surface tokens

        /// Main background surface (solid, behind glass layers).
        /// Dark:  #131315
        /// Light: system window background via NSColor
        public static let surface = Color.adaptive(
            light: Color(nsColor: .windowBackgroundColor),
            dark:  Color(red: 19/255, green: 19/255, blue: 21/255)
        )

        /// Highest-contrast on-surface text.
        /// Dark:  #e4e2e4
        /// Light: system label color
        public static let onSurface = Color.adaptive(
            light: Color(nsColor: .labelColor),
            dark:  Color(red: 228/255, green: 226/255, blue: 228/255)
        )

        /// Secondary on-surface text.
        /// Dark:  #c1c6d7
        /// Light: system secondary label
        public static let onSurfaceVariant = Color.adaptive(
            light: Color(nsColor: .secondaryLabelColor),
            dark:  Color(red: 193/255, green: 198/255, blue: 215/255)
        )

        // MARK: - User bubble

        /// User message bubble background.
        /// Dark:  #3e90ff (secondary-container)
        /// Light: system control accent at 0.85 opacity
        public static let userBubble = Color.adaptive(
            light: Color(nsColor: .controlAccentColor).opacity(0.85),
            dark:  Color(red: 62/255, green: 144/255, blue: 255/255)
        )

        /// On-user-bubble text.
        /// Dark:  #002957 (on-secondary-container)
        /// Light: white
        public static let onUserBubble = Color.adaptive(
            light: .white,
            dark:  Color(red: 0/255, green: 41/255, blue: 87/255)
        )

        // MARK: - Semantic

        /// System error / destructive red.
        /// Dark+Light: #FF453A (system-red, unchanged both modes)
        public static let systemRed = Color(red: 1.0, green: 0.271, blue: 0.227)

        /// System success green.
        /// Dark+Light: #32D74B (system-green, unchanged both modes)
        public static let systemGreen = Color(red: 0.196, green: 0.843, blue: 0.294)

        /// System warning orange.
        /// Dark+Light: #FF9F0A (system-orange, unchanged both modes)
        public static let systemOrange = Color(red: 1.0, green: 0.624, blue: 0.039)

        /// Outline / separator.
        public static let outline = Color.adaptive(
            light: Color(nsColor: .separatorColor),
            dark:  Color(red: 139/255, green: 144/255, blue: 160/255)
        )

        // MARK: - Radial gradient accent (main content area background)

        /// The top-right radial gradient start color for the main content area.
        /// rgba(0, 91, 193, 0.10) - same value both modes, very subtle.
        public static let bgGradientTint = Color(red: 0/255, green: 91/255, blue: 193/255, opacity: 0.10)

        // MARK: - Additive overlay tokens

        /// Additive shimmer highlight used in the welcome logo tile animation.
        /// White at 0.06 opacity - identical in light and dark because it is a
        /// purely additive overlay, not a surface color. Never reference
        /// Color.white directly from UI code; use this token instead.
        public static let shimmerHighlight = Color(red: 1, green: 1, blue: 1, opacity: 0.06)
    }

    // MARK: - Spacing

    public enum Spacing {
        /// 4pt
        public static let xs:  CGFloat = 4
        /// 8pt
        public static let sm:  CGFloat = 8
        /// 16pt
        public static let md:  CGFloat = 16
        /// 24pt
        public static let lg:  CGFloat = 24
        /// 32pt
        public static let xl:  CGFloat = 32
    }

    // MARK: - Corner radii

    public enum Radius {
        /// 4pt - micro elements
        public static let sm:      CGFloat = 4
        /// 8pt - buttons, inputs (DEFAULT from DESIGN.md rounded.DEFAULT = 0.5rem)
        public static let `default`: CGFloat = 8
        /// 12pt - cards
        public static let md:      CGFloat = 12
        /// 16pt - larger cards, primary containers
        public static let lg:      CGFloat = 16
        /// 24pt - input bar, popovers (DESIGN.md rounded.xl = 1.5rem)
        public static let xl:      CGFloat = 24
        /// 9999pt - pill/full-round
        public static let full:    CGFloat = 9999

        /// 20pt - welcome logo tile glass card
        public static let logo:     CGFloat = 20
        /// 36pt - welcome logo tile ambient glow shape
        public static let logoGlow: CGFloat = 36
    }
}
