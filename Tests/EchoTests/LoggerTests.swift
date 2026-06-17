/// Tests/EchoTests/LoggerTests.swift
/// Unit tests for EchoLogger and FileLogWriter.

import XCTest
@testable import Echo

final class LoggerTests: XCTestCase {

    // MARK: - EchoLogLevel

    func testLogLevelRawValues() {
        XCTAssertEqual(EchoLogLevel.debug.rawValue,   "DEBUG")
        XCTAssertEqual(EchoLogLevel.info.rawValue,    "INFO")
        XCTAssertEqual(EchoLogLevel.warning.rawValue, "WARNING")
        XCTAssertEqual(EchoLogLevel.error.rawValue,   "ERROR")
    }

    // MARK: - EchoLogger shared instances

    func testSharedLoggersExist() {
        // Confirm each subsystem-scoped logger can be accessed without crashing.
        XCTAssertNotNil(EchoLogger.app)
        XCTAssertNotNil(EchoLogger.brain)
        XCTAssertNotNil(EchoLogger.util)
        XCTAssertNotNil(EchoLogger.storage)
        XCTAssertNotNil(EchoLogger.safety)
        XCTAssertNotNil(EchoLogger.tools)
    }

    // MARK: - Logging does not crash

    func testAllLevelsDoNotCrash() {
        let logger = EchoLogger(subsystem: "com.echo.test", category: "Test")
        // These should all complete without throwing or crashing.
        logger.debug("debug message")
        logger.info("info message")
        logger.warning("warning message")
        logger.error("error message")
    }

    // MARK: - File log directory creation

    func testLogDirectoryIsCreatedOnUse() async throws {
        // Writing via FileLogWriter.shared should cause the directory to exist.
        await FileLogWriter.shared.write("test entry from LoggerTests\n")

        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        let logsDir = appSupport
            .appendingPathComponent("Echo")
            .appendingPathComponent("logs")

        // Give the actor a moment to flush.
        try await Task.sleep(nanoseconds: 100_000_000) // 0.1 s

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: logsDir.path),
            "Logs directory should exist after first write: \(logsDir.path)"
        )
    }

    func testLogFileIsWritable() async throws {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        let logFile = appSupport
            .appendingPathComponent("Echo")
            .appendingPathComponent("logs")
            .appendingPathComponent("echo.log")

        // Trigger a write.
        await FileLogWriter.shared.write("LoggerTests.testLogFileIsWritable\n")
        try await Task.sleep(nanoseconds: 100_000_000) // 0.1 s

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: logFile.path),
            "echo.log should exist after write: \(logFile.path)"
        )
    }
}
