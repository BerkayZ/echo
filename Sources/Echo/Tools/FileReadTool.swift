/// Tools/FileReadTool.swift
/// `files.read` and `files.list` RPC handlers.
///
/// files.read
///   Params:  `{ path: String, encoding?: String }`
///   Returns: `{ content: String, encoding: String }`
///
/// files.list
///   Params:  `{ path: String, pattern?: String, recursive?: Bool, max_results?: Int }`
///   Returns: `{ entries: [{ name, path, type, size, modified_at }] }`
///
/// Security model:
///   Allowlist: path must resolve (via realpath) to inside ONE of:
///     • User home directory (`~/`)
///     • Echo workdir (`~/Library/Application Support/Echo/workdir/`)
///   Blocklist: paths matching common secrets patterns are always refused
///     even if inside the allowlist:
///     ~/.aws, ~/.ssh, ~/.config/gh, ~/Library/Keychains, files named .env
///     or ending with .pem/.key/.p12/.pfx.
///   Symlink escape guard: realpath resolution happens before the allowlist
///     check, so a symlink pointing outside the allowed zone is caught.
///   Size guard: files larger than 10 MB return error -32000 "file too large".
///   No truncation at the Swift layer; the full content is returned.
///
/// Risk class: read-only safe; ActionGate confirmation not required by default policy.

import Foundation

// MARK: - Param / Result types

struct FilesReadParams: Codable, Sendable {
    let path: String
    let encoding: String?
}

struct FilesReadResult: Codable, Sendable {
    let content: String
    let encoding: String
}

struct FilesListParams: Codable, Sendable {
    let path: String
    let pattern: String?
    let recursive: Bool?
    let max_results: Int?
}

struct FileEntry: Codable, Sendable {
    let name: String
    let path: String
    let type: String          // "file" | "directory" | "symlink" | "other"
    let size: Int
    let modified_at: String   // ISO 8601
}

struct FilesListResult: Codable, Sendable {
    let entries: [FileEntry]
}

// MARK: - FileReadTool

/// Implements the `files.read` and `files.list` RPC methods.
/// Stateless: instantiate once and register both handlers.
final class FileReadTool: Sendable {

    private let log = EchoLogger.tools

    // MARK: - Handler factories (no gate)

    func makeReadHandler() -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else { throw RPCError(code: RPCError.internalError, message: "FileReadTool deallocated", data: nil) }
            return try await self.handleRead(params: params)
        }
    }

    func makeListHandler() -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else { throw RPCError(code: RPCError.internalError, message: "FileReadTool deallocated", data: nil) }
            return try await self.handleList(params: params)
        }
    }

    // MARK: - Handler factories (with ActionGate + EventLog)

    /// files.read handler: routes through ActionGate (always .allow,
    /// but produces an events.db row on every call).
    func makeReadHandler(actionGate: ActionGate, eventLog: EventLog) -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else { throw RPCError(code: RPCError.internalError, message: "FileReadTool deallocated", data: nil) }
            let turnId = Self.extractTurnId(params) ?? "unknown"
            let start = Date()

            let decision = await actionGate.evaluate(
                tool: "files.read", args: .generic, turnId: turnId,
                context: GateContext(
                    presentation: extractPresentation(params),
                    heartbeatTurnId: extractHeartbeatTurnId(params)
                ))
            if case .block(let reason) = decision {
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId, tool: "files.read",
                    userConfirmed: 0, outcome: "blocked", reason: reason))
                throw RPCError(code: RPCError.toolPermDenied, message: "files.read blocked: \(reason)", data: nil)
            }

            do {
                let result = try await self.handleRead(params: params)
                let path = Self.extractPath(params) ?? ""
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId, tool: "files.read",
                    argsSummary: "path=\(path)",
                    userConfirmed: 0, outcome: "success",
                    durationMs: Int(Date().timeIntervalSince(start) * 1000)
                ))
                return result
            } catch let rpcErr as RPCError {
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId, tool: "files.read",
                    argsSummary: "path=\(Self.extractPath(params) ?? "")",
                    resultSummary: "error: \(rpcErr.message.prefix(200))",
                    userConfirmed: 0, outcome: "error",
                    durationMs: Int(Date().timeIntervalSince(start) * 1000)
                ))
                throw rpcErr
            }
        }
    }

    /// files.list handler: routes through ActionGate.
    func makeListHandler(actionGate: ActionGate, eventLog: EventLog) -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else { throw RPCError(code: RPCError.internalError, message: "FileReadTool deallocated", data: nil) }
            let turnId = Self.extractTurnId(params) ?? "unknown"
            let start = Date()

            let decision = await actionGate.evaluate(
                tool: "files.list", args: .generic, turnId: turnId,
                context: GateContext(
                    presentation: extractPresentation(params),
                    heartbeatTurnId: extractHeartbeatTurnId(params)
                ))
            if case .block(let reason) = decision {
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId, tool: "files.list",
                    userConfirmed: 0, outcome: "blocked", reason: reason))
                throw RPCError(code: RPCError.toolPermDenied, message: "files.list blocked: \(reason)", data: nil)
            }

            do {
                let result = try await self.handleList(params: params)
                let path = Self.extractPath(params) ?? ""
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId, tool: "files.list",
                    argsSummary: "path=\(path)",
                    userConfirmed: 0, outcome: "success",
                    durationMs: Int(Date().timeIntervalSince(start) * 1000)
                ))
                return result
            } catch let rpcErr as RPCError {
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId, tool: "files.list",
                    argsSummary: "path=\(Self.extractPath(params) ?? "")",
                    resultSummary: "error: \(rpcErr.message.prefix(200))",
                    userConfirmed: 0, outcome: "error",
                    durationMs: Int(Date().timeIntervalSince(start) * 1000)
                ))
                throw rpcErr
            }
        }
    }

    // MARK: - Handler helpers

    private static func extractTurnId(_ params: AnyCodable?) -> String? {
        (params?.jsonCompatible as? [String: Any])?["turn_id"] as? String
    }

    private static func extractPath(_ params: AnyCodable?) -> String? {
        (params?.jsonCompatible as? [String: Any])?["path"] as? String
    }

    // MARK: - files.read

    private func handleRead(params: AnyCodable?) async throws -> AnyCodable? {
        let p = try decodeParams(params, as: FilesReadParams.self)

        let resolvedPath = try guardedRealpath(p.path)

        // Only "utf-8" encoding is currently supported (extensible later).
        let encoding = (p.encoding?.lowercased() ?? "utf-8").trimmingCharacters(in: .whitespaces)
        guard encoding == "utf-8" else {
            throw RPCError(code: RPCError.invalidParams,
                           message: "files.read: unsupported encoding '\(encoding)'; only 'utf-8' is supported in v1",
                           data: nil)
        }

        // Size guard: 10 MB ceiling (no truncation at Swift layer).
        let attrs = try fileAttributes(resolvedPath)
        let fileSize = attrs[.size] as? Int ?? 0
        let tenMB = 10 * 1024 * 1024
        if fileSize > tenMB {
            // Use internalError (-32603), not toolPermDenied (-32000).
            // A size limit is a capability/resource constraint, not a permission
            // denial.  toolPermDenied is reserved for access-control rejections.
            throw RPCError(code: RPCError.internalError,
                           message: "files.read: file too large for direct read (\(fileSize) bytes > 10 MB). Use a streaming approach or read a specific byte range.",
                           data: nil)
        }

        // Read.
        guard let content = try? String(contentsOfFile: resolvedPath, encoding: .utf8) else {
            throw RPCError(code: RPCError.internalError,
                           message: "files.read: could not read '\(resolvedPath)' as UTF-8",
                           data: nil)
        }

        log.info("files.read: \(resolvedPath) (\(fileSize) bytes)")

        let result = FilesReadResult(content: content, encoding: "utf-8")
        return try encodeResult(result)
    }

    // MARK: - files.list

    private func handleList(params: AnyCodable?) async throws -> AnyCodable? {
        let p = try decodeParams(params, as: FilesListParams.self)

        let resolvedPath = try guardedRealpath(p.path)

        let isRecursive = p.recursive ?? false
        let maxResults  = p.max_results ?? 200
        let pattern     = p.pattern

        // Confirm it's a directory.
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedPath, isDirectory: &isDir),
              isDir.boolValue else {
            throw RPCError(code: RPCError.invalidParams,
                           message: "files.list: '\(resolvedPath)' is not a directory",
                           data: nil)
        }

        let entries = try listEntries(
            at: resolvedPath,
            pattern: pattern,
            recursive: isRecursive,
            maxResults: maxResults
        )

        log.info("files.list: \(resolvedPath) → \(entries.count) entries")

        let result = FilesListResult(entries: entries)
        return try encodeResult(result)
    }

    // MARK: - Directory enumeration

    private func listEntries(
        at dirPath: String,
        pattern: String?,
        recursive: Bool,
        maxResults: Int
    ) throws -> [FileEntry] {
        let fm = FileManager.default
        let opts: FileManager.DirectoryEnumerationOptions = recursive
            ? [.skipsHiddenFiles]
            : [.skipsHiddenFiles, .skipsSubdirectoryDescendants]

        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: dirPath),
            includingPropertiesForKeys: [
                .nameKey, .isDirectoryKey, .isSymbolicLinkKey,
                .fileSizeKey, .contentModificationDateKey
            ],
            options: opts,
            errorHandler: { _, _ in true }
        ) else {
            throw RPCError(code: RPCError.internalError,
                           message: "files.list: could not enumerate '\(dirPath)'",
                           data: nil)
        }

        var entries: [FileEntry] = []
        let isoFormatter = ISO8601DateFormatter()

        for case let url as URL in enumerator {
            if entries.count >= maxResults { break }

            let name = url.lastPathComponent

            // Apply glob pattern filter (fnmatch semantics via Darwin fnmatch).
            if let pat = pattern, !globMatch(pattern: pat, name: name) { continue }

            guard let resourceValues = try? url.resourceValues(forKeys: [
                .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
            ]) else { continue }

            let isDir     = resourceValues.isDirectory ?? false
            let isSym     = resourceValues.isSymbolicLink ?? false
            let size      = resourceValues.fileSize ?? 0
            let modDate   = resourceValues.contentModificationDate

            let entryType: String
            if isSym        { entryType = "symlink" }
            else if isDir   { entryType = "directory" }
            else            { entryType = "file" }

            let modStr = modDate.map { isoFormatter.string(from: $0) } ?? ""

            entries.append(FileEntry(
                name: name,
                path: url.path,
                type: entryType,
                size: size,
                modified_at: modStr
            ))
        }

        return entries
    }

    // MARK: - Security: path validation

    /// Resolve symlinks and verify the resulting path is inside the allowlist.
    /// On failure throws RPCError -32000.
    private func guardedRealpath(_ inputPath: String) throws -> String {
        // Expand `~`.
        let expanded = NSString(string: inputPath).expandingTildeInPath

        // Resolve all symlinks to get the canonical path.
        // URL.resolvingSymlinksInPath resolves chains and returns a file:// URL.
        let resolved = URL(fileURLWithPath: expanded)
            .resolvingSymlinksInPath()
            .path

        // Check secret-pattern blocklist BEFORE allowlist (catch ~/.ssh inside home).
        if isSecretPath(resolved) {
            log.warning("files.read/list: refused secret-pattern path: \(resolved)")
            throw RPCError(code: RPCError.toolPermDenied,
                           message: "files.read/list: path '\(inputPath)' matches a secrets exclusion pattern and cannot be read.",
                           data: nil)
        }

        // Allowlist check.
        if !isAllowedPath(resolved) {
            log.warning("files.read/list: path outside allowlist: \(resolved)")
            // Build a descriptive message so the user knows how to widen the allowlist.
            let homeDir = NSHomeDirectory()
            let extra = FileAccessConfig.additionalAllowedPaths()
            let extraList = extra.isEmpty ? "(none configured)"
                                          : extra.joined(separator: ", ")
            let msg = """
                files.read/list refused: '\(inputPath)' resolved to '\(resolved)', \
                which is outside the allowed zones.

                Allowed by default:
                  • your home directory (\(homeDir))
                  • the Echo workdir (\(EchoAppPaths.workdirPath))

                Extra paths from settings.json `files_allowed_paths`: \(extraList)

                To let Echo access this path, add it to the \
                `files_allowed_paths` array in \
                \(EchoAppPaths.settingsURL.path) and relaunch Echo. \
                Use absolute paths; `~` and symlinks are resolved before the check.
                """
            throw RPCError(code: RPCError.toolPermDenied,
                           message: msg,
                           data: nil)
        }

        return resolved
    }

    /// Returns true if the resolved path is inside an allowed zone.
    ///
    /// Three classes of zones are honoured:
    /// 1. The user's home directory.
    /// 2. The Echo workdir (~/Library/Application Support/Echo/workdir).
    /// 3. Any absolute path the user has whitelisted via the
    ///    ``files_allowed_paths`` array in ``settings.json``.
    private func isAllowedPath(_ resolved: String) -> Bool {
        // Zone 1: User home directory.
        let homeDir = NSHomeDirectory()
        if resolved == homeDir || resolved.hasPrefix(homeDir + "/") {
            return true
        }
        // Zone 2: Echo workdir.
        let workdir = EchoAppPaths.workdirPath
        if resolved == workdir || resolved.hasPrefix(workdir + "/") {
            return true
        }
        // Zone 3: user-configured extra roots from settings.json.
        // FileAccessConfig caches the parse so this is cheap to call per request.
        for extra in FileAccessConfig.additionalAllowedPaths() {
            if resolved == extra || resolved.hasPrefix(extra + "/") {
                return true
            }
        }
        return false
    }

    /// Returns true if the path matches a known secrets pattern.
    /// These paths are refused even when inside the home directory.
    private func isSecretPath(_ resolved: String) -> Bool {
        let homeDir = NSHomeDirectory()
        let secretPrefixes: [String] = [
            homeDir + "/.aws",
            homeDir + "/.ssh",
            homeDir + "/.config/gh",
            homeDir + "/Library/Keychains",
        ]
        for prefix in secretPrefixes {
            if resolved == prefix || resolved.hasPrefix(prefix + "/") {
                return true
            }
        }

        // File-name / extension patterns.
        let lower = (resolved as NSString).lastPathComponent.lowercased()
        let secretNames = [".env"]
        let secretExts  = [".pem", ".key", ".p12", ".pfx"]
        if secretNames.contains(lower) { return true }
        for ext in secretExts {
            if lower.hasSuffix(ext) { return true }
        }

        return false
    }

    // MARK: - Glob matching (fnmatch)

    /// Shell-style glob match using Darwin's `fnmatch(3)`.
    /// Matches `pattern` against `name` (filename only, not full path).
    private func globMatch(pattern: String, name: String) -> Bool {
        pattern.withCString { patPtr in
            name.withCString { namePtr in
                Darwin.fnmatch(patPtr, namePtr, FNM_CASEFOLD) == 0
            }
        }
    }

    // MARK: - FileManager helpers

    private func fileAttributes(_ path: String) throws -> [FileAttributeKey: Any] {
        do {
            return try FileManager.default.attributesOfItem(atPath: path)
        } catch {
            throw RPCError(code: RPCError.internalError,
                           message: "files.read: could not stat '\(path)': \(error.localizedDescription)",
                           data: nil)
        }
    }

    // MARK: - Codec helpers

    private func decodeParams<T: Decodable>(_ params: AnyCodable?, as type: T.Type) throws -> T {
        guard let params else {
            throw RPCError(code: RPCError.invalidParams,
                           message: "\(type): params are required", data: nil)
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: params.jsonCompatible)
            return try JSONDecoder().decode(type, from: data)
        } catch let rpcErr as RPCError {
            throw rpcErr
        } catch {
            throw RPCError(code: RPCError.invalidParams,
                           message: "\(type): invalid params: \(error.localizedDescription)",
                           data: nil)
        }
    }

    private func encodeResult<T: Encodable>(_ value: T) throws -> AnyCodable {
        let data = try JSONEncoder().encode(value)
        let obj  = try JSONSerialization.jsonObject(with: data)
        return AnyCodable(obj)
    }
}
