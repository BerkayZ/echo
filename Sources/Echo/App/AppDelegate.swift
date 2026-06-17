/// App/AppDelegate.swift
/// Application lifecycle, brain startup, window orchestration.
///
/// Handles Keychain credential check, set_credentials RPC, tool registration,
/// notification handler registration, and window management.
/// Also manages the Settings window controller (SettingsWindowController)
/// with a SettingsCoordinator, and the menu bar with Settings /
/// Activity Log actions.
///
/// See EchoApp.swift for the documented startup-order sequence:
///   1. Keychain check
///   2. Onboarding or direct window open
///   3. set_credentials RPC (in onConnect hook)
///   4. Tool registration (in onConnect hook)
///   5. Notification handler registration (in onConnect hook)
///   6. Window present

import AppKit
import SwiftUI

// MARK: - OnboardingCenteringDelegate

/// Re-centers the onboarding window in the display whenever its frame changes.
///
/// `hosting.sizingOptions = [.preferredContentSize]` causes NSWindow to resize
/// itself (growing from the top-left anchor) whenever the SwiftUI view's ideal
/// size changes (e.g. on each onboarding step transition). Without intervention
/// the window drifts upward off-center. This delegate calls `window.center()`
/// in `windowDidResize(_:)` to restore screen-center positioning after every
/// such resize.
///
/// Ownership: AppDelegate holds this object strongly; NSWindow.delegate is a
/// weak property, so the graph is:
///   AppDelegate --strong--> OnboardingCenteringDelegate <--weak-- NSWindow.delegate
/// No retain cycle exists. AppDelegate nils both references in dismissOnboarding().
@MainActor
final class OnboardingCenteringDelegate: NSObject, NSWindowDelegate {
    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        window.center()
    }
}

// All NSApplication/NSApplicationDelegate interactions are @MainActor.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private let log = EchoLogger.app

    // MARK: - App version / environment constants

    /// Echo marketing version (CFBundleShortVersionString).
    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    /// Sentry environment tag. Matches the xcconfig ECHO_SENTRY_ENVIRONMENT
    /// injected by the build-release engineer; defaults to "production".
    private static var sentryEnvironment: String {
        Bundle.main.object(forInfoDictionaryKey: "EchoSentryEnvironment") as? String ?? "production"
    }

    // MARK: - Owned objects

    private var brainProcess: BrainProcess?
    private var healthMonitor: BrainHealthMonitor?

    /// Single shared Keychain store actor.
    private let keychainStore = KeychainStore()

    /// EventLog for events.db audit. Created at startup; opened in
    /// `applicationDidFinishLaunching` after the directory tree is ensured.
    private let eventLog = EventLog()

    /// ActionGate for policy and confirmation. Created at startup before
    /// any tool can be called. Passed down to ToolRegistry.
    /// EventLog is injected so background blocks write would_have rows.
    /// Declared as lazy so eventLog is available at creation time.
    private lazy var actionGate: ActionGate = ActionGate(eventLog: eventLog)

    // HeartbeatScheduler: DispatchSourceTimer + sleep/wake handling.
    // Started in onBrainConnected after brain is live and eventLog is open.
    private var heartbeatScheduler: HeartbeatScheduler?

    /// Chat view model: created once; lives for the app lifetime.
    private var chatViewModel: ChatViewModel?

    /// AskUserCoordinator: bridges the ui.ask_user RPC to the slide-up panel.
    /// Created once; injected into ToolRegistry via ConfirmationTool on every connect.
    let askUserCoordinator = AskUserCoordinator()

    /// AppDelegate must retain the ConfirmationTool strongly.
    /// The handler closure registered with RPCClient captures `[weak self]` on
    /// the ConfirmationTool; if ConfirmationTool deallocates, every subsequent
    /// `ui.ask_user` RPC throws -32603 "ConfirmationTool deallocated", which
    /// the brain catches and surfaces to the model as "user interaction was
    /// interrupted." Holding it here keeps the closure's weak ref valid for
    /// the app lifetime.
    private var confirmationTool: ConfirmationTool?

    /// Chat window controller.
    private let chatWindowController = ChatWindowController()

    /// Onboarding window: only created if Keychain is empty.
    private var onboardingWindow: NSWindow?

    /// Delegate that re-centers the onboarding window whenever its content
    /// size changes (driven by hosting.sizingOptions = [.preferredContentSize]).
    /// Stored here so it outlives the window; released in dismissOnboarding().
    /// NSWindow.delegate is a weak property, so no retain cycle: AppDelegate
    /// → strong → OnboardingCenteringDelegate ← weak ← NSWindow.delegate.
    private var onboardingCenteringDelegate: OnboardingCenteringDelegate?

    /// Settings window controller. Lazily created on first open.
    private var settingsWindowController: SettingsWindowController?

    /// Menu bar controller.
    private let menuBarController = MenuBarController()

    // MARK: - soul.md services

    /// SoulService: data layer for rollback UI and reload_soul RPC wrapper.
    let soulService = SoulService()

    /// SoulWatcher: FSEvents watcher that calls reload_soul on external edits.
    private var soulWatcher: SoulWatcher?

    // MARK: - Heartbeat watcher

    /// HeartbeatWatcher: FSEvents watcher that calls reload_heartbeat on
    /// external edits to heartbeat.md, then re-arms the Swift timer.
    /// Created in onBrainConnected (needs the live RPCClient + HeartbeatScheduler).
    private var heartbeatWatcher: HeartbeatWatcher?

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        log.info("Echo application did finish launching")

        // Suppress the Dock icon at runtime.
        // (LSUIElement in Info.plist is the canonical mechanism; this is a
        // belt-and-suspenders guard for local development without a plist.)
        NSApp.setActivationPolicy(.accessory)

        // Ensure all directory paths exist (creates memory/ etc.) then open
        // events.db.  If the DB fails to open we log an error but continue
        // starting; tool handlers will refuse to execute until the DB is open.
        // After EventLog is open, launch the hash-chain verifier.
        Task.detached { [weak self] in
            guard let self else { return }
            do {
                try EchoAppPaths.ensureAllDirectories()
                try await eventLog.open(at: EchoAppPaths.eventsDBURL)

                // Verify the prev_hash chain on every boot.
                // Non-blocking: runs in background; mismatch surfaces a system-role
                // warning message in the chat view.
                await self.runChainVerifier()
            } catch {
                EchoLogger.storage.error("EventLog open failed: \(error) - tool calls will be refused until resolved")
            }
        }

        // Start Sentry crash reporting after reading consent from settings.json.
        // Two independent flags: crash_reporting_swift_enabled (this) and
        // crash_reporting_python_enabled (Python wires its own Sentry SDK).
        startCrashReportingIfConsented()

        // Start the FSEvents watcher for soul.md external edits.
        // Started here (after ensureAllDirectories is in flight) so the workdir
        // exists before FSEventStreamCreate runs. The watcher tolerates the
        // directory being absent; FSEvents will still fire once the file appears.
        Task { [weak self] in
            guard let self else { return }
            let watcher = SoulWatcher(soulService: soulService)
            await watcher.start()
            self.soulWatcher = watcher
        }

        menuBarController.setup(delegate: self)

        startBrain()

        // Step 1: Keychain check and routing (step 2 follows inside).
        Task {
            await checkCredentialsAndRoute()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        log.info("Echo application will terminate")
        let bp = brainProcess
        let hm = healthMonitor
        let sw = soulWatcher
        let hw = heartbeatWatcher
        let ss = soulService
        let hs = heartbeatScheduler
        Task.detached {
            hs?.stop()
            await ss.clearClient()
            await sw?.stop()
            await hw?.stop()
            await hm?.stop()
            await bp?.terminate()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Agent app: never quit when windows close.
        return false
    }

    // MARK: - Keychain check + window routing (steps 1-2)

    private func checkCredentialsAndRoute() async {
        // Check both onboarding_completed flag and credentials.
        // Show onboarding when:
        //   - No credentials (first launch / credentials deleted)
        //   - onboarding_completed flag absent or false (fresh install with no settings.json)
        // On subsequent launches both are present, so go straight to chat.
        let onboardingCompleted = OnboardingViewModel.isOnboardingCompleted()
        do {
            let creds = try await keychainStore.loadBedrockCredentials()
            if creds == nil || !onboardingCompleted {
                log.info("Routing to onboarding: creds=\(creds != nil) onboarding_completed=\(onboardingCompleted)")
                showOnboarding()
            } else {
                log.info("Bedrock credentials present and onboarding complete: opening chat window")
                // set_credentials is pushed in the onConnect hook (step 3).
                // Show the chat window so the user is not blocked.
                openChatWindow()
            }
        } catch {
            log.warning("Keychain load failed: \(error) - showing onboarding as fallback")
            showOnboarding()
        }
    }

    // MARK: - Onboarding window

    private func showOnboarding() {
        let rootView = OnboardingView(
            keychainStore: keychainStore,
            onComplete: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.dismissOnboarding()
                    self?.openChatWindow()
                    // Credentials just saved; push them to the brain if connected.
                    await self?.pushCredentialsToBrain()
                }
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        // Let the window track the SwiftUI view's ideal size so
        // no step clips its content. .preferredContentSize makes NSWindow resize
        // automatically when the SwiftUI layout changes (e.g. step transition).
        hosting.sizingOptions = [.preferredContentSize]
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 460),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Welcome to Echo"
        win.contentViewController = hosting
        win.center()
        win.isReleasedWhenClosed = false

        // Re-center on every content-size change caused by step transitions.
        // NSWindow.delegate is a weak property, so the strong reference below
        // (onboardingCenteringDelegate) is the sole owning reference; no cycle.
        let centeringDelegate = OnboardingCenteringDelegate()
        onboardingCenteringDelegate = centeringDelegate
        win.delegate = centeringDelegate

        onboardingWindow = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func dismissOnboarding() {
        // Tear down delegate before closing so windowDidResize cannot fire
        // on a half-deallocated window after dismissal.
        onboardingWindow?.delegate = nil
        onboardingCenteringDelegate = nil
        onboardingWindow?.close()
        onboardingWindow = nil
    }

    // MARK: - Chat window

    /// Opens the chat window.
    ///
    /// Notification handlers are registered in `onBrainConnected()` before
    /// the view model signals readiness, and again on every reconnect.
    /// `openChatWindow` just shows the window; it does NOT register notification
    /// handlers. This avoids a Task-based race where a notification arriving
    /// between vm creation and Task completion would be silently dropped.
    private func openChatWindow() {
        let vm = chatViewModelInstance()
        // Pass the shared coordinator so AppShellView can drive the ask-user panel.
        chatWindowController.show(viewModel: vm, coordinator: askUserCoordinator)
        // Notification handler registration happens in onBrainConnected(), not here.
    }

    /// Returns the shared ChatViewModel, creating it on first call.
    ///
    /// The menu-bar "Open Echo" path can call this before `startBrain()` has
    /// run (e.g. if applicationDidFinishLaunching is still in flight on a slow
    /// machine). Rather than crashing, we surface an alert and return a
    /// placeholder VM that shows an error banner.
    private func chatViewModelInstance() -> ChatViewModel {
        if let existing = chatViewModel { return existing }
        guard let brain = brainProcess else {
            log.error("chatViewModelInstance: brainProcess is nil - brain may not have started yet")
            // Show a user-visible alert so the issue is not silently swallowed.
            let alert = NSAlert()
            alert.messageText = "Echo is still starting"
            alert.informativeText = "The brain process has not started yet. Please try again in a moment."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.runModal()
            // Return a placeholder VM backed by a disconnected RPCClient so the
            // window opens (blank) rather than crashing.
            let placeholder = ChatViewModel(rpcClient: RPCClient())
            chatViewModel = placeholder
            return placeholder
        }
        let vm = ChatViewModel(rpcClient: brain.rpcClient)
        chatViewModel = vm
        return vm
    }

    // MARK: - Brain startup

    private func startBrain() {
        let brain = BrainProcess()
        brainProcess = brain

        // Register the connect hook for steps 3, 4, 5 of the startup order.
        //
        // This closure is called by BrainProcess.runConnectHook() after every
        // successful (re)connect, including restarts. Order:
        //   3. set_credentials RPC
        //   4. Tool registration
        //   5. Notification handler registration
        //
        // ToolRegistry.register is called on EVERY connect because
        // RPCClient.disconnect() does NOT clear requestHandlers.
        // Re-registering is idempotent (overwrites same closures) and matches
        // the ToolRegistry.swift contract ("register AFTER connect()").
        Task.detached { [weak self] in
            await brain.setOnConnect {
                guard let self else { return }
                await self.onBrainConnected()
            }
        }

        // Wire the crash hook so the ask-user panel dismisses if the brain
        // dies while waiting for user input.
        Task.detached { [weak self] in
            guard let self else { return }
            await brain.setOnCrash { @MainActor [weak self] in
                self?.askUserCoordinator.cancelOnBrainDied()
            }
        }

        let monitor = BrainHealthMonitor(brainProcess: brain, pollInterval: 30)
        healthMonitor = monitor

        Task.detached { await brain.launch() }
        Task.detached { await monitor.start() }
    }

    /// Startup steps 3-5, called from the BrainProcess onConnect hook.
    ///
    /// Handlers are registered here, on every connect/reconnect, and always
    /// before the view model signals readiness to the UI. This guarantees
    /// no notification can arrive after connect but before registration.
    /// If ChatViewModel has not yet been created (pre-onboarding path), we
    /// eagerly create it so handlers are in place before any message arrives.
    private func onBrainConnected() async {
        log.info("Brain connected: running startup connect sequence")

        // Step 3: push credentials to brain.
        await pushCredentialsToBrain()

        // Step 3b: drive the brain through `initialize` so SoulManager,
        // ContextEngine, HeartbeatManager, and SpendTracker get built.
        // Without this, Settings → Soul / Spend Cap / heartbeat features fail
        // with "soul_manager not initialized; call initialize first".
        await initializeBrain()

        // Step 3c: push the user's persisted model config (incl. ARN overrides).
        // The brain's BedrockClient is built with DEFAULT_MAIN_MODEL_ID inside
        // _register_default_handlers; if the user has saved a custom inference
        // profile ID/ARN, the brain will keep using the default until the user
        // opens Settings → Models and triggers a save. Push at startup so the
        // first chat turn uses the user's chosen model.
        await pushPersistedModelConfig()

        // Step 4: register tool handlers with ActionGate and EventLog.
        guard let brain = brainProcess else { return }
        // Inject the real AskUserCoordinator into ConfirmationTool so that
        // ui.ask_user RPCs drive the slide-up panel rather than returning -32603.
        //
        // Assign to the stored property (NOT a local), so the RPC handler
        // closure's `[weak self]` resolves to a live instance.
        // A local var would deallocate after register() returned and every
        // subsequent ui.ask_user RPC would throw -32603 "ConfirmationTool deallocated".
        let tool = ConfirmationTool(coordinator: askUserCoordinator)
        self.confirmationTool = tool
        await ToolRegistry.register(
            on: brain.rpcClient,
            actionGate: actionGate,
            eventLog: eventLog,
            confirmationTool: tool
        )

        // Register set_crash_reporting_consent RPC handler.
        await registerCrashReportingConsentHandler(client: brain.rpcClient)

        // Step 5: register notification handlers.
        // Ensure the ChatViewModel exists and register handlers immediately,
        // before signalling readiness. Re-registration on reconnect is
        // idempotent: RPCClient.onNotification overwrites the existing closure
        // for the same method name.
        let vm: ChatViewModel
        if let existing = chatViewModel {
            vm = existing
        } else {
            // Create the singleton VM now so handlers are live immediately.
            vm = ChatViewModel(rpcClient: brain.rpcClient)
            chatViewModel = vm
        }
        await vm.registerNotificationHandlers()

        // List conversations and auto-load the most recent one (or create
        // a new one if none exist). Called on every (re)connect so the sidebar
        // re-syncs after a brain restart without requiring an app relaunch.
        vm.loadInitialConversations()

        // Give SoulService the connected RPC client.
        await soulService.setClient(brain.rpcClient)

        // Start the heartbeat scheduler on first connect.
        // On reconnect, the scheduler is already running; leave it alone
        // (the timer survives brain restarts; only a full app restart resets it).
        if heartbeatScheduler == nil {
            let scheduler = HeartbeatScheduler(rpcClient: brain.rpcClient, eventLog: eventLog)
            heartbeatScheduler = scheduler
            // Load config from settings (default: 30 min, disabled).
            let cfg = loadHeartbeatConfig()
            scheduler.start(with: cfg)
            log.info("HeartbeatScheduler started: enabled=\(cfg.enabled) intervalMinutes=\(cfg.intervalMinutes)")

            // Start the HeartbeatWatcher alongside the scheduler.
            // Watches heartbeat.md for external edits; on change calls reload_heartbeat
            // and re-arms the Swift timer (always-call: Python deduplicates).
            let hw = HeartbeatWatcher(
                rpcClient: brain.rpcClient,
                heartbeatScheduler: scheduler
            )
            heartbeatWatcher = hw
            Task { await hw.start() }
            log.info("HeartbeatWatcher started")
        }

        // Register soul.changed notification handler.
        // When the brain emits soul.changed (after its own atomic soul.md write),
        // update the SoulWatcher's suppression marker so the echoing FSEvent is
        // suppressed (no reload loop).
        let watcher = soulWatcher
        await brain.rpcClient.onNotification("soul.changed") { [weak self] params in
            guard self != nil else { return }
            do {
                let data = try JSONSerialization.data(withJSONObject: params?.jsonCompatible ?? NSNull())
                let notification = try JSONDecoder().decode(SoulChangedParams.self, from: data)
                // Forward to the SoulWatcher's suppression marker.
                if let watcher {
                    await watcher.onSoulChanged(version: notification.version, lastEditor: "agent")
                }
                EchoLogger.app.info("soul.changed received version=\(notification.version)")

                // Post internal notification so the Soul settings pane (if open)
                // refreshes its version list without coupling to AppDelegate.
                NotificationCenter.default.post(name: .soulDidChange, object: nil)
            } catch {
                EchoLogger.app.error("soul.changed: failed to decode params")
            }
        }

        // Register soul.audit notification handler.
        // The Python brain emits soul.audit on every soul.edit / soul.rollback
        // attempt (committed and rejected). Write an events.db row so that
        // rejected soul-edit attempts appear in the Activity Log alongside
        // normal tool calls.
        //
        // Field mapping for the events.db row:
        //   tool           = payload.tool  ("soul.edit" | "soul.rollback")
        //   args_summary   = "<section>:<operation>[; reason: <reason truncated>]"
        //   result_summary = "v<old>->v<new>" (success) | reason (blocked)
        //   user_confirmed = payload.user_confirmed ? 1 : 0
        //   outcome        = payload.outcome  ("success" | "blocked")
        //   reason         = payload.reason
        //   command_full   = nil  (never log soul file content)
        //   prev_hash chain applies automatically via EventLog.append.
        let eventLogRef = eventLog
        await brain.rpcClient.onNotification("soul.audit") { [weak self] params in
            guard self != nil else { return }
            do {
                let data = try JSONSerialization.data(withJSONObject: params?.jsonCompatible ?? NSNull())
                let audit = try JSONDecoder().decode(SoulAuditParams.self, from: data)

                // Build args_summary: "<section>:<operation>" + optional truncated reason.
                var argsSummary = "\(audit.section):\(audit.operation)"
                if let reason = audit.reason {
                    // Truncate to 120 chars to stay well within the 1 KB column limit.
                    let truncated = reason.count > 120 ? String(reason.prefix(120)) + "…" : reason
                    argsSummary += "; reason: \(truncated)"
                }

                // Build result_summary.
                let resultSummary: String
                if audit.outcome == "success" {
                    resultSummary = "v\(audit.old_version)→v\(audit.new_version)"
                } else {
                    resultSummary = audit.reason ?? "blocked"
                }

                let row = EventRow(
                    turnId: audit.turn_id,   // correlate with Activity Log
                    tool: audit.tool,
                    argsSummary: argsSummary,
                    resultSummary: resultSummary,
                    userConfirmed: audit.user_confirmed ? 1 : 0,
                    outcome: audit.outcome,
                    reason: audit.reason,
                    commandFull: nil   // never log soul file content
                )
                _ = try await eventLogRef.append(event: row)
                EchoLogger.app.info("soul.audit recorded tool=\(audit.tool) outcome=\(audit.outcome) v\(audit.old_version)→v\(audit.new_version)")
            } catch {
                // Non-fatal: log but don't crash the notification pump.
                EchoLogger.app.error("soul.audit: failed to decode or persist audit row: \(error)")
            }
        }

        log.info("Brain connected: notification handlers registered")
    }

    // MARK: - set_credentials RPC (step 3)

    /// Read from Keychain and push via set_credentials RPC.
    /// Safe to call multiple times (idempotent on the Python side).
    private func pushCredentialsToBrain() async {
        guard let brain = brainProcess else { return }
        guard case .running = await brain.state else {
            log.info("Brain not running yet - skipping set_credentials (will retry on next connect)")
            return
        }

        do {
            guard let creds = try await keychainStore.loadBedrockCredentials() else {
                log.info("set_credentials skipped - no Keychain entry yet")
                return
            }

            // Never log credential values.
            EchoLogger.storage.logSensitive(
                "set_credentials: preparing params region=\(creds.region) keyLen=\(creds.accessKeyID.value.count)")

            var bedrockDict: [String: AnyCodable] = [
                "access_key_id":     AnyCodable(creds.accessKeyID.value),
                "secret_access_key": AnyCodable(creds.secretAccessKey.value),
                "region":            AnyCodable(creds.region),
            ]
            if let token = creds.sessionToken {
                bedrockDict["session_token"] = AnyCodable(token.value)
            }

            let params = SetCredentialsParams(bedrock: bedrockDict)
            let result: SetCredentialsResult = try await brain.rpcClient.call(
                "set_credentials", params: params)
            log.info("set_credentials RPC ok=\(result.ok)")
        } catch {
            // Non-fatal: brain will return BRAIN_UNHEALTHY on handle_user_message
            // until creds arrive; the ChatViewModel shows that as an inline error.
            //
            // SECURITY: avoid stringifying `error` directly; a remote pydantic
            // validation error can embed the credential input values in its message.
            // Branch on error type: log only the RPC code for remoteError, only the
            // type name (never the description) for all other errors.
            if case let RPCClientError.remoteError(code, _) = error {
                log.warning("set_credentials failed code=\(code)")
            } else {
                // logSensitive: prevents this from appearing in `log collect`
                // output in case the error description contains key-shaped data.
                log.logSensitive("set_credentials failed type=\(type(of: error))")
            }
        }
    }

    // MARK: - initialize RPC (step 3b)

    /// Drive the brain through the `initialize` RPC so SoulManager,
    /// ContextEngine, HeartbeatManager, and SpendTracker are constructed.
    ///
    /// Without this call the Python brain returns "soul_manager not initialized;
    /// call initialize first" for Settings → Soul, and the spend tracker is
    /// never built (Settings → Spend Cap then shows stale zeros).
    ///
    /// Idempotent: safe to call on every (re)connect. The Python handler is
    /// re-entrant and rebuilds the managers; the workdir path is stable across
    /// the app's lifetime.
    private func initializeBrain() async {
        guard let brain = brainProcess else { return }
        guard case .running = await brain.state else {
            log.info("Brain not running yet - skipping initialize (will retry on next connect)")
            return
        }

        // Ensure the workdir tree exists before the brain reaches into it for
        // soul.md / soul.history / memory/*.db.
        do {
            try EchoAppPaths.ensureAllDirectories()
        } catch {
            log.warning("ensureAllDirectories before initialize failed: \(error.localizedDescription)")
        }

        // Pull the monthly spend cap from settings.json if the user has set one;
        // the brain uses this to build its SpendTracker.
        var configDict: [String: AnyCodable] = [:]
        if let data = try? Data(contentsOf: EchoAppPaths.settingsURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let cap = json["monthly_cap_usd"] as? Double {
                configDict["spend_cap_monthly_usd"] = AnyCodable(cap)
            }
        }

        let params = InitializeParams(
            workdir: EchoAppPaths.workdirPath,
            config: configDict.isEmpty ? nil : configDict,
            capabilities: nil
        )

        do {
            let result: InitializeResult = try await brain.rpcClient.call(
                "initialize", params: params)
            log.info("initialize ok version=\(result.version) soul_version=\(result.soul_version)")
        } catch let error as RPCClientError {
            if case let .remoteError(code, message) = error {
                log.warning("initialize RPC failed code=\(code) message=\(message)")
            } else {
                log.warning("initialize RPC failed: \(error.localizedDescription)")
            }
        } catch {
            log.warning("initialize RPC failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Push persisted model config (step 3c)

    /// Push the user's saved model selection (incl. ARN overrides) to the brain.
    ///
    /// Mirrors `ModelsViewModel.applyModelConfig` but runs at startup, without
    /// requiring the user to open Settings → Models first. Reads
    /// `main_model_id` / `main_model_arn` / `reflection_model_id` /
    /// `reflection_model_arn` / `bedrock_region` from settings.json and sends
    /// `set_model_config` to the brain. When an ARN override is present it
    /// supersedes the picker ID.
    ///
    /// Non-fatal on failure; the brain falls back to its compile-time default.
    private func pushPersistedModelConfig() async {
        guard let brain = brainProcess else { return }
        guard case .running = await brain.state else { return }

        guard let data = try? Data(contentsOf: EchoAppPaths.settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            log.info("set_model_config skipped - no settings.json yet")
            return
        }

        // Effective main = ARN override if present and non-empty, else picker.
        let mainPickerID = (json["main_model_id"] as? String) ?? "us.anthropic.claude-sonnet-4-6"
        let mainArn = (json["main_model_arn"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effectiveMain = mainArn.isEmpty ? mainPickerID : mainArn

        let refPickerID = (json["reflection_model_id"] as? String) ?? "us.anthropic.claude-haiku-4-5-20251101-v1:0"
        let refArn = (json["reflection_model_arn"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effectiveRef = refArn.isEmpty ? refPickerID : refArn

        let region = (json["bedrock_region"] as? String) ?? "us-east-1"

        // Never send an empty main_model_id to the brain.
        // This can occur on older installs where neither a picker ID nor an
        // ARN was persisted (both resolved to empty strings).
        guard !effectiveMain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            log.warning("set_model_config (startup) skipped - no main model ID/ARN is configured")
            return
        }

        let params = SetModelConfigParams(
            main_model_id: effectiveMain,
            reflection_model_id: effectiveRef,
            embeddings_model_id: "amazon.titan-embed-text-v2:0",
            region: region
        )

        do {
            let result: SetModelConfigResult = try await brain.rpcClient.call(
                "set_model_config", params: params)
            log.info("set_model_config (startup) ok=\(result.ok) main=\(effectiveMain.prefix(80))…")
        } catch let error as RPCClientError {
            if case let .remoteError(code, message) = error {
                log.warning("set_model_config (startup) failed code=\(code) message=\(message)")
            } else {
                log.warning("set_model_config (startup) failed: \(error.localizedDescription)")
            }
        } catch {
            log.warning("set_model_config (startup) failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Heartbeat config loader

    /// Load HeartbeatScheduler.Config from settings.json.
    /// Falls back to the safe default (disabled, 30 min) if the file is absent or
    /// malformed. The Settings UI writes `heartbeat_enabled`,
    /// `heartbeat_interval_minutes`, and `heartbeat_quiet_hours` into settings.json.
    private func loadHeartbeatConfig() -> HeartbeatScheduler.Config {
        guard let data = try? Data(contentsOf: EchoAppPaths.settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return .defaultConfig
        }
        let enabled         = json["heartbeat_enabled"]          as? Bool   ?? false
        let intervalMinutes = json["heartbeat_interval_minutes"] as? Int    ?? 30
        let quietHours      = json["heartbeat_quiet_hours"]      as? [String]

        return HeartbeatScheduler.Config(
            intervalMinutes: intervalMinutes,
            quietHoursWindow: quietHours,
            enabled: enabled
        )
    }

    // MARK: - Sentry crash reporting

    /// Start Sentry if `crash_reporting_swift_enabled == true` in settings.json.
    /// Called from `applicationDidFinishLaunching` (synchronous read of settings.json);
    /// safe to call on @MainActor because `CrashReporting.start` is nonisolated.
    private func startCrashReportingIfConsented() {
        let consent = loadCrashReportingConsent()
        CrashReporting.start(
            dsn: CrashReporting.resolveDSN(),
            environment: AppDelegate.sentryEnvironment,
            version: AppDelegate.appVersion,
            consent: consent
        )
    }

    /// Read `crash_reporting_swift_enabled` from settings.json.
    /// Returns `false` if the file is absent, malformed, or the key is absent
    /// (privacy-first default: opt-out unless explicitly opted in).
    private func loadCrashReportingConsent() -> Bool {
        guard let data = try? Data(contentsOf: EchoAppPaths.settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return json["crash_reporting_swift_enabled"] as? Bool ?? false
    }

    // MARK: - set_crash_reporting_consent RPC handler

    /// Register the `set_crash_reporting_consent` RPC handler on a live RPCClient.
    ///
    /// Called from `onBrainConnected()` so the handler is registered after every
    /// (re)connect. The Settings pane calls this RPC method.
    ///
    /// Behaviour:
    ///   - Updates `crash_reporting_swift_enabled` in settings.json.
    ///   - On toggle to true: calls `CrashReporting.start(…)`.
    ///   - On toggle to false: calls `CrashReporting.updateConsent(enabled: false)`.
    ///     NOTE: Sentry cannot fully shut down at runtime; an app restart is
    ///     required for a complete stop.  The Settings UX must show:
    ///     "Crash reporting will be fully disabled after restarting Echo."
    ///   - The `python_enabled` flag in the params is persisted to settings.json
    ///     so the Python brain can read it; the Swift side does not act on it.
    private func registerCrashReportingConsentHandler(client: RPCClient) async {
        // Capture stable values before entering the @Sendable closure so
        // we don't need to hop back to @MainActor inside the handler.
        let env     = AppDelegate.sentryEnvironment
        let version = AppDelegate.appVersion

        await client.onRequest("set_crash_reporting_consent") { [weak self] params -> AnyCodable? in
            // Decode params.
            guard let dict = params?.dictionaryValue,
                  let swiftEnabled = dict["swift_enabled"]?.boolValue
            else {
                throw RPCError(code: RPCError.invalidParams,
                               message: "set_crash_reporting_consent: missing swift_enabled",
                               data: nil)
            }
            let pythonEnabled = dict["python_enabled"]?.boolValue ?? false

            // Persist both flags to settings.json on @MainActor.
            do {
                try await MainActor.run {
                    try self?.mergeCrashReportingSettings(
                        swiftEnabled: swiftEnabled,
                        pythonEnabled: pythonEnabled
                    )
                }
            } catch {
                EchoLogger.app.error("set_crash_reporting_consent: failed to persist settings: \(error)")
                throw RPCError(code: RPCError.internalError,
                               message: "Failed to persist consent settings",
                               data: nil)
            }

            // Update Sentry on the Swift side (nonisolated, safe from any context).
            CrashReporting.updateConsent(
                enabled: swiftEnabled,
                environment: env,
                version: version
            )

            EchoLogger.app.info("set_crash_reporting_consent: swift_enabled=\(swiftEnabled) python_enabled=\(pythonEnabled)")
            return AnyCodable(["ok": true])
        }
    }

    /// Atomic read-modify-write of settings.json for crash reporting consent flags.
    private func mergeCrashReportingSettings(swiftEnabled: Bool, pythonEnabled: Bool) throws {
        var existing: [String: Any] = [:]
        if let data = try? Data(contentsOf: EchoAppPaths.settingsURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            existing = json
        }
        existing["crash_reporting_swift_enabled"]  = swiftEnabled
        existing["crash_reporting_python_enabled"] = pythonEnabled
        let data = try JSONSerialization.data(
            withJSONObject: existing,
            options: [.prettyPrinted, .sortedKeys]
        )
        // Ensure the config directory exists (may not exist in test environments).
        try FileManager.default.createDirectory(
            at: EchoAppPaths.configURL, withIntermediateDirectories: true)
        try data.write(to: EchoAppPaths.settingsURL, options: .atomic)
    }

    // MARK: - events.db hash-chain verifier

    /// Verify the prev_hash chain and post a system-role warning message if a
    /// mismatch is found.
    ///
    /// Called from a detached Task after EventLog is open. Non-blocking:
    /// the app continues to start even if verification finds a mismatch.
    /// Boot-time tamper evidence check.
    private func runChainVerifier() async {
        let result: ChainVerificationResult
        do {
            result = try await eventLog.verifyChain()
        } catch {
            EchoLogger.storage.warning("Chain verifier threw: \(error) - skipping verification")
            return
        }

        switch result {
        case .ok:
            EchoLogger.storage.info("Chain verifier: chain intact")
        case .firstMismatchAt(let rowId, let ts):
            let msg = "Activity log appears to have been modified. The first inconsistent row is at \(rowId) (\(ts)). Review the Activity Log."
            EchoLogger.storage.warning("Chain verifier: MISMATCH at rowId=\(rowId) ts=\(ts)")
            // Post the warning as a system-role chat message on @MainActor.
            postSystemChatMessage(msg, isError: true)
        }
    }

    /// Post a system-role message to the ChatViewModel.
    /// Called from `runChainVerifier` which is already on @MainActor (AppDelegate isolation).
    private func postSystemChatMessage(_ text: String, isError: Bool) {
        let vm: ChatViewModel
        if let existing = chatViewModel {
            vm = existing
        } else {
            // ChatViewModel may not exist yet at boot (pre-onboarding path).
            // Create it now so the message is queued and displayed when the window opens.
            guard let brain = brainProcess else { return }
            let newVM = ChatViewModel(rpcClient: brain.rpcClient)
            chatViewModel = newVM
            vm = newVM
        }
        vm.messages.append(ChatMessage.system(text: text, isError: isError))
    }

    // MARK: - Settings window

    private func makeOrGetSettingsWindowController() -> SettingsWindowController {
        if let existing = settingsWindowController { return existing }
        // heartbeatScheduler may be nil before the brain first connects.
        // Provide a transient scheduler if unavailable; the pane degrades gracefully
        // (no live timer control) until the real scheduler is created in onBrainConnected.
        let scheduler = heartbeatScheduler ?? HeartbeatScheduler(
            rpcClient: RPCClient(), eventLog: eventLog
        )
        let coordinator = SettingsCoordinator(
            actionGate: actionGate,
            eventLog: eventLog,
            soulService: soulService,
            heartbeatScheduler: scheduler,
            rpcClient: brainProcess?.rpcClient,
            onRunOnboarding: { [weak self] in
                // Re-run onboarding from Settings → General.
                // Close the settings window first so they don't overlap.
                Task { @MainActor [weak self] in
                    self?.settingsWindowController = nil
                    self?.showOnboarding()
                }
            }
        )
        let wc = SettingsWindowController(coordinator: coordinator)
        // Accessory app: closing Settings must never leave zero foreground windows
        // AND no menu bar; reopen chat as the fallback surface.
        //
        // `openChatWindow()` calls `chatWindowController.show(...)`, which is
        // idempotent: if the chat window already exists it is simply brought to
        // front; if not, a new window is opened. Either way the user always has a
        // foreground surface after dismissing Settings.
        // `applicationShouldTerminateAfterLastWindowClosed` returns false so the
        // process stays alive regardless; this closure is the UX-level guarantee.
        wc.onClose = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Bring existing chat window to front, or open one if none exists.
                // This prevents the app from appearing to have quit when only the
                // menu bar remains after Settings is closed.
                self.openChatWindow()
            }
        }
        settingsWindowController = wc
        return wc
    }
}

// MARK: - MenuBarControllerDelegate

extension AppDelegate: MenuBarControllerDelegate {

    func menuBarDidRequestOpenChat() {
        openChatWindow()
    }

    func menuBarDidRequestSettings(selection: SettingsCategory?) {
        let wc = makeOrGetSettingsWindowController()
        wc.open(selection: selection)
    }
}

// MARK: - NSApplication menu keyboard shortcut (Cmd-,) support
//
// When the user presses Cmd-, the AppKit responder chain fires
// -[NSApplication sendAction:to:from:] looking for orderFrontPreferencesPanel:
// On macOS 13+ with SwiftUI Settings scene this is automatic; for our
// AppKit-managed window we install the target-action manually.
extension AppDelegate {
    @objc func orderFrontPreferencesPanel(_ sender: Any?) {
        menuBarDidRequestSettings(selection: nil)
    }
}
