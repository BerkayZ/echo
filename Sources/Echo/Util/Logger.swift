/// Util/Logger.swift
/// Structured logger: writes to OSLog and to
/// ~/Library/Application Support/Echo/logs/echo.log.
/// Creates the logs directory on first use.

import Foundation
import OSLog

// MARK: - Log level

public enum EchoLogLevel: String, Sendable {
    case debug   = "DEBUG"
    case info    = "INFO"
    case warning = "WARNING"
    case error   = "ERROR"
}

// MARK: - EchoLogger

/// Thread-safe, structured logger.
/// All writes to the file are serialised through a dedicated actor.
public final class EchoLogger: Sendable {

    // Subsystem follows the com.echo.<module> convention.
    public static let app     = EchoLogger(subsystem: "com.echo.app",     category: "App")
    public static let brain   = EchoLogger(subsystem: "com.echo.brain",   category: "Brain")
    public static let util    = EchoLogger(subsystem: "com.echo.util",    category: "Util")
    public static let storage = EchoLogger(subsystem: "com.echo.storage", category: "Storage")
    public static let safety  = EchoLogger(subsystem: "com.echo.safety",  category: "Safety")
    public static let tools   = EchoLogger(subsystem: "com.echo.tools",   category: "Tools")

    private let oslog: os.Logger
    private let category: String

    public init(subsystem: String, category: String) {
        self.oslog    = os.Logger(subsystem: subsystem, category: category)
        self.category = category
    }

    // MARK: Public logging methods

    /// Log a debug-level message.
    ///
    /// Privacy convention:
    ///   - `.debug` entries use `.private` in OSLog so that message text is
    ///     redacted in `log collect` output by default. Only log text at this
    ///     level that is safe to appear in console during active development.
    ///   - `.info` and above use `.public` so operators can see them.
    ///   - Use `logSensitive(_:)` for any string that may contain credentials
    ///     or PII; it always forces `.private` at the `.debug` OSLog level.
    public func debug(_ message: String,
                      file: String = #fileID,
                      function: String = #function,
                      line: Int = #line) {
        log(.debug, message, file: file, function: function, line: line)
    }

    public func info(_ message: String,
                     file: String = #fileID,
                     function: String = #function,
                     line: Int = #line) {
        log(.info, message, file: file, function: function, line: line)
    }

    public func warning(_ message: String,
                        file: String = #fileID,
                        function: String = #function,
                        line: Int = #line) {
        log(.warning, message, file: file, function: function, line: line)
    }

    public func error(_ message: String,
                      file: String = #fileID,
                      function: String = #function,
                      line: Int = #line) {
        log(.error, message, file: file, function: function, line: line)
    }

    /// Log a message that may contain sensitive data (credentials, PII, keys).
    /// Always emitted at OSLog `.debug` level with `.private` privacy so the
    /// text is redacted in `log collect` output.
    ///
    /// Callers must never pass raw credential values even here; use a summary
    /// such as "setting bedrock key (len=\(key.count))" rather than the key
    /// itself. This method exists as a convention anchor so code review can
    /// grep for all sensitive-data logging sites.
    public func logSensitive(_ message: String,
                             file: String = #fileID,
                             function: String = #function,
                             line: Int = #line) {
        let entry = format(level: .debug, message: message, file: file,
                           function: function, line: line)
        // Always private; never elevated to .public.
        oslog.debug("\(entry, privacy: .private)")
        let lineEntry = entry + "\n"
        Task.detached(priority: .utility) {
            await FileLogWriter.shared.write(lineEntry)
        }
    }

    // MARK: Private

    private func log(_ level: EchoLogLevel,
                     _ message: String,
                     file: String,
                     function: String,
                     line: Int) {
        let entry = format(level: level, message: message, file: file, function: function, line: line)

        // Write to OSLog.
        // .debug: use .private so message text is redacted by default.
        // .info+: use .public so operators can trace normal operation.
        switch level {
        case .debug:   oslog.debug("\(entry, privacy: .private)")
        case .info:    oslog.info("\(entry, privacy: .public)")
        case .warning: oslog.warning("\(entry, privacy: .public)")
        case .error:   oslog.error("\(entry, privacy: .public)")
        }

        // Write to file asynchronously; failures are intentionally silent to
        // avoid recursion and to keep the hot path non-blocking.
        let lineEntry = entry + "\n"
        Task.detached(priority: .utility) {
            await FileLogWriter.shared.write(lineEntry)
        }
    }

    private func format(level: EchoLogLevel,
                        message: String,
                        file: String,
                        function: String,
                        line: Int) -> String {
        let ts = ISO8601DateFormatter().string(from: Date())
        let src = "\(file):\(line)"
        return "[\(ts)] [\(level.rawValue)] [\(category)] [\(src)] \(message)"
    }
}

// MARK: - FileLogWriter

/// Serial actor that owns the file handle and directory bootstrap.
actor FileLogWriter {

    static let shared = FileLogWriter()

    private var handle: FileHandle?

    /// Returns the path: ~/Library/Application Support/Echo/logs/echo.log
    /// Falls back to a temp-directory path if the standard directory is
    /// unavailable (no force-unwrap).
    private static var logFileURL: URL {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("echo-fallback.log")
        }
        return appSupport
            .appendingPathComponent("Echo", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("echo.log")
    }

    private init() {}

    func write(_ text: String) {
        guard let handle = openHandleIfNeeded() else { return }
        guard let data = text.data(using: .utf8) else { return }
        do {
            try handle.seekToEnd()
            handle.write(data)
        } catch {
            // Intentionally silent; OSLog is the primary log path.
        }
    }

    // Lazily creates the directory + file and opens a file handle.
    private func openHandleIfNeeded() -> FileHandle? {
        if let h = handle { return h }

        let url = FileLogWriter.logFileURL
        let dir = url.deletingLastPathComponent()

        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: nil
            )
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            let h = try FileHandle(forWritingTo: url)
            handle = h
            return h
        } catch {
            // Cannot open log file; OSLog is still active.
            return nil
        }
    }
}
