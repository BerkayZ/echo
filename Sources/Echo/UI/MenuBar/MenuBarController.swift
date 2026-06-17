/// UI/MenuBar/MenuBarController.swift
/// Menu bar status item, NSStatusBar-based, AppKit.
///
/// Items:
///   - "Open Echo"    focuses / creates chat window (works even if none open)
///   - separator
///   - "Settings..."  opens Settings window (Cmd-,)
///   - "Activity Log" opens Settings window deep-linked to Activity Log pane
///   - separator
///   - "Quit Echo"    NSApplication.terminate
///
/// Design notes:
///   - All actions work even when no chat window is open (menu items target
///     AppDelegate via objc selectors; AppDelegate creates windows on demand).
///   - Status item uses a template SF Symbol so it automatically adapts to
///     dark mode and menu-bar accent colors.
///   - Settings uses Cmd-, which is the macOS standard shortcut for preferences.

import AppKit
import SwiftUI

@MainActor
final class MenuBarController {

    private var statusItem: NSStatusItem?

    /// Weak reference back to the delegate so menu actions can open windows.
    weak var delegate: MenuBarControllerDelegate?

    // MARK: - Setup

    func setup(delegate: MenuBarControllerDelegate) {
        self.delegate = delegate

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // Accessory (LSUIElement) app: the status item is the SOLE entry point
        // when no window is open. Pin it visible so macOS never auto-hides it,
        // and keep it as a property (above) so it is never deallocated.
        statusItem?.isVisible = true
        statusItem?.behavior = []

        if let button = statusItem?.button {
            if let img = Self.menuBarImage() {
                // isTemplate and accessibilityDescription are set inside menuBarImage().
                button.image = img
            } else {
                button.title = "E"
            }
            button.toolTip = "Echo"
            button.setAccessibilityLabel("Echo")
        }

        statusItem?.menu = buildMenu()
    }

    /// Render the Echo brand mark as an 18×18pt template NSImage suitable for
    /// the menu bar. Uses `EchoLogoSparkleShape` and `EchoLogoBellShape`
    /// (defined in UI/DesignSystem/EchoLogo.swift) so the glyph is always
    /// available — no bundle resource required — and works identically in
    /// `swift run` dev and in the assembled .app.
    ///
    /// Drawing strategy:
    ///   1. Ask `EchoLogoSparkleShape` and `EchoLogoBellShape` for their SwiftUI
    ///      `Path`s in an 18×18 rect. Each returns a path already scaled to the
    ///      18×18 destination coordinate space.
    ///   2. Lift the `CGPath` from each SwiftUI `Path`.
    ///   3. Build two `NSBezierPath`s with their respective stroke styles:
    ///        - Sparkle: butt caps, miter joins, miterLimit 10 — keeps the
    ///          four star points sharp (matches SVG stroke-miterlimit="10").
    ///        - Bell: round caps, round joins (matches SVG stroke-linecap/
    ///          linejoin="round").
    ///      Both use the same line width (1.5/24 ratio ≈ 1.125 pt at 18 pt).
    ///   4. Draw both paths into an `NSBitmapImageRep` directly — synchronous,
    ///      so a nil `cgImage` is a real, catchable failure rather than the
    ///      deferred/always-valid lazy draw that
    ///      `NSImage(size:flipped:drawingHandler:)` produces.
    ///   5. Mark `isTemplate = true` so AppKit inverts the glyph automatically
    ///      for dark menu bars and highlighted/active states.
    ///
    /// Falls back to an SF Symbol only if bitmap allocation or CGImage export
    /// fails (e.g. an unexpected memory-pressure situation in CI).
    private static func menuBarImage() -> NSImage? {
        let pointSize = NSSize(width: 18, height: 18)
        let strokeWidth = 18.0 * (1.5 / 24.0)   // ≈ 1.125 pt — matches SVG stroke ratio
        let destRect = CGRect(origin: .zero, size: pointSize)

        // Sparkle subpath — butt caps, miter joins (SVG: stroke-miterlimit="10").
        // Sharp four-point-star geometry requires miter joins to keep the
        // points crisp; round joins would turn them into blobs.
        let sparklePath = NSBezierPath(cgPath: EchoLogoSparkleShape().path(in: destRect).cgPath)
        sparklePath.lineWidth = strokeWidth
        sparklePath.lineCapStyle = .butt
        sparklePath.lineJoinStyle = .miter
        sparklePath.miterLimit = 10

        // Bell subpath — round caps and round joins (SVG: stroke-linecap/linejoin="round").
        let bellPath = NSBezierPath(cgPath: EchoLogoBellShape().path(in: destRect).cgPath)
        bellPath.lineWidth = strokeWidth
        bellPath.lineCapStyle = .round
        bellPath.lineJoinStyle = .round

        // Allocate a 2× bitmap rep so the glyph is sharp on Retina displays.
        let scale = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(pointSize.width) * scale,
            pixelsHigh: Int(pointSize.height) * scale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            // Bitmap allocation failed — genuine failure, use SF Symbol fallback.
            return NSImage(
                systemSymbolName: "waveform.and.magnifyingglass",
                accessibilityDescription: "Echo"
            )
        }
        rep.size = pointSize   // point size so AppKit knows the resolution

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        // The bitmap rep's `size` is the 18pt POINT size while its pixel buffer
        // is `18 * scale`, so NSGraphicsContext already bakes the Retina scale
        // into the base CTM. We must therefore draw in POINT space (0…18) and
        // apply ONLY a Y-axis flip — NOT another scale. (A second explicit
        // `scale(by:)` here double-scales the glyph to 2× its size, pushing most
        // of it off-canvas so only a fragment renders.)
        //
        // The SwiftUI path is authored y-DOWN (matching the SVG viewBox) but the
        // bitmap context is y-UP, so flip Y over the 18pt point height. The
        // matrix maps point (x, y) → (x, height − y).
        let xform = NSAffineTransform()
        xform.transformStruct = NSAffineTransformStruct(
            m11: 1, m12: 0,
            m21: 0, m22: -1,
            tX: 0, tY: pointSize.height
        )
        xform.concat()
        NSColor.black.setStroke()
        // Draw sparkle first (miter/butt), then bell (round/round), both in black.
        sparklePath.stroke()
        bellPath.stroke()
        NSGraphicsContext.restoreGraphicsState()

        // Export the drawn pixels to a CGImage; nil here is a genuine failure.
        guard let cgImage = rep.cgImage else {
            return NSImage(
                systemSymbolName: "waveform.and.magnifyingglass",
                accessibilityDescription: "Echo"
            )
        }

        let image = NSImage(cgImage: cgImage, size: pointSize)
        image.isTemplate = true   // Auto-adapts to dark/light menu bar and active states
        image.accessibilityDescription = "Echo"
        return image
    }

    // MARK: - Menu construction

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        // Open Echo
        let openItem = NSMenuItem(
            title: "Open Echo",
            action: #selector(openEcho),
            keyEquivalent: ""
        )
        openItem.target = self
        openItem.setAccessibilityLabel("Open Echo chat window")
        menu.addItem(openItem)

        menu.addItem(.separator())

        // Settings (Cmd-,)
        let settingsItem = NSMenuItem(
            title: "Settings\u{2026}",
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = .command
        settingsItem.target = self
        settingsItem.setAccessibilityLabel("Open Echo Settings")
        menu.addItem(settingsItem)

        // Activity Log (deep-link into Settings)
        let logItem = NSMenuItem(
            title: "Activity Log",
            action: #selector(openActivityLog),
            keyEquivalent: ""
        )
        logItem.target = self
        logItem.setAccessibilityLabel("Open Activity Log")
        menu.addItem(logItem)

        menu.addItem(.separator())

        // Quit
        let quitItem = NSMenuItem(
            title: "Quit Echo",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = .command
        menu.addItem(quitItem)

        return menu
    }

    // MARK: - Actions (called on main thread by AppKit)

    @objc private func openEcho() {
        delegate?.menuBarDidRequestOpenChat()
    }

    @objc private func openSettings() {
        delegate?.menuBarDidRequestSettings(selection: nil)
    }

    @objc private func openActivityLog() {
        delegate?.menuBarDidRequestSettings(selection: .activityLog)
    }
}

// MARK: - MenuBarControllerDelegate

/// Implemented by AppDelegate so the menu bar controller can request
/// window operations without importing AppDelegate directly.
@MainActor
protocol MenuBarControllerDelegate: AnyObject {
    func menuBarDidRequestOpenChat()
    func menuBarDidRequestSettings(selection: SettingsCategory?)
}
