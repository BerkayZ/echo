/// Tools/AccessibilityTool.swift
/// screen.get_ax_tree and screen.analyze RPC handlers.
///
/// screen.get_ax_tree: params {bundle_id?, pid?} -> {tree}
///   Walks AXUIElement hierarchy for the target app (or frontmost if both nil).
///   Bounded by max_depth (default 10) and max_nodes (default 2000).
///   5-second hard timeout -> -32002.
///   Permission check: AXIsProcessTrusted() -> -32000 if not granted.
///   Tier-bump: routes through ActionGate with .screenAnalyze(targetBundleId).
///
/// screen.analyze: params {include_ax_tree: bool} -> {screenshot_path, ax_tree?}
///   Combines a ScreenshotTool capture with an optional AX walk of the frontmost app.
///   Always routes through ActionGate with .screenAnalyze(targetBundleId) for
///   tier-bump detection.
///
/// Bundle-id resolution from pid: NSRunningApplication(processIdentifier:),
/// the canonical path for resolving a pid to bundleIdentifier on macOS.
///
/// AX walk runs on a DispatchQueue(qos: .userInitiated) background queue
/// because AX extraction can be 100s of ms and must never block the actor.

import Foundation
import AppKit
import ApplicationServices

// MARK: - Param / Result types

struct GetAXTreeParams: Codable, Sendable {
    let bundle_id: String?
    let pid: Int32?
    let max_depth: Int?
    let max_nodes: Int?
}

struct AnalyzeParams: Codable, Sendable {
    let include_ax_tree: Bool
    let target_bundle_id: String?   // optional override; if nil, frontmost is used
}

// MARK: - AX Tree node

/// One node in the AX tree dump.  Recursive.
struct AXTreeNode: Codable, Sendable {
    let role: String
    let roleDescription: String?
    let identifier: String?
    let label: String?
    let value: String?
    let position: PositionValue?
    let size: SizeValue?
    let children: [AXTreeNode]

    struct PositionValue: Codable, Sendable { let x: Double; let y: Double }
    struct SizeValue:     Codable, Sendable { let width: Double; let height: Double }
}

// MARK: - AX Walker

/// Synchronous AX walker: call from a background DispatchQueue only.
///
/// Uses Carbon AXUIElement API (the only supported path for AX access on macOS 14).
/// Password fields: AXValue is intentionally masked by AppKit/AccessibilityServices
/// for kAXSecureTextField; the walker returns nil for the value in those cases,
/// which is the correct behaviour.
enum AXWalker {

    /// Maximum walking time in seconds.  The Task deadline is enforced in the
    /// caller; the walker itself has no async checkpoints.
    static let hardTimeoutSeconds: TimeInterval = 5.0

    static let defaultMaxDepth = 10
    static let defaultMaxNodes = 2_000

    /// Walk from `element` up to `maxDepth` levels.
    /// `nodeCount` is an inout budget that the walk decrements; when it reaches
    /// 0 the walk prunes all further children.
    static func walk(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        nodeCount: inout Int
    ) -> AXTreeNode {
        nodeCount -= 1

        let role = stringAttr(element, kAXRoleAttribute) ?? "AXUnknown"
        let roleDesc = stringAttr(element, kAXRoleDescriptionAttribute)
        let identifier = stringAttr(element, kAXIdentifierAttribute)
        let label = stringAttr(element, kAXTitleAttribute)
            ?? stringAttr(element, kAXDescriptionAttribute)

        // Value: skip secure text fields; AppKit masks them but we guard
        // explicitly to avoid surfacing empty strings that look like value leaks.
        let isSecure = (role == "AXSecureTextField")
        let value = isSecure ? nil : stringAttr(element, kAXValueAttribute)

        // Position / size from AXFrame (single attribute).
        var position: AXTreeNode.PositionValue? = nil
        var size:     AXTreeNode.SizeValue?     = nil
        if let frame = frameAttr(element) {
            position = .init(x: frame.origin.x,    y: frame.origin.y)
            size     = .init(width: frame.size.width, height: frame.size.height)
        }

        // Children.
        var children: [AXTreeNode] = []
        if depth < maxDepth && nodeCount > 0 {
            if let childElements = childrenAttr(element) {
                for child in childElements {
                    if nodeCount <= 0 { break }
                    children.append(walk(element: child, depth: depth + 1,
                                         maxDepth: maxDepth, nodeCount: &nodeCount))
                }
            }
        }

        return AXTreeNode(
            role: role,
            roleDescription: roleDesc,
            identifier: identifier,
            label: label,
            value: value,
            position: position,
            size: size,
            children: children
        )
    }

    // MARK: - Attribute helpers (no force-unwraps)

    private static func stringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &value) == .success,
              let v = value,
              CFGetTypeID(v) == CFStringGetTypeID() else { return nil }
        return (v as! CFString) as String
    }

    private static func childrenAttr(_ el: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &value) == .success,
              let v = value,
              CFGetTypeID(v) == CFArrayGetTypeID() else { return nil }
        let arr = v as! CFArray
        var result: [AXUIElement] = []
        for i in 0 ..< CFArrayGetCount(arr) {
            // CFArrayGetValueAtIndex returns a raw UnsafeRawPointer inside the CF array;
            // AXUIElement is a CFTypeRef so this bridging is safe.
            let raw = CFArrayGetValueAtIndex(arr, i)
            let el = unsafeBitCast(raw, to: AXUIElement.self)
            result.append(el)
        }
        return result
    }

    private static func frameAttr(_ el: AXUIElement) -> CGRect? {
        // AXFrame is available on macOS 10.13+ as a convenience attribute.
        // Fallback: compute from AXPosition + AXSize if needed.
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?

        if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
           AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let pRef = posRef, let sRef = sizeRef {
            var pt  = CGPoint.zero
            var sz  = CGSize.zero
            if AXValueGetValue(pRef as! AXValue, AXValueType.cgPoint, &pt) &&
               AXValueGetValue(sRef as! AXValue, AXValueType.cgSize, &sz) {
                return CGRect(origin: pt, size: sz)
            }
        }
        return nil
    }

    // MARK: - Root element resolution

    /// Resolve the root AXUIElement for a target described by `bundleId` and/or `pid`.
    ///
    /// Priority:
    ///   1. `pid` is provided → AXUIElementCreateApplication(pid)
    ///   2. `bundleId` is provided → resolve pid via NSRunningApplication
    ///   3. Both nil → frontmost application
    ///
    /// Bundle-id resolution from pid: NSRunningApplication(processIdentifier:) is
    /// the canonical macOS path for bundle_id resolution.
    ///
    /// Returns (element, resolvedBundleId) or throws RPCError.
    static func resolveRoot(
        bundleId: String?,
        pid: Int32?
    ) throws -> (AXUIElement, String?) {
        if let p = pid {
            let element = AXUIElementCreateApplication(p)
            // Resolve bundle id from pid for tier-bump detection.
            let app = NSRunningApplication(processIdentifier: p)
            return (element, app?.bundleIdentifier)
        }

        if let b = bundleId {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: b)
            guard let app = apps.first else {
                throw RPCError(
                    code: RPCError.invalidParams,
                    message: "screen.get_ax_tree: no running application with bundle_id '\(b)'",
                    data: nil
                )
            }
            return (AXUIElementCreateApplication(app.processIdentifier), b)
        }

        // Frontmost.
        guard let app = NSWorkspace.shared.frontmostApplication else {
            throw RPCError(
                code: RPCError.internalError,
                message: "screen.get_ax_tree: no frontmost application",
                data: nil
            )
        }
        return (AXUIElementCreateApplication(app.processIdentifier), app.bundleIdentifier)
    }
}

// MARK: - AccessibilityTool

/// Implements screen.get_ax_tree and screen.analyze RPC methods.
/// Stateless: one instance per app lifetime, registered in ToolRegistry.
final class AccessibilityTool: Sendable {

    private let log = EchoLogger.tools
    private let screenshotTool: ScreenshotTool

    /// Background queue for AX walks (must NOT block the actor / main thread).
    private static let axQueue = DispatchQueue(
        label: "com.echo.tools.ax-walker",
        qos: .userInitiated
    )

    init(screenshotTool: ScreenshotTool = ScreenshotTool()) {
        self.screenshotTool = screenshotTool
    }

    // MARK: - screen.get_ax_tree handler

    func makeGetAXTreeHandler(actionGate: ActionGate, eventLog: EventLog) -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else {
                throw RPCError(code: RPCError.internalError,
                               message: "AccessibilityTool deallocated", data: nil)
            }
            return try await self.handleGetAXTree(params: params,
                                                   actionGate: actionGate,
                                                   eventLog: eventLog)
        }
    }

    // MARK: - screen.analyze handler

    func makeAnalyzeHandler(actionGate: ActionGate, eventLog: EventLog) -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else {
                throw RPCError(code: RPCError.internalError,
                               message: "AccessibilityTool deallocated", data: nil)
            }
            return try await self.handleAnalyze(params: params,
                                                 actionGate: actionGate,
                                                 eventLog: eventLog)
        }
    }

    // MARK: - Core: screen.get_ax_tree

    private func handleGetAXTree(
        params: AnyCodable?,
        actionGate: ActionGate,
        eventLog: EventLog
    ) async throws -> AnyCodable? {

        let start = Date()
        let decoded = try decodeGetAXTreeParams(params)
        let turnId  = Self.extractTurnId(params) ?? "unknown"
        let maxDepth = decoded.max_depth ?? AXWalker.defaultMaxDepth
        let maxNodes = decoded.max_nodes ?? AXWalker.defaultMaxNodes

        // Resolve bundle id for tier-bump before gate evaluation.
        let (_, resolvedBundleId) = try resolveRootForGate(
            bundleId: decoded.bundle_id, pid: decoded.pid)

        // Gate evaluation: screen.get_ax_tree default policy is .allow (audit only).
        let decision = await actionGate.evaluate(
            tool: "screen.get_ax_tree",
            args: .screenAnalyze(targetBundleId: resolvedBundleId),
            turnId: turnId,
            context: GateContext(
                presentation: extractPresentation(params),
                heartbeatTurnId: extractHeartbeatTurnId(params)
            )
        )

        switch decision {
        case .block(let reason):
            let row = Self.makeRow(tool: "screen.get_ax_tree", turnId: turnId,
                                   outcome: "blocked", reason: reason, start: start)
            _ = try? await eventLog.append(event: row)
            throw RPCError(code: RPCError.toolPermDenied,
                           message: "screen.get_ax_tree blocked: \(reason)", data: nil)

        case .confirm(let prompt):
            let choice = await actionGate.presentConfirmation(prompt: prompt)
            await actionGate.record(tool: "screen.get_ax_tree",
                                     args: .screenAnalyze(targetBundleId: resolvedBundleId),
                                     decision: choice, turnId: turnId)
            if choice == .cancel {
                let row = Self.makeRow(tool: "screen.get_ax_tree", turnId: turnId,
                                       outcome: "cancelled", start: start)
                _ = try? await eventLog.append(event: row)
                throw RPCError(code: RPCError.userCancelled,
                               message: "screen.get_ax_tree cancelled", data: nil)
            }
            fallthrough

        case .allow:
            break
        }

        // Permission check.
        guard AXIsProcessTrusted() else {
            let row = Self.makeRow(tool: "screen.get_ax_tree", turnId: turnId,
                                   outcome: "error",
                                   reason: "accessibility_permission_denied", start: start)
            _ = try? await eventLog.append(event: row)
            throw RPCError(code: RPCError.toolPermDenied,
                           message: "Accessibility permission required. Grant it in System Settings > Privacy & Security > Accessibility.",
                           data: nil)
        }

        // Run the walk on a background queue with a 5s hard timeout.
        let (tree, nodeCount) = try await walkWithTimeout(
            bundleId: decoded.bundle_id,
            pid: decoded.pid,
            maxDepth: maxDepth,
            maxNodes: maxNodes
        )

        let durationMs = Int(Date().timeIntervalSince(start) * 1000)
        let rootLabel = tree.label ?? tree.role
        let argsSummary = "bundle_id=\(decoded.bundle_id ?? "nil") pid=\(decoded.pid.map(String.init) ?? "nil")"
        let resultSummary = "ax_tree: \(nodeCount) nodes, root=\(rootLabel)"

        let row = EventRow(
            turnId: turnId,
            tool: "screen.get_ax_tree",
            argsSummary: argsSummary,
            resultSummary: resultSummary,
            userConfirmed: 0,
            outcome: "success",
            durationMs: durationMs
        )
        _ = try? await eventLog.append(event: row)

        log.info("screen.get_ax_tree: \(nodeCount) nodes in \(durationMs)ms target=\(resolvedBundleId ?? "nil")")

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let treeData = try encoder.encode(tree)
        let treeObj  = try JSONSerialization.jsonObject(with: treeData)
        let resultDict: [String: Any] = ["tree": treeObj]
        return AnyCodable(resultDict)
    }

    // MARK: - Core: screen.analyze

    private func handleAnalyze(
        params: AnyCodable?,
        actionGate: ActionGate,
        eventLog: EventLog
    ) async throws -> AnyCodable? {

        let start  = Date()
        let decoded = try decodeAnalyzeParams(params)
        let turnId  = Self.extractTurnId(params) ?? "unknown"

        // Resolve the target bundle_id for tier-bump.
        // screen.analyze always operates on the frontmost app unless
        // target_bundle_id is explicitly set in params.
        let targetBundleId: String?
        if let explicit = decoded.target_bundle_id {
            targetBundleId = explicit
        } else {
            targetBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }

        // Gate evaluation: screen.analyze default policy is .allow (audit only).
        let decision = await actionGate.evaluate(
            tool: "screen.analyze",
            args: .screenAnalyze(targetBundleId: targetBundleId),
            turnId: turnId,
            context: GateContext(
                presentation: extractPresentation(params),
                heartbeatTurnId: extractHeartbeatTurnId(params)
            )
        )

        switch decision {
        case .block(let reason):
            let row = Self.makeRow(tool: "screen.analyze", turnId: turnId,
                                   outcome: "blocked", reason: reason, start: start)
            _ = try? await eventLog.append(event: row)
            throw RPCError(code: RPCError.toolPermDenied,
                           message: "screen.analyze blocked: \(reason)", data: nil)

        case .confirm(let prompt):
            let choice = await actionGate.presentConfirmation(prompt: prompt)
            await actionGate.record(tool: "screen.analyze",
                                     args: .screenAnalyze(targetBundleId: targetBundleId),
                                     decision: choice, turnId: turnId)
            if choice == .cancel {
                let row = Self.makeRow(tool: "screen.analyze", turnId: turnId,
                                       outcome: "cancelled", start: start)
                _ = try? await eventLog.append(event: row)
                throw RPCError(code: RPCError.userCancelled,
                               message: "screen.analyze cancelled", data: nil)
            }
            fallthrough

        case .allow:
            break
        }

        // Screenshot (reuse ScreenshotTool.makeHandler internal path).
        let screenshotHandler = screenshotTool.makeHandler()
        let screenshotParams: [String: Any] = ["format": "png",
                                                "turn_id": turnId]
        var screenshotPath: String = ""
        do {
            let screenshotResult = try await screenshotHandler(AnyCodable(screenshotParams))
            if let dict = screenshotResult?.dictionaryValue,
               let p = dict["path"]?.stringValue {
                screenshotPath = p
            }
        } catch {
            // Screenshot failure is not fatal for the combined call;
            // we propagate the error but do write an audit row first.
            let row = Self.makeRow(tool: "screen.analyze", turnId: turnId,
                                   outcome: "error",
                                   reason: "screenshot_failed",
                                   start: start)
            _ = try? await eventLog.append(event: row)
            throw error
        }

        // Optional AX tree (frontmost app, no bundle_id/pid override here).
        var axTreeObj: Any? = nil
        var axNodeCount = 0

        if decoded.include_ax_tree {
            guard AXIsProcessTrusted() else {
                // AX tree is optional in screen.analyze; return screenshot-only
                // result but note the missing permission in the audit.
                let durationMs = Int(Date().timeIntervalSince(start) * 1000)
                let row = EventRow(
                    turnId: turnId,
                    tool: "screen.analyze",
                    argsSummary: "include_ax_tree=true target_bundle_id=\(targetBundleId ?? "nil")",
                    resultSummary: "screenshot=\(screenshotPath); ax=unavailable(no_permission)",
                    userConfirmed: 0,
                    outcome: "success",
                    reason: "ax_permission_denied",
                    durationMs: durationMs
                )
                _ = try? await eventLog.append(event: row)
                let result: [String: Any] = ["screenshot_path": screenshotPath]
                return AnyCodable(result)
            }

            if let (tree, count) = try? await walkWithTimeout(
                bundleId: nil, pid: nil,
                maxDepth: AXWalker.defaultMaxDepth,
                maxNodes: AXWalker.defaultMaxNodes
            ) {
                axNodeCount = count
                let encoder = JSONEncoder()
                encoder.keyEncodingStrategy = .convertToSnakeCase
                if let data = try? encoder.encode(tree),
                   let obj = try? JSONSerialization.jsonObject(with: data) {
                    axTreeObj = obj
                }
            }
        }

        let durationMs = Int(Date().timeIntervalSince(start) * 1000)
        let argsSummary = "include_ax_tree=\(decoded.include_ax_tree) target_bundle_id=\(targetBundleId ?? "nil")"
        let axSummary   = decoded.include_ax_tree ? "; ax=\(axNodeCount) nodes" : ""
        let resultSummary = "screenshot=\(screenshotPath)\(axSummary)"

        let row = EventRow(
            turnId: turnId,
            tool: "screen.analyze",
            argsSummary: argsSummary,
            resultSummary: resultSummary,
            userConfirmed: 0,
            outcome: "success",
            durationMs: durationMs
        )
        _ = try? await eventLog.append(event: row)

        log.info("screen.analyze: screenshot=\(screenshotPath) ax_nodes=\(axNodeCount) in \(durationMs)ms")

        var resultDict: [String: Any] = ["screenshot_path": screenshotPath]
        if let tree = axTreeObj {
            resultDict["ax_tree"] = tree
        }
        return AnyCodable(resultDict)
    }

    // MARK: - Walk with 5-second timeout

    /// Dispatches the AX walk to `axQueue` and enforces the 5-second hard timeout.
    /// Returns (root node, total node count) or throws -32002 on timeout.
    private func walkWithTimeout(
        bundleId: String?,
        pid: Int32?,
        maxDepth: Int,
        maxNodes: Int
    ) async throws -> (AXTreeNode, Int) {
        let budget = maxNodes

        return try await withThrowingTaskGroup(of: (AXTreeNode, Int).self) { group in
            // Worker task: AX walk on background queue.
            group.addTask {
                try await withCheckedThrowingContinuation { continuation in
                    Self.axQueue.async {
                        do {
                            let (rootElement, _) = try AXWalker.resolveRoot(
                                bundleId: bundleId, pid: pid)
                            var nodeCount = budget
                            let tree = AXWalker.walk(
                                element: rootElement,
                                depth: 0,
                                maxDepth: maxDepth,
                                nodeCount: &nodeCount
                            )
                            let used = budget - nodeCount
                            continuation.resume(returning: (tree, used))
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }

            // Timeout task.
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(AXWalker.hardTimeoutSeconds * 1_000_000_000))
                throw RPCError(
                    code: RPCError.timeout,
                    message: "screen.get_ax_tree: AX walk did not complete within \(Int(AXWalker.hardTimeoutSeconds))s",
                    data: nil
                )
            }

            // First to complete wins; cancel the other.
            if let result = try await group.next() {
                group.cancelAll()
                return result
            }
            throw RPCError(code: RPCError.internalError,
                           message: "screen.get_ax_tree: unexpected empty task group", data: nil)
        }
    }

    // MARK: - Gate helper (resolve bundle id without throwing on "no app")

    /// Resolves (element, bundleId) for gate evaluation only.
    /// Unlike AXWalker.resolveRoot this does NOT throw if there's no frontmost app;
    /// it returns nil bundleId, which ActionGate treats as non-Echo (tier-bump applies).
    private func resolveRootForGate(
        bundleId: String?,
        pid: Int32?
    ) throws -> (AXUIElement?, String?) {
        if let p = pid {
            let app = NSRunningApplication(processIdentifier: p)
            return (AXUIElementCreateApplication(p), app?.bundleIdentifier)
        }
        if let b = bundleId {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: b)
            if let app = apps.first {
                return (AXUIElementCreateApplication(app.processIdentifier), b)
            }
            // Bundle id provided but app not running; gate should still evaluate.
            return (nil, b)
        }
        // Frontmost.
        return (nil, NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    // MARK: - Param decoders

    private func decodeGetAXTreeParams(_ params: AnyCodable?) throws -> GetAXTreeParams {
        guard let params else {
            return GetAXTreeParams(bundle_id: nil, pid: nil,
                                    max_depth: nil, max_nodes: nil)
        }
        let data = try JSONSerialization.data(withJSONObject: params.jsonCompatible)
        do {
            return try JSONDecoder().decode(GetAXTreeParams.self, from: data)
        } catch {
            throw RPCError(code: RPCError.invalidParams,
                           message: "screen.get_ax_tree: invalid params: \(error.localizedDescription)",
                           data: nil)
        }
    }

    private func decodeAnalyzeParams(_ params: AnyCodable?) throws -> AnalyzeParams {
        guard let params else {
            return AnalyzeParams(include_ax_tree: false, target_bundle_id: nil)
        }
        let data = try JSONSerialization.data(withJSONObject: params.jsonCompatible)
        do {
            return try JSONDecoder().decode(AnalyzeParams.self, from: data)
        } catch {
            throw RPCError(code: RPCError.invalidParams,
                           message: "screen.analyze: invalid params: \(error.localizedDescription)",
                           data: nil)
        }
    }

    // MARK: - Shared helpers

    private static func extractTurnId(_ params: AnyCodable?) -> String? {
        guard let dict = params?.dictionaryValue else { return nil }
        return dict["turn_id"]?.stringValue
    }

    private static func makeRow(
        tool: String,
        turnId: String,
        outcome: String,
        reason: String? = nil,
        start: Date
    ) -> EventRow {
        EventRow(
            turnId: turnId,
            tool: tool,
            userConfirmed: 0,
            outcome: outcome,
            reason: reason,
            durationMs: Int(Date().timeIntervalSince(start) * 1000)
        )
    }
}
