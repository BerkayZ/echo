/// Storage/Workdir.swift
/// Canonical URL / path constants for the Echo Application Support tree.
///
/// All computed properties guard against a missing `applicationSupportDirectory`
/// by falling back to `FileManager.default.temporaryDirectory`.
///
/// Directory creation is lazy; callers invoke `ensureDirectoryExists(_:)` or
/// the individual `ensure*()` helpers before writing.

import Foundation

// MARK: - EchoAppPaths

/// Typed path constants for every node in the app's directory tree.
/// All paths are stable strings; URL variants are also available.
enum EchoAppPaths {

    // MARK: - Root

    /// `~/Library/Application Support/Echo/`
    static var appSupportURL: URL {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("Echo-fallback", isDirectory: true)
        }
        return base.appendingPathComponent("Echo", isDirectory: true)
    }

    // MARK: - workdir/

    static var workdirURL: URL         { appSupportURL.appendingPathComponent("workdir", isDirectory: true) }
    static var workdirPath: String     { workdirURL.path }

    static var soulMDURL: URL          { workdirURL.appendingPathComponent("soul.md") }
    static var heartbeatMDURL: URL     { workdirURL.appendingPathComponent("heartbeat.md") }

    static var soulHistoryURL: URL     { workdirURL.appendingPathComponent("soul.history", isDirectory: true) }
    static var notesURL: URL           { workdirURL.appendingPathComponent("notes", isDirectory: true) }
    static var heartbeatLogURL: URL    { notesURL.appendingPathComponent("heartbeat-log.md") }
    static var heartbeatLogPath: String { heartbeatLogURL.path }

    static var skillsURL: URL          { workdirURL.appendingPathComponent("skills", isDirectory: true) }
    static var attachmentsURL: URL     { workdirURL.appendingPathComponent("attachments", isDirectory: true) }

    // MARK: - Bookmark key

    /// UserDefaults key for the security-scoped bookmark that persists the
    /// user-chosen project directory across launches.
    /// Used by WorkdirSyncViewModel to restore the NSOpenPanel-granted URL.
    static let workdirBookmarkKey: String = "WorkdirSyncBookmark"

    // MARK: - memory/

    static var memoryURL: URL          { appSupportURL.appendingPathComponent("memory", isDirectory: true) }
    static var episodicDBURL: URL      { memoryURL.appendingPathComponent("episodic.db") }
    static var semanticDBURL: URL      { memoryURL.appendingPathComponent("semantic.db") }
    static var proceduralDBURL: URL    { memoryURL.appendingPathComponent("procedural.db") }
    static var eventsDBURL: URL        { memoryURL.appendingPathComponent("events.db") }

    // MARK: - temp/

    static var tempURL: URL            { appSupportURL.appendingPathComponent("temp", isDirectory: true) }
    static func runURL(id: String) -> URL {
        tempURL.appendingPathComponent("runs", isDirectory: true)
               .appendingPathComponent(id, isDirectory: true)
    }

    // MARK: - cache/

    static var cacheURL: URL           { appSupportURL.appendingPathComponent("cache", isDirectory: true) }

    /// `~/Library/Application Support/Echo/cache/screenshots/`
    /// Sink for screen.capture output (7-day prune is a scheduled background task).
    static var screenshotCacheURL: URL { cacheURL.appendingPathComponent("screenshots", isDirectory: true) }
    static var screenshotCachePath: String { screenshotCacheURL.path }

    static var llmCacheURL: URL        { cacheURL.appendingPathComponent("llm", isDirectory: true) }

    // MARK: - logs/

    static var logsURL: URL            { appSupportURL.appendingPathComponent("logs", isDirectory: true) }
    static var echoLogURL: URL         { logsURL.appendingPathComponent("echo.log") }
    static var brainLogURL: URL        { logsURL.appendingPathComponent("brain.log") }
    static var rpcLogURL: URL          { logsURL.appendingPathComponent("rpc.log") }
    static var brainLogPath: String    { brainLogURL.path }

    // MARK: - config/

    static var configURL: URL          { appSupportURL.appendingPathComponent("config", isDirectory: true) }
    static var settingsURL: URL        { configURL.appendingPathComponent("settings.json") }

    // MARK: - Directory bootstrap helpers

    /// Create the full standard directory tree under Application Support.
    /// Safe to call on every launch; all operations are idempotent.
    static func ensureAllDirectories() throws {
        let fm = FileManager.default
        let dirs: [URL] = [
            appSupportURL,
            workdirURL, soulHistoryURL, notesURL, skillsURL, attachmentsURL,
            memoryURL,
            tempURL, tempURL.appendingPathComponent("runs", isDirectory: true),
            cacheURL, screenshotCacheURL, llmCacheURL,
            logsURL,
            configURL,
        ]
        for dir in dirs {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// Create a single directory including intermediates.
    static func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: nil)
    }
}

// MARK: - EchoWorkdir (back-compat alias for BrainProcess)

/// Alias kept so `BrainProcess.swift` continues to compile without changes.
/// New code should use `EchoAppPaths` directly.
enum EchoWorkdir {
    static var workdirPath: String     { EchoAppPaths.workdirPath }
    static var heartbeatLogPath: String { EchoAppPaths.heartbeatLogPath }
    static var brainLogPath: String    { EchoAppPaths.brainLogPath }
}
