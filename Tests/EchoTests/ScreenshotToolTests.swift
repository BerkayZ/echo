/// Tests/EchoTests/ScreenshotToolTests.swift
/// Integration tests for ScreenshotTool.
///
/// Test policy:
///   - If Screen Recording permission is denied (e.g., CI / headless),
///     the test SKIPs with a logged reason - it is NOT a failure.
///   - The capture test writes to the real screenshot cache directory and
///     asserts the file exists and has non-zero size.
///
/// Run:  swift test --enable-xctest --disable-swift-testing

import XCTest
@testable import Echo

final class ScreenshotToolTests: XCTestCase {

    // MARK: - Helpers

    private func skipIfNoPermission(file: StaticString = #file, line: UInt = #line) -> Bool {
        if PermissionsCoordinator.isScreenRecordingAuthorized() { return false }
        // Avoid XCTContext.runActivity in async context (crashes on Xcode 26 runner).
        print("[SKIP] ScreenshotToolTests: Screen Recording TCC not granted; skipping integration test (expected in CI)")
        return true
    }

    // MARK: - T1: screen.capture writes a non-empty PNG file

    func testCaptureWritesPNG() async throws {
        if skipIfNoPermission() { return }

        let tool = ScreenshotTool()
        let handler = tool.makeHandler()

        // Params: default display, PNG.
        let paramsObj: [String: Any] = ["format": "png"]
        let params = AnyCodable(paramsObj)

        let result = try await handler(params)
        let dict = try XCTUnwrap(result?.dictionaryValue,
                                 "result should be a dictionary")

        let path = try XCTUnwrap(dict["path"]?.stringValue, "result.path should be a string")
        let width  = try XCTUnwrap(dict["width"]?.intValue,  "result.width should be an int")
        let height = try XCTUnwrap(dict["height"]?.intValue, "result.height should be an int")

        XCTAssertTrue(path.hasSuffix(".png"), "output file should have .png extension; got: \(path)")
        XCTAssertGreaterThan(width,  0, "width should be > 0")
        XCTAssertGreaterThan(height, 0, "height should be > 0")

        XCTAssertTrue(FileManager.default.fileExists(atPath: path),
                      "screenshot file should exist at \(path)")

        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        let size = attrs[.size] as? Int ?? 0
        XCTAssertGreaterThan(size, 0, "screenshot file should not be empty")

        // Confirm it's inside the expected cache directory.
        XCTAssertTrue(path.hasPrefix(EchoAppPaths.screenshotCachePath),
                      "output should be inside cache/screenshots; got: \(path)")

        print("[PASS] testCaptureWritesPNG: \(path) (\(width)x\(height), \(size) bytes)")

        // Clean up test artifact.
        try? FileManager.default.removeItem(atPath: path)
    }

    // MARK: - T2: screen.capture writes a non-empty JPG file

    func testCaptureWritesJPG() async throws {
        if skipIfNoPermission() { return }

        let tool = ScreenshotTool()
        let handler = tool.makeHandler()

        let paramsObj: [String: Any] = ["format": "jpg"]
        let result = try await handler(AnyCodable(paramsObj))
        let dict = try XCTUnwrap(result?.dictionaryValue)
        let path = try XCTUnwrap(dict["path"]?.stringValue)

        XCTAssertTrue(path.hasSuffix(".jpg"), "output should have .jpg extension")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))

        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertGreaterThan(attrs[.size] as? Int ?? 0, 0)

        print("[PASS] testCaptureWritesJPG: \(path)")
        try? FileManager.default.removeItem(atPath: path)
    }

    // MARK: - T3: Permission denied → -32000 error

    func testPermissionDeniedReturnsToolPermError() async throws {
        // This test only runs when Screen Recording is NOT granted.
        // If it IS granted, we can't test the denied path, so skip.
        guard !PermissionsCoordinator.isScreenRecordingAuthorized() else {
            print("[SKIP] testPermissionDeniedReturnsToolPermError: permission is granted; cannot test denied path")
            return
        }

        let tool = ScreenshotTool()
        let handler = tool.makeHandler()

        do {
            _ = try await handler(AnyCodable(["format": "png"]))
            XCTFail("Expected RPCError to be thrown when Screen Recording is denied")
        } catch let rpcErr as RPCError {
            XCTAssertEqual(rpcErr.code, RPCError.toolPermDenied,
                           "error code should be -32000 (toolPermDenied)")
            XCTAssertTrue(rpcErr.message.contains("Screen Recording"),
                          "error message should mention Screen Recording")
            print("[PASS] testPermissionDeniedReturnsToolPermError: got -32000 as expected")
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    // MARK: - T4: Invalid format falls back to PNG (normalisation)

    func testNormalisedFormatIsJPG() async throws {
        if skipIfNoPermission() { return }

        let tool = ScreenshotTool()
        let handler = tool.makeHandler()

        // "jpeg" should normalise to "jpg"
        let result = try await handler(AnyCodable(["format": "jpeg"]))
        let dict = try XCTUnwrap(result?.dictionaryValue)
        let path = try XCTUnwrap(dict["path"]?.stringValue)
        XCTAssertTrue(path.hasSuffix(".jpg"), "jpeg should normalise to .jpg extension")

        print("[PASS] testNormalisedFormatIsJPG: \(path)")
        try? FileManager.default.removeItem(atPath: path)
    }
}
