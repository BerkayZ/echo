// UI/DesignSystem/EchoLogo.swift
//
// The Echo brand mark, drawn natively from the source SVG (config/assets/
// echo-logo.svg) as a SwiftUI Shape so it tints with foregroundStyle and scales
// crisply at any size - no asset-catalog or bundle-resource plumbing required,
// so it renders identically in `swift run` dev and in the assembled .app.
//
// Coordinate space matches the SVG viewBox (24×24).
//
// The two subpaths require DIFFERENT stroke styles to match the source SVG:
//   - Sparkle (four-point star, closed subpath): stroke-miterlimit="10", butt
//     line caps, miter line joins. Sharp star points must stay sharp.
//   - Bell / vessel (open subpath): stroke-linecap="round" stroke-linejoin="round".
//
// `EchoLogoSparkleShape` emits only the sparkle subpath.
// `EchoLogoBellShape`    emits only the bell subpath.
// `EchoLogoShape`        emits BOTH subpaths combined (kept for callers that
//                        need a single CGPath, e.g. MenuBarController which
//                        handles per-subpath stroke styles itself).
// `EchoLogo`             composes the two shapes with their correct stroke
//                        styles and exposes the same public API as before.

import SwiftUI

// MARK: - Shared scale helper

private func logoTransform(for rect: CGRect) -> CGAffineTransform {
    let s = min(rect.width, rect.height) / 24.0
    let tx = rect.midX - 12.0 * s
    let ty = rect.midY - 12.0 * s
    return CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: tx, ty: ty)
}

// MARK: - EchoLogoSparkleShape

/// The Echo sparkle (four-point star) subpath only, in the SVG's 24×24
/// coordinate space, scaled and centered to fit the provided rect.
///
/// Stroke this with `.butt` line caps, `.miter` line joins, and a miter
/// limit of 10 to reproduce the SVG's `stroke-miterlimit="10"` appearance
/// (sharp star points).
struct EchoLogoSparkleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()

        // --- Sparkle (four-point star, closed subpath) ---
        // SVG spec: stroke-miterlimit="10"; butt caps and miter joins (SVG defaults).
        p.move(to: CGPoint(x: 19.26, y: 6.78))
        p.addLine(to: CGPoint(x: 18.08, y: 7.05))
        p.addCurve(to: CGPoint(x: 16.38, y: 8.75),
                   control1: CGPoint(x: 17.24, y: 7.24), control2: CGPoint(x: 16.57, y: 7.90))
        p.addLine(to: CGPoint(x: 16.11, y: 9.93))
        p.addCurve(to: CGPoint(x: 15.87, y: 9.93),
                   control1: CGPoint(x: 16.08, y: 10.05), control2: CGPoint(x: 15.90, y: 10.05))
        p.addLine(to: CGPoint(x: 15.60, y: 8.75))
        p.addCurve(to: CGPoint(x: 13.90, y: 7.05),
                   control1: CGPoint(x: 15.41, y: 7.91), control2: CGPoint(x: 14.75, y: 7.24))
        p.addLine(to: CGPoint(x: 12.72, y: 6.78))
        p.addCurve(to: CGPoint(x: 12.72, y: 6.54),
                   control1: CGPoint(x: 12.60, y: 6.75), control2: CGPoint(x: 12.60, y: 6.57))
        p.addLine(to: CGPoint(x: 13.90, y: 6.27))
        p.addCurve(to: CGPoint(x: 15.60, y: 4.57),
                   control1: CGPoint(x: 14.74, y: 6.08), control2: CGPoint(x: 15.41, y: 5.42))
        p.addLine(to: CGPoint(x: 15.87, y: 3.39))
        p.addCurve(to: CGPoint(x: 16.11, y: 3.39),
                   control1: CGPoint(x: 15.90, y: 3.27), control2: CGPoint(x: 16.08, y: 3.27))
        p.addLine(to: CGPoint(x: 16.38, y: 4.57))
        p.addCurve(to: CGPoint(x: 18.08, y: 6.27),
                   control1: CGPoint(x: 16.57, y: 5.41), control2: CGPoint(x: 17.23, y: 6.08))
        p.addLine(to: CGPoint(x: 19.26, y: 6.54))
        p.addCurve(to: CGPoint(x: 19.26, y: 6.78),
                   control1: CGPoint(x: 19.38, y: 6.57), control2: CGPoint(x: 19.38, y: 6.75))
        p.closeSubpath()

        return p.applying(logoTransform(for: rect))
    }
}

// MARK: - EchoLogoBellShape

/// The Echo bell / vessel subpath only, in the SVG's 24×24 coordinate space,
/// scaled and centered to fit the provided rect.
///
/// Stroke this with `.round` line caps and `.round` line joins to reproduce
/// the SVG's `stroke-linecap="round" stroke-linejoin="round"` appearance.
struct EchoLogoBellShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()

        // --- Bell / rounded vessel (open subpath) ---
        // SVG spec: stroke-linecap="round" stroke-linejoin="round".
        p.move(to: CGPoint(x: 12.11, y: 3.00))
        p.addCurve(to: CGPoint(x: 8.22, y: 5.26),
                   control1: CGPoint(x: 10.59, y: 2.96), control2: CGPoint(x: 9.04, y: 3.71))
        p.addLine(to: CGPoint(x: 3.19, y: 14.71))
        p.addCurve(to: CGPoint(x: 6.96, y: 21.00),
                   control1: CGPoint(x: 1.67, y: 17.56), control2: CGPoint(x: 3.73, y: 21.00))
        p.addLine(to: CGPoint(x: 17.03, y: 21.00))
        p.addCurve(to: CGPoint(x: 20.80, y: 14.71),
                   control1: CGPoint(x: 20.26, y: 21.00), control2: CGPoint(x: 22.32, y: 17.56))
        p.addLine(to: CGPoint(x: 19.12, y: 11.55))

        return p.applying(logoTransform(for: rect))
    }
}

// MARK: - EchoLogoShape (both subpaths, for callers that need a combined CGPath)

/// The Echo logo as a single strokeable `Shape` combining both the sparkle and
/// bell subpaths, in the SVG's 24×24 coordinate space, scaled and centered to
/// fit the provided rect.
///
/// NOTE: Because the two subpaths require different stroke styles (miter for
/// the sparkle, round for the bell), callers that need faithful SVG rendering
/// should use `EchoLogoSparkleShape` and `EchoLogoBellShape` separately.
/// This combined shape is retained for callers that extract the CGPath
/// directly and apply per-subpath stroke styles themselves
/// (e.g. `MenuBarController`).
struct EchoLogoShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.addPath(EchoLogoSparkleShape().path(in: rect))
        p.addPath(EchoLogoBellShape().path(in: rect))
        return p
    }
}

// MARK: - EchoLogo View

/// The Echo brand mark. Overlays `EchoLogoSparkleShape` (miter/butt stroke)
/// and `EchoLogoBellShape` (round/round stroke) to faithfully reproduce the
/// SVG's per-subpath stroke styles. Both are stroked at a size-proportional
/// line width matching the SVG's 1.5 stroke on a 24-unit viewBox.
///
/// Tint via `.foregroundStyle(...)`. The `strokeRatio` parameter allows
/// callers to adjust weight while preserving the correct stroke-style split.
struct EchoLogo: View {
    /// Stroke weight relative to the glyph size. Default matches the SVG (1.5/24).
    var strokeRatio: CGFloat = 1.5 / 24.0

    var body: some View {
        GeometryReader { geo in
            let dim = min(geo.size.width, geo.size.height)
            let lineWidth = dim * strokeRatio

            ZStack {
                // Sparkle: miter joins + butt caps (SVG stroke-miterlimit="10").
                // Sharp four-point-star geometry requires miter joins to keep
                // the points crisp rather than bevelled/rounded into blobs.
                EchoLogoSparkleShape()
                    .stroke(
                        style: StrokeStyle(
                            lineWidth: lineWidth,
                            lineCap: .butt,
                            lineJoin: .miter,
                            miterLimit: 10
                        )
                    )

                // Bell: round caps + round joins (SVG stroke-linecap/linejoin="round").
                EchoLogoBellShape()
                    .stroke(
                        style: StrokeStyle(
                            lineWidth: lineWidth,
                            lineCap: .round,
                            lineJoin: .round
                        )
                    )
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

#if DEBUG
#Preview {
    EchoLogo()
        .foregroundStyle(.white)
        .frame(width: 120, height: 120)
        .padding(40)
        .background(.black)
}
#endif
