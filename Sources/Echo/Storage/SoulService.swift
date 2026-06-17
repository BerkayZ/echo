/// Storage/SoulService.swift
/// Data layer for the soul.md rollback UI and the SoulWatcher.
///
/// Exposes three async methods the rollback UI binds to:
///   `listVersions()   -> [SoulVersion]`
///   `rollback(to:)    -> Int`   (returns new soul_version)
///   `reload()         -> Int`   (returns new/unchanged soul_version)
///
/// All three are thin, typed wrappers over the Python-side RPC handlers.
/// Error handling: maps RPCClientError to typed SoulServiceError so the UI
/// never imports RPCClientError.
///
/// Thread-safety: the actor is safe to call from any Swift Concurrency context.
/// The underlying RPCClient actor provides its own serialisation.

import Foundation
import os

// MARK: - SoulVersion (public model the UI binds to)

/// View-model-friendly representation of one soul.md history entry.
struct SoulVersion: Identifiable, Sendable {
    /// Version number: stable, unique within a run (matches v<N>.md filename).
    var id: Int { version }
    let version: Int
    let timestamp: String
    let lastEditor: String
    let summary: String?
}

// MARK: - SoulServiceError

enum SoulServiceError: Error, LocalizedError {
    case notConnected
    case versionNotFound(Int)
    case parseError(String)
    case remoteError(code: Int, message: String)
    case unknown(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Echo brain is not connected."
        case .versionNotFound(let v):
            return "Soul version \(v) not found in history."
        case .parseError(let msg):
            return "Soul version list could not be parsed: \(msg)"
        case .remoteError(let code, let msg):
            return "Brain error \(code): \(msg)"
        case .unknown(let msg):
            return "Unknown error: \(msg)"
        }
    }
}

// MARK: - SoulService

/// Data layer for soul.md rollback UI and SoulWatcher.
///
/// Usage (AppDelegate sets the rpcClient after brain connects):
///
///     let soulService = SoulService()
///     await soulService.setClient(brain.rpcClient)
///
///     // In the rollback UI:
///     let versions = try await soulService.listVersions()
///     let newVersion = try await soulService.rollback(to: 3)
///
actor SoulService {

    private let log = Logger(subsystem: "com.echo.storage", category: "SoulService")

    // Weak reference pattern: the RPCClient outlives the SoulService (owned by
    // AppDelegate / BrainProcess), but we hold it via an optional so that when
    // the brain disconnects and the client is replaced the old one is released.
    private var rpcClient: RPCClient?

    // MARK: - Connection management

    /// Called by AppDelegate on every (re)connect.
    func setClient(_ client: RPCClient) {
        rpcClient = client
        log.info("SoulService: RPC client set")
    }

    /// Called when the brain disconnects.
    func clearClient() {
        rpcClient = nil
        log.info("SoulService: RPC client cleared")
    }

    // MARK: - Public API (rollback UI entry points)

    /// List all available soul.md history versions, newest first.
    ///
    /// Throws `SoulServiceError.notConnected` if the brain is not connected.
    func listVersions() async throws -> [SoulVersion] {
        guard let client = rpcClient else {
            throw SoulServiceError.notConnected
        }
        do {
            let result: ListSoulVersionsResult = try await client.call(
                "list_soul_versions",
                params: ListSoulVersionsParams()
            )
            log.info("SoulService: listVersions returned \(result.versions.count) entries")
            return result.versions.map { entry in
                SoulVersion(
                    version: entry.version,
                    timestamp: entry.timestamp,
                    lastEditor: entry.last_editor,
                    summary: entry.summary
                )
            }
        } catch let err as RPCClientError {
            throw mapRPCClientError(err)
        } catch let rpcErr as RPCError {
            throw SoulServiceError.remoteError(code: rpcErr.code, message: rpcErr.message)
        } catch {
            throw SoulServiceError.unknown(error.localizedDescription)
        }
    }

    /// Non-destructively restore a historical version as a new commit.
    ///
    /// - Parameter version: the version number to restore (matches v<N>.md).
    /// - Returns: the new soul_version number after the restore.
    /// - Throws: `SoulServiceError.versionNotFound` if the history file is missing,
    ///           `SoulServiceError.notConnected` if the brain is disconnected.
    func rollback(to version: Int) async throws -> Int {
        guard let client = rpcClient else {
            throw SoulServiceError.notConnected
        }
        do {
            let result: RollbackSoulResult = try await client.call(
                "rollback_soul",
                params: RollbackSoulParams(version: version)
            )
            log.info("SoulService: rollback to v\(version) -> new v\(result.soul_version) ok=\(result.ok)")
            return result.soul_version
        } catch let err as RPCClientError {
            if case .remoteError(let code, _) = err, code == RPCError.invalidParams {
                throw SoulServiceError.versionNotFound(version)
            }
            throw mapRPCClientError(err)
        } catch let rpcErr as RPCError {
            if rpcErr.code == RPCError.invalidParams {
                throw SoulServiceError.versionNotFound(version)
            }
            throw SoulServiceError.remoteError(code: rpcErr.code, message: rpcErr.message)
        } catch {
            throw SoulServiceError.unknown(error.localizedDescription)
        }
    }

    /// Fetch the raw text content of a specific history version.
    ///
    /// - Parameter version: the history version number (matches v<N>.md).
    /// - Returns: raw soul.md text for that historical version.
    /// - Throws: `SoulServiceError.versionNotFound` if the file does not exist,
    ///           `SoulServiceError.notConnected` if the brain is disconnected.
    ///
    /// Degrades gracefully when the Python handler does not exist yet.
    /// Callers should catch `SoulServiceError` and skip the diff preview,
    /// showing the rollback warning unconditionally.
    func getSoulVersion(_ version: Int) async throws -> String {
        guard let client = rpcClient else {
            throw SoulServiceError.notConnected
        }
        do {
            let result: GetSoulVersionResult = try await client.call(
                "get_soul_version",
                params: GetSoulVersionParams(version: version)
            )
            log.info("SoulService: getSoulVersion(\(version)) -> \(result.content.count) chars")
            return result.content
        } catch let err as RPCClientError {
            if case .remoteError(let code, _) = err, code == RPCError.invalidParams {
                throw SoulServiceError.versionNotFound(version)
            }
            throw mapRPCClientError(err)
        } catch let rpcErr as RPCError {
            if rpcErr.code == RPCError.invalidParams {
                throw SoulServiceError.versionNotFound(version)
            }
            throw SoulServiceError.remoteError(code: rpcErr.code, message: rpcErr.message)
        } catch {
            throw SoulServiceError.unknown(error.localizedDescription)
        }
    }

    /// Delete all versioned history files in `soul.history/`.
    ///
    /// The live `soul.md` is NOT deleted; only `v*.md` history files are removed.
    /// This is the user-initiated "Clear History" action.
    ///
    /// - Returns: number of history files deleted.
    func clearHistory() async throws -> Int {
        guard let client = rpcClient else {
            throw SoulServiceError.notConnected
        }
        do {
            let result: ClearSoulHistoryResult = try await client.call(
                "clear_soul_history",
                params: ClearSoulHistoryParams()
            )
            log.info("SoulService: clearHistory() deleted \(result.deleted_count) files ok=\(result.ok)")
            return result.deleted_count
        } catch let err as RPCClientError {
            throw mapRPCClientError(err)
        } catch let rpcErr as RPCError {
            throw SoulServiceError.remoteError(code: rpcErr.code, message: rpcErr.message)
        } catch {
            throw SoulServiceError.unknown(error.localizedDescription)
        }
    }

    /// Trigger an immediate soul.md reload from disk (same as FSEvents path).
    ///
    /// - Returns: the soul_version after the reload attempt (unchanged if
    ///            the file failed to parse; last-known-good fallback applies).
    func reload() async throws -> Int {
        guard let client = rpcClient else {
            throw SoulServiceError.notConnected
        }
        do {
            let result: ReloadSoulResult = try await client.call(
                "reload_soul",
                params: ReloadSoulParams()
            )
            log.info("SoulService: reload -> soul_version=\(result.soul_version)")
            return result.soul_version
        } catch let err as RPCClientError {
            throw mapRPCClientError(err)
        } catch let rpcErr as RPCError {
            throw SoulServiceError.remoteError(code: rpcErr.code, message: rpcErr.message)
        } catch {
            throw SoulServiceError.unknown(error.localizedDescription)
        }
    }

    // MARK: - Private helpers

    private func mapRPCClientError(_ err: RPCClientError) -> SoulServiceError {
        switch err {
        case .notConnected:
            return .notConnected
        case .remoteError(let code, let msg):
            return .remoteError(code: code, message: msg)
        default:
            return .unknown(err.localizedDescription)
        }
    }
}
