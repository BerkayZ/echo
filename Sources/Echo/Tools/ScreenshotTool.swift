/// Tools/ScreenshotTool.swift
/// `screen.capture` RPC handler.
///
/// Params:  `{ display_id?: Int, region?: {x,y,width,height}, format: "png"|"jpg" }`
/// Returns: `{ path: String, width: Int, height: Int }`
///
/// Implementation notes:
///   - Uses ScreenCaptureKit exclusively. No deprecated CGWindowList paths.
///   - Writes output to `~/Library/Application Support/Echo/cache/screenshots/`.
///     Filename: `screenshot-<ISO8601>.<ext>`.
///   - 7-day screenshot prune is a scheduled background task.
///   - Permission check: if Screen Recording is not granted, returns RPC error
///     -32000 (toolPermDenied) immediately. Does NOT trigger the OS prompt.
///   - Risk class: read-only safe; ActionGate confirmation not required by default policy.

import Foundation
import ScreenCaptureKit
import CoreGraphics
import ImageIO

// MARK: - Param / Result types

struct ScreenCaptureParams: Codable, Sendable {
    let display_id: Int?
    let region: CaptureRegion?
    let format: String  // "png" | "jpg"
}

struct CaptureRegion: Codable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

struct ScreenCaptureResult: Codable, Sendable {
    let path: String
    let width: Int
    let height: Int
}

// MARK: - ScreenshotTool

/// Implements the `screen.capture` RPC method.
/// Stateless: instantiate once and register with the RPCClient.
final class ScreenshotTool: Sendable {

    private let log = EchoLogger.tools

    // MARK: - Handler (no gate)

    /// Returns an `RPCRequestHandler` closure suitable for `RPCClient.onRequest`.
    /// No-gate variant: no ActionGate or EventLog.
    func makeHandler() -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else { throw RPCError(code: RPCError.internalError, message: "ScreenshotTool deallocated", data: nil) }
            return try await self.handle(params: params)
        }
    }

    // MARK: - Handler (with ActionGate + EventLog)

    /// Routes through ActionGate for audit logging.
    /// screen.capture default policy is .allow, so no dialog appears, but
    /// every call produces an events.db row.
    func makeHandler(actionGate: ActionGate, eventLog: EventLog) -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else { throw RPCError(code: RPCError.internalError, message: "ScreenshotTool deallocated", data: nil) }

            // Extract turn_id from params if present (best-effort).
            let turnId = Self.extractTurnId(params) ?? "unknown"
            let context = GateContext(
                presentation: extractPresentation(params),
                heartbeatTurnId: extractHeartbeatTurnId(params)
            )
            let start = Date()

            // Gate evaluation: screen.capture is always .allow.
            let decision = await actionGate.evaluate(
                tool: "screen.capture",
                args: .generic,
                turnId: turnId,
                context: context
            )

            switch decision {
            case .block(let reason):
                let row = Self.blockedRow(tool: "screen.capture", turnId: turnId, reason: reason, start: start)
                _ = try? await eventLog.append(event: row)
                throw RPCError(code: RPCError.toolPermDenied,
                               message: "screen.capture blocked: \(reason)", data: nil)

            case .confirm(let prompt):
                let choice = await actionGate.presentConfirmation(prompt: prompt)
                await actionGate.record(tool: "screen.capture", args: .generic, decision: choice, turnId: turnId)
                if choice == .cancel {
                    let row = Self.cancelledRow(tool: "screen.capture", turnId: turnId, start: start)
                    _ = try? await eventLog.append(event: row)
                    throw RPCError(code: RPCError.userCancelled, message: "screen.capture cancelled", data: nil)
                }
                // fall through to execute
                fallthrough

            case .allow:
                break
            }

            // Execute.
            do {
                let result = try await self.handle(params: params)
                let durationMs = Int(Date().timeIntervalSince(start) * 1000)
                var row = EventRow(
                    turnId: turnId,
                    tool: "screen.capture",
                    argsSummary: "format=\(extractFormat(params))",
                    resultSummary: nil,
                    userConfirmed: 0,
                    outcome: "success",
                    durationMs: durationMs
                )
                _ = try? await eventLog.append(event: row)
                return result
            } catch let rpcErr as RPCError {
                let durationMs = Int(Date().timeIntervalSince(start) * 1000)
                let row = EventRow(
                    turnId: turnId,
                    tool: "screen.capture",
                    argsSummary: "format=\(extractFormat(params))",
                    resultSummary: "error: \(rpcErr.message.prefix(200))",
                    userConfirmed: 0,
                    outcome: "error",
                    durationMs: durationMs
                )
                _ = try? await eventLog.append(event: row)
                throw rpcErr
            }
        }
    }

    // MARK: - Handler helpers

    private static func extractTurnId(_ params: AnyCodable?) -> String? {
        guard let dict = params?.jsonCompatible as? [String: Any] else { return nil }
        return dict["turn_id"] as? String
    }

    private func extractFormat(_ params: AnyCodable?) -> String {
        guard let dict = params?.jsonCompatible as? [String: Any],
              let fmt = dict["format"] as? String else { return "png" }
        return fmt
    }

    private static func blockedRow(tool: String, turnId: String, reason: String, start: Date) -> EventRow {
        EventRow(
            turnId: turnId, tool: tool,
            userConfirmed: 0, outcome: "blocked", reason: reason,
            durationMs: Int(Date().timeIntervalSince(start) * 1000)
        )
    }

    private static func cancelledRow(tool: String, turnId: String, start: Date) -> EventRow {
        EventRow(
            turnId: turnId, tool: tool,
            userConfirmed: 0, outcome: "cancelled",
            durationMs: Int(Date().timeIntervalSince(start) * 1000)
        )
    }

    // MARK: - Main

    private func handle(params: AnyCodable?) async throws -> AnyCodable? {
        // 1. Permission preflight: fail fast, no OS prompt.
        guard PermissionsCoordinator.isScreenRecordingAuthorized() else {
            log.warning("screen.capture: Screen Recording permission denied")
            throw RPCError(
                code: RPCError.toolPermDenied,
                message: "Screen Recording permission is required for screen.capture. Grant it in System Settings > Privacy & Security > Screen Recording, then restart Echo.",
                data: nil
            )
        }

        // 2. Decode params.
        let captureParams = try decodeParams(params)
        let format = normaliseFormat(captureParams.format)

        // 3. Ensure output directory exists.
        let outDir = EchoAppPaths.screenshotCacheURL
        try EchoAppPaths.ensureDirectory(outDir)

        // 4. Capture.
        let (imageData, width, height) = try await capture(
            displayID: captureParams.display_id,
            region: captureParams.region,
            format: format
        )

        // 5. Write to file.
        let filename = makeFilename(format: format)
        let fileURL  = outDir.appendingPathComponent(filename)
        try imageData.write(to: fileURL, options: .atomic)

        log.info("screen.capture: wrote \(fileURL.path) (\(width)x\(height))")

        let result = ScreenCaptureResult(path: fileURL.path, width: width, height: height)
        let encoded = try JSONEncoder().encode(result)
        let obj = try JSONSerialization.jsonObject(with: encoded)
        return AnyCodable(obj)
    }

    // MARK: - Capture via ScreenCaptureKit

    /// Performs the actual ScreenCaptureKit capture and returns raw image bytes.
    private func capture(
        displayID: Int?,
        region: CaptureRegion?,
        format: String
    ) async throws -> (Data, Int, Int) {
        // Get available content.
        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: false)

        // Resolve target display.
        let display = try resolveDisplay(displayID: displayID, content: content)

        // Build content filter: full display, no window exclusions.
        let filter = SCContentFilter(display: display, excludingWindows: [])

        // Build stream configuration.
        let config = SCStreamConfiguration()

        // Apply region or full display.
        if let reg = region {
            config.sourceRect = CGRect(x: reg.x, y: reg.y,
                                       width: reg.width, height: reg.height)
            config.width  = Int(reg.width)
            config.height = Int(reg.height)
        } else {
            config.width  = display.width
            config.height = display.height
        }

        config.pixelFormat          = kCVPixelFormatType_32BGRA
        config.showsCursor          = false
        config.capturesAudio        = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        // Use SCScreenshotManager (macOS 14.0+) for a single-shot capture.
        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: config)

        // Encode to the requested format.
        let (data, w, h) = try encodeImage(cgImage, format: format)
        return (data, w, h)
    }

    // MARK: - Display resolution

    private func resolveDisplay(
        displayID: Int?,
        content: SCShareableContent
    ) throws -> SCDisplay {
        guard !content.displays.isEmpty else {
            throw RPCError(code: RPCError.internalError,
                           message: "screen.capture: no displays available", data: nil)
        }
        if let id = displayID {
            if let display = content.displays.first(where: { Int($0.displayID) == id }) {
                return display
            }
            throw RPCError(code: RPCError.invalidParams,
                           message: "screen.capture: display_id \(id) not found", data: nil)
        }
        // Default: primary display (CGMainDisplayID()).
        let mainID = CGMainDisplayID()
        return content.displays.first(where: { $0.displayID == mainID })
            ?? content.displays[0]
    }

    // MARK: - Image encoding

    private func encodeImage(_ image: CGImage, format: String) throws -> (Data, Int, Int) {
        let data = NSMutableData()
        let uti  = format == "jpg" ? "public.jpeg" : "public.png"
        guard let dest = CGImageDestinationCreateWithData(
            data, uti as CFString, 1, nil) else {
            throw RPCError(code: RPCError.internalError,
                           message: "screen.capture: could not create image destination", data: nil)
        }

        var props: [CFString: Any] = [:]
        if format == "jpg" {
            props[kCGImageDestinationLossyCompressionQuality] = 0.85
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw RPCError(code: RPCError.internalError,
                           message: "screen.capture: image encoding failed", data: nil)
        }
        return (data as Data, image.width, image.height)
    }

    // MARK: - Helpers

    private func decodeParams(_ params: AnyCodable?) throws -> ScreenCaptureParams {
        guard let params else {
            // Default: PNG, primary display, full frame.
            return ScreenCaptureParams(display_id: nil, region: nil, format: "png")
        }
        let data = try JSONSerialization.data(withJSONObject: params.jsonCompatible)
        do {
            return try JSONDecoder().decode(ScreenCaptureParams.self, from: data)
        } catch {
            throw RPCError(code: RPCError.invalidParams,
                           message: "screen.capture: invalid params: \(error.localizedDescription)",
                           data: nil)
        }
    }

    private func normaliseFormat(_ raw: String) -> String {
        let lower = raw.lowercased()
        return (lower == "jpg" || lower == "jpeg") ? "jpg" : "png"
    }

    private func makeFilename(format: String) -> String {
        let ts = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: ".", with: "-")
        return "screenshot-\(ts).\(format)"
    }
}
