/// UI/DesignSystem/Glass.swift
/// Glass material view modifiers for the Luminous elevation system.
///
/// Elevation tiers:
///   .base - main window / sidebar surface (Tier 1)
///   .card - nested cards / artifacts (Tier 2)
///   .popover - menus / sheets (Tier 3)
///
/// Usage:
///   someView.glassMaterial()                  // default tier (.base)
///   someView.glassMaterial(tier: .card)       // card tier
///   someView.glassMaterial(tier: .popover)    // popover tier
///
/// Shadow discipline:
///   No .shadow() anywhere in this file except .actionGateGlow(),
///   which is reserved for ActionGate confirm sheets.
///
/// Reduce-motion and reduce-transparency:
///   When Accessibility > Reduce Transparency is ON, .ultraThinMaterial
///   degrades gracefully to a solid surface - SwiftUI handles this
///   automatically. No explicit check needed here.

import SwiftUI

// MARK: - Glass tier

public enum GlassTier {
    /// Tier 1: main window background, sidebar.
    case base
    /// Tier 2: nested cards, artifact containers.
    case card
    /// Tier 3: popovers, context menus, floating sheets.
    case popover
}

// MARK: - glassMaterial() modifier

private struct GlassMaterialModifier: ViewModifier {
    let tier: GlassTier

    func body(content: Content) -> some View {
        content
            .background(glassBackground)
            .overlay(borderOverlay)
    }

    // MARK: - Background

    @ViewBuilder
    private var glassBackground: some View {
        switch tier {
        case .base:
            // Tier 1: ultraThinMaterial + glassSurface color tint on top
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                Rectangle()
                    .fill(EchoTokens.Colors.glassSurface)
            }
        case .card:
            // Tier 2: slightly lighter by compositing glassHighlight over base
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                Rectangle()
                    .fill(EchoTokens.Colors.glassSurface)
                Rectangle()
                    .fill(EchoTokens.Colors.glassHighlight)
            }
        case .popover:
            // Tier 3: same as card - macOS popover chrome provides ambient
            // separation; no shadow added here (shadow discipline).
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                Rectangle()
                    .fill(EchoTokens.Colors.glassSurface)
                Rectangle()
                    .fill(EchoTokens.Colors.glassHighlight)
            }
        }
    }

    // MARK: - Border overlay (1pt)

    private var borderOverlay: some View {
        RoundedRectangle(cornerRadius: 0)
            .strokeBorder(EchoTokens.Colors.glassBorder, lineWidth: 1)
    }
}

// MARK: - glassMaterial() with shape-aware border

private struct GlassMaterialShapeModifier: ViewModifier {
    let tier: GlassTier
    let shape: RoundedRectangle

    func body(content: Content) -> some View {
        content
            .background(glassBackground)
            .overlay(borderOverlay)
    }

    @ViewBuilder
    private var glassBackground: some View {
        switch tier {
        case .base:
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(EchoTokens.Colors.glassSurface)
            }
        case .card:
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(EchoTokens.Colors.glassSurface)
                shape.fill(EchoTokens.Colors.glassHighlight)
            }
        case .popover:
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(EchoTokens.Colors.glassSurface)
                shape.fill(EchoTokens.Colors.glassHighlight)
            }
        }
    }

    private var borderOverlay: some View {
        shape
            .strokeBorder(EchoTokens.Colors.glassBorder, lineWidth: 1)
    }
}

// MARK: - Public View extensions

extension View {

    /// Apply Luminous glass treatment to a view.
    /// Tier defaults to `.base` (main surfaces).
    public func glassMaterial(tier: GlassTier = .base) -> some View {
        self.modifier(GlassMaterialModifier(tier: tier))
    }

    /// Apply Luminous glass treatment to a view with a rounded-rectangle clip shape.
    /// The border overlay matches the corner radius, eliminating corner bleed.
    public func glassMaterial(tier: GlassTier = .base, cornerRadius: CGFloat, style: RoundedCornerStyle = .continuous) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: style)
        return self
            .clipShape(shape)
            .modifier(GlassMaterialShapeModifier(tier: tier, shape: shape))
    }

    // MARK: - ActionGate glow (reserved - DO NOT apply elsewhere)

    /// Subtle desaturated-blue outer glow, reserved exclusively for the
    /// ActionGate confirm sheet (see DESIGN.md "The Action Gate Glow" section).
    ///
    /// This is the only permitted .shadow() call in the design system.
    /// Do not call this from any other surface.
    public func actionGateGlow() -> some View {
        // rgba(75, 142, 255, 0.20) at 40px blur - matches DESIGN.md artifact-glow
        self.shadow(color: Color(red: 75/255, green: 142/255, blue: 255/255, opacity: 0.20),
                    radius: 20, x: 0, y: 0)
    }
}
