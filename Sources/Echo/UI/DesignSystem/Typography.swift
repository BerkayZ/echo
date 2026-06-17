/// UI/DesignSystem/Typography.swift
/// Type-scale definitions for the Luminous design system.
///
/// Font strategy:
///   Inter is NOT bundled in the Echo app bundle. macOS ships San Francisco (SF Pro),
///   not Inter. Rather than requiring a font bundle (adds ~300 KB and licensing scrutiny),
///   all Inter sizes/weights are mapped to `.system(size:weight:design:)` with `.default`
///   design, which renders SF Pro - visually very close to Inter at the sizes DESIGN.md
///   specifies. This is consistent with SPEC.md §1.2 "native feel."
///
///   JetBrains Mono IS bundled via the app's Assets if present; if not found at runtime,
///   we fall back to `.system(size:weight:design:.monospaced)`. The check happens once.
///
/// Usage:
///   Text("Hello").textStyle(.headlineLg)
///   Text("Code").textStyle(.monoMd)

import SwiftUI

// MARK: - Type style enum

public enum EchoTypeStyle {
    case headlineLg   // 28/700/-0.02em → Inter-equivalent
    case headlineMd   // 20/600/-0.01em
    case bodyLg       // 16/400
    case bodyMd       // 14/400
    case bodySm       // 12/400
    case labelMd      // 13/500/+0.01em
    case monoMd       // 13/400 JetBrainsMono or system mono
}

// MARK: - Font factory

extension EchoTypeStyle {
    /// Returns the SwiftUI Font for this style.
    public var font: Font {
        switch self {
        case .headlineLg:
            return .system(size: 28, weight: .bold, design: .default)
                .leading(.tight)
        case .headlineMd:
            return .system(size: 20, weight: .semibold, design: .default)
        case .bodyLg:
            return .system(size: 16, weight: .regular, design: .default)
        case .bodyMd:
            return .system(size: 14, weight: .regular, design: .default)
        case .bodySm:
            return .system(size: 12, weight: .regular, design: .default)
        case .labelMd:
            return .system(size: 13, weight: .medium, design: .default)
        case .monoMd:
            // Prefer JetBrainsMono if available, otherwise monospaced system font.
            if let _ = NSFont(name: "JetBrainsMono-Regular", size: 13) {
                return .custom("JetBrainsMono-Regular", size: 13)
            }
            return .system(size: 13, weight: .regular, design: .monospaced)
        }
    }

    /// Line height expressed as a relative multiplier for `.lineSpacing` (approx).
    /// SwiftUI does not expose raw leading directly; these values are used to
    /// set `.lineSpacing()` = (lineHeightPx - fontSize) so total rhythm matches DESIGN.md.
    public var lineSpacing: CGFloat {
        switch self {
        case .headlineLg: return 34 - 28  // +6pt
        case .headlineMd: return 26 - 20  // +6pt
        case .bodyLg:     return 24 - 16  // +8pt
        case .bodyMd:     return 20 - 14  // +6pt
        case .bodySm:     return 16 - 12  // +4pt
        case .labelMd:    return 18 - 13  // +5pt
        case .monoMd:     return 20 - 13  // +7pt
        }
    }
}

// MARK: - View modifier

private struct TypeStyleModifier: ViewModifier {
    let style: EchoTypeStyle

    func body(content: Content) -> some View {
        content
            .font(style.font)
            .lineSpacing(style.lineSpacing)
    }
}

extension View {
    /// Apply a Luminous type style.
    public func textStyle(_ style: EchoTypeStyle) -> some View {
        self.modifier(TypeStyleModifier(style: style))
    }
}
