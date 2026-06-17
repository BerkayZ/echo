/// App/EchoApp.swift
/// @main entry point.
///
/// This file documents the startup-order sequence; actual orchestration
/// lives in AppDelegate.startBrain() and AppDelegate.onBrainConnected().
///
/// STARTUP ORDER:
///   1. Keychain check: AppDelegate.applicationDidFinishLaunching reads
///      KeychainStore.loadBedrockCredentials().
///   2a. If absent → show Onboarding window. User enters creds → saved to
///       Keychain → CredentialsView.onSave closure fires → AppDelegate
///       dismisses onboarding, then calls onBrainConnected() which runs
///       steps 3-6 as if creds were already present.
///   2b. If present → the BrainProcess onConnect hook (step 3) handles it.
///   3. set_credentials RPC: BrainProcess.setOnConnect hook calls
///      RPCClient.call("set_credentials", ...) with the loaded creds.
///      Errors (e.g., brain not ready) are logged; brain will retry on reconnect.
///   4. Tool registration: ToolRegistry.register(on: rpcClient) registers
///      screen.capture, files.read, files.list request handlers.
///   5. Notification handlers: chatViewModel.registerNotificationHandlers()
///      registers stream.* notification handlers on rpcClient.
///   6. Window present: chatWindowController.show(viewModel: chatViewModel)
///      brings up the chat window and activates the app.

import AppKit

@MainActor
final class EchoEntry {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

// Entry point wired via main.swift (see main.swift in this directory).
