/// Tools/ToolRegistry.swift
/// Central registration point for all Swift-side RPC tool handlers.
///
/// Registers screen.get_ax_tree, screen.analyze, input.execute_macro,
/// exec.js, exec.terminal, files.edit, files.write handlers.
///
/// The no-gate overload register(on:screenshotTool:fileReadTool:) is preserved
/// as a convenience for existing tests.
///
/// Risk classes:
///   screen.capture      - read-only safe; Allow + audit.
///   files.read          - read-only safe; Allow + audit.
///   files.list          - read-only safe; Allow + audit.
///   screen.get_ax_tree  - read-only sensitive; Allow + audit + tier-bump.
///   screen.analyze      - read-only sensitive; Allow + audit + tier-bump.
///   input.execute_macro - Execute; Confirm by default.
///   exec.terminal       - Execute; Confirm default; destructive-pattern pre-flight.
///   exec.js             - Execute; always Confirm; always-confirm when allow_network=true.
///   files.edit          - Write external; Confirm by default.
///   files.write         - Allow in workdir; Confirm outside workdir.

import Foundation

// MARK: - ToolRegistry

enum ToolRegistry {

    // MARK: - Full registration (with ActionGate + EventLog)

    static func register(
        on client: RPCClient,
        actionGate: ActionGate,
        eventLog: EventLog,
        screenshotTool: ScreenshotTool           = ToolRegistry.shared.screenshotTool,
        fileReadTool: FileReadTool               = ToolRegistry.shared.fileReadTool,
        accessibilityTool: AccessibilityTool     = ToolRegistry.shared.accessibilityTool,
        macroExecutor: MacroExecutor             = ToolRegistry.shared.macroExecutor,
        terminalTool: TerminalTool               = ToolRegistry.shared.terminalTool,
        fileEditTool: FileEditTool               = ToolRegistry.shared.fileEditTool,
        jsExecutorTool: JSExecutorTool           = ToolRegistry.shared.jsExecutorTool,
        notificationTool: NotificationTool       = ToolRegistry.shared.notificationTool,
        confirmationTool: ConfirmationTool       = ToolRegistry.shared.confirmationTool
    ) async {
        // Read-only tools.
        await client.onRequest("screen.capture", handler: screenshotTool.makeHandler(
            actionGate: actionGate, eventLog: eventLog))
        await client.onRequest("files.read",     handler: fileReadTool.makeReadHandler(
            actionGate: actionGate, eventLog: eventLog))
        await client.onRequest("files.list",     handler: fileReadTool.makeListHandler(
            actionGate: actionGate, eventLog: eventLog))

        // AX tools.
        await client.onRequest("screen.get_ax_tree", handler: accessibilityTool.makeGetAXTreeHandler(
            actionGate: actionGate, eventLog: eventLog))
        await client.onRequest("screen.analyze",     handler: accessibilityTool.makeAnalyzeHandler(
            actionGate: actionGate, eventLog: eventLog))

        // Macro executor.
        await client.onRequest("input.execute_macro", handler: macroExecutor.makeHandler(
            actionGate: actionGate, eventLog: eventLog))

        // Terminal executor.
        await client.onRequest("exec.terminal", handler: terminalTool.makeHandler(
            actionGate: actionGate, eventLog: eventLog))

        // File edit + write.
        await client.onRequest("files.edit",  handler: fileEditTool.makeEditHandler(
            actionGate: actionGate, eventLog: eventLog))
        await client.onRequest("files.write", handler: fileEditTool.makeWriteHandler(
            actionGate: actionGate, eventLog: eventLog))

        // JS executor (sandboxed Node subprocess).
        await client.onRequest("exec.js", handler: jsExecutorTool.makeHandler(
            actionGate: actionGate, eventLog: eventLog))

        // ui.notification (heartbeat surfacing + foreground use).
        await client.onRequest("ui.notification", handler: notificationTool.makeHandler(
            actionGate: actionGate, eventLog: eventLog))

        // ui.ask_user (blocking RPC, budget clock paused; every invocation logged).
        await client.onRequest("ui.ask_user", handler: confirmationTool.makeAskUserHandler(
            actionGate: actionGate, eventLog: eventLog))

        EchoLogger.tools.info("ToolRegistry: registered screen.capture, files.read, files.list, screen.get_ax_tree, screen.analyze, input.execute_macro, exec.terminal, files.edit, files.write, exec.js, ui.notification, ui.ask_user")
    }

    // MARK: - Compatibility overload (no-gate, used by existing tests)

    static func register(
        on client: RPCClient,
        screenshotTool: ScreenshotTool = ToolRegistry.shared.screenshotTool,
        fileReadTool: FileReadTool     = ToolRegistry.shared.fileReadTool
    ) async {
        await client.onRequest("screen.capture", handler: screenshotTool.makeHandler())
        await client.onRequest("files.read",     handler: fileReadTool.makeReadHandler())
        await client.onRequest("files.list",     handler: fileReadTool.makeListHandler())

        EchoLogger.tools.info("ToolRegistry: registered screen.capture, files.read, files.list")
    }

    // MARK: - Shared tool instances

    fileprivate struct Shared {
        let screenshotTool    = ScreenshotTool()
        let fileReadTool      = FileReadTool()
        let accessibilityTool = AccessibilityTool()
        let macroExecutor     = MacroExecutor()
        let terminalTool      = TerminalTool()
        let fileEditTool      = FileEditTool()
        let jsExecutorTool    = JSExecutorTool()
        let notificationTool  = NotificationTool()
        // ConfirmationTool without a coordinator: the AppDelegate injects the
        // real coordinator by calling register(on:...) with a custom instance.
        let confirmationTool  = ConfirmationTool()
    }
    private static let shared = Shared()
}
