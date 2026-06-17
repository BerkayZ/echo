/// App/PermissionsCoordinator.swift
/// Thin query layer for macOS TCC permissions that the tool layer needs.
///
/// This file answers "is permission X currently granted?" using the correct
/// preflight APIs. It does NOT trigger OS permission prompts; the in-app
/// explainer UI calls the grant APIs when the user opts in. Tools that need
/// a permission call the appropriate `isXxxAuthorized()` method first; if it
/// returns false they fail with RPCError code -32000 (toolPermDenied) so the
/// brain can surface a clear message.
///
/// Supported permissions:
///   - Screen Recording: `isScreenRecordingAuthorized()`

import Foundation
import AppKit

// MARK: - PermissionsCoordinator

/// Query macOS TCC permission status. All methods are safe to call from any
/// context; they are lightweight preflight checks with no side effects.
enum PermissionsCoordinator {

    // MARK: - Screen Recording

    /// Returns `true` if Screen Recording permission is currently granted.
    ///
    /// Uses `CGPreflightScreenCaptureAccess()`, the correct API for macOS 14+.
    /// This does NOT trigger the OS permission prompt; it is a pure query.
    ///
    /// On macOS 14 the return value reflects the TCC database state.
    /// After the user grants access in System Settings the app must be
    /// restarted (or the TCC daemon must re-evaluate) for the change to be
    /// seen here. The brain simply retries after the user grants permission.
    static func isScreenRecordingAuthorized() -> Bool {
        CGPreflightScreenCaptureAccess()
    }
}
