/// Tools/FileEditTool.swift
/// files.edit and files.write RPC handlers.
///
/// files.edit
///   Params:  { path, edits: [Edit] }
///   Returns: { applied: Int }
///
///   Edit types:
///     { type: "replace",      old_str, new_str, expect_unique }
///     { type: "insert_after", anchor, content }
///     { type: "insert_at",    line, content }   (1-based)
///     { type: "delete_range", start_line, end_line }  (inclusive, 1-based)
///     { type: "create",       content }
///
///   Atomicity: all edits applied sequentially to in-memory content; any failure
///   aborts the batch (no partial writes). Temp-file rename for atomic commit.
///   .echo-backup written once per batch for the original pre-edit content.
///
/// files.write
///   Params:  { path, content, mode: "create"|"overwrite"|"append" }
///   Returns: {}
///
///   Modes:
///     create    - error if file exists.
///     overwrite - replace; write .echo-backup for existing files.
///     append    - append; create if missing. No .echo-backup on append.
///
/// Path validation (both tools, in order):
///   1. Symlink resolve + escape guard (must stay inside $HOME or workdir).
///   2. System-zone structural denylist (-32602).
///   3. Sensitive-path denylist (-32000).
///   4. Allowlist check (home or workdir).
///   5. Reserved paths (-32602 reason="reserved_path").
///   6. Binary-file check for files.edit: first 8 KB null byte or invalid UTF-8 (-32602).
///
/// ActionGate policy:
///   files.edit  - default Confirm; inside workdir gated as insideWorkdir=true.
///   files.write - inside workdir: Allow; outside: Confirm.

import Foundation
import os

// MARK: - files.edit param/result types

struct FilesEditParams: Codable, Sendable {
    let path: String
    let edits: [EditOperation]
    let turn_id: String?
}

struct FilesEditResult: Codable, Sendable {
    let applied: Int
}

// MARK: - Edit operation (discriminated union via manual Codable)

struct EditOperation: Sendable {
    enum EditType: Sendable {
        case replace(oldStr: String, newStr: String, expectUnique: Bool)
        case insertAfter(anchor: String, content: String)
        case insertAt(line: Int, content: String)
        case deleteRange(startLine: Int, endLine: Int)
        case create(content: String)
    }
    let type: EditType
}

extension EditOperation: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, old_str, new_str, expect_unique, anchor, content, line, start_line, end_line
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let typeName = try c.decode(String.self, forKey: .type)
        switch typeName {
        case "replace":
            let oldStr = try c.decode(String.self, forKey: .old_str)
            let newStr = try c.decode(String.self, forKey: .new_str)
            let expectUnique = try c.decodeIfPresent(Bool.self, forKey: .expect_unique) ?? true
            self.type = .replace(oldStr: oldStr, newStr: newStr, expectUnique: expectUnique)
        case "insert_after":
            let anchor = try c.decode(String.self, forKey: .anchor)
            let content = try c.decode(String.self, forKey: .content)
            self.type = .insertAfter(anchor: anchor, content: content)
        case "insert_at":
            let line = try c.decode(Int.self, forKey: .line)
            let content = try c.decode(String.self, forKey: .content)
            self.type = .insertAt(line: line, content: content)
        case "delete_range":
            let start = try c.decode(Int.self, forKey: .start_line)
            let end   = try c.decode(Int.self, forKey: .end_line)
            self.type = .deleteRange(startLine: start, endLine: end)
        case "create":
            let content = try c.decode(String.self, forKey: .content)
            self.type = .create(content: content)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c,
                debugDescription: "Unknown edit type: \(typeName)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch type {
        case .replace(let oldStr, let newStr, let expectUnique):
            try c.encode("replace", forKey: .type)
            try c.encode(oldStr, forKey: .old_str)
            try c.encode(newStr, forKey: .new_str)
            try c.encode(expectUnique, forKey: .expect_unique)
        case .insertAfter(let anchor, let content):
            try c.encode("insert_after", forKey: .type)
            try c.encode(anchor, forKey: .anchor)
            try c.encode(content, forKey: .content)
        case .insertAt(let line, let content):
            try c.encode("insert_at", forKey: .type)
            try c.encode(line, forKey: .line)
            try c.encode(content, forKey: .content)
        case .deleteRange(let start, let end):
            try c.encode("delete_range", forKey: .type)
            try c.encode(start, forKey: .start_line)
            try c.encode(end, forKey: .end_line)
        case .create(let content):
            try c.encode("create", forKey: .type)
            try c.encode(content, forKey: .content)
        }
    }
}

// MARK: - files.write param/result types

struct FilesWriteParams: Codable, Sendable {
    let path: String
    let content: String
    let mode: String   // "create" | "overwrite" | "append"
    let turn_id: String?
}

struct FilesWriteResult: Codable, Sendable {}

// MARK: - FileEditTool

/// Implements the `files.edit` and `files.write` RPC methods.
/// Stateless: create once and register.
final class FileEditTool: Sendable {

    private let log = EchoLogger.tools

    // MARK: - Handler factories

    func makeEditHandler(actionGate: ActionGate, eventLog: EventLog) -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else {
                throw RPCError(code: RPCError.internalError,
                               message: "FileEditTool deallocated", data: nil)
            }
            return try await self.handleEdit(params: params, actionGate: actionGate, eventLog: eventLog)
        }
    }

    func makeWriteHandler(actionGate: ActionGate, eventLog: EventLog) -> RPCRequestHandler {
        return { [weak self] params async throws -> AnyCodable? in
            guard let self else {
                throw RPCError(code: RPCError.internalError,
                               message: "FileEditTool deallocated", data: nil)
            }
            return try await self.handleWrite(params: params, actionGate: actionGate, eventLog: eventLog)
        }
    }

    // MARK: - files.edit handler

    private func handleEdit(
        params: AnyCodable?,
        actionGate: ActionGate,
        eventLog: EventLog
    ) async throws -> AnyCodable? {

        let p = try decodeParams(params, as: FilesEditParams.self)
        let turnId = p.turn_id ?? "unknown"
        let start = Date()

        // ── Path validation ────────────────────────────────────────────────
        let resolvedPath: String
        do {
            resolvedPath = try validatePath(p.path, forTool: "files.edit")
        } catch let err as RPCError {
            _ = try? await eventLog.append(event: EventRow(
                turnId: turnId, tool: "files.edit",
                argsSummary: "path=\(p.path); edits=\(p.edits.count)",
                userConfirmed: 0, outcome: "blocked",
                reason: err.message, durationMs: elapsed(start)
            ))
            throw err
        }

        // ── Binary-file check ────────────────────────────────────────────
        // Only for non-create edits (create doesn't read the file).
        let hasNonCreate = p.edits.contains { if case .create = $0.type { return false } else { return true } }
        if hasNonCreate && FileManager.default.fileExists(atPath: resolvedPath) {
            if let binaryReason = binaryFileCheck(resolvedPath) {
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId, tool: "files.edit",
                    argsSummary: "path=\(resolvedPath); edits=\(p.edits.count)",
                    userConfirmed: 0, outcome: "blocked",
                    reason: binaryReason, durationMs: elapsed(start)
                ))
                throw RPCError(
                    code: RPCError.invalidParams,
                    message: "files.edit: \(binaryReason)",
                    data: AnyCodable(["reason": "binary_file"])
                )
            }
        }

        // ── ActionGate ─────────────────────────────────────────────────────
        let insideWorkdir = PathAllowlist.isInsideWorkdir(resolvedPath)
        let gateArgs = ToolArgs.fileWrite(path: resolvedPath, insideWorkdir: insideWorkdir)
        let decision = await actionGate.evaluate(
            tool: "files.edit", args: gateArgs, turnId: turnId,
            context: GateContext(
                presentation: extractPresentation(params),
                heartbeatTurnId: extractHeartbeatTurnId(params)
            )
        )

        if case .block(let reason) = decision {
            _ = try? await eventLog.append(event: EventRow(
                turnId: turnId, tool: "files.edit",
                argsSummary: "path=\(resolvedPath); edits=\(p.edits.count)",
                userConfirmed: 0, outcome: "blocked",
                reason: reason, durationMs: elapsed(start)
            ))
            throw RPCError(
                code: RPCError.toolPermDenied,
                message: "files.edit blocked: \(reason)",
                data: AnyCodable(["reason": reason])
            )
        }

        var userConfirmed = 0
        if case .confirm(let prompt) = decision {
            let userDecision = await actionGate.presentConfirmation(prompt: prompt)
            await actionGate.record(
                tool: "files.edit", args: gateArgs,
                decision: userDecision, turnId: turnId
            )
            switch userDecision {
            case .cancel:
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId, tool: "files.edit",
                    argsSummary: "path=\(resolvedPath); edits=\(p.edits.count)",
                    userConfirmed: 0, outcome: "cancelled",
                    reason: "user_rejected", durationMs: elapsed(start)
                ))
                throw RPCError(code: RPCError.userCancelled,
                               message: "files.edit cancelled by user", data: nil)
            case .allowOnce, .allowThisTurn, .allowAlways:
                userConfirmed = 1
            }
        }

        // ── Re-resolve symlinks after gate evaluation ─────────────────────
        // validatePath resolved symlinks once at gate time. The Confirm dialog
        // can block for seconds-to-minutes. A separate process could swap the
        // leaf to a symlink pointing at /etc/passwd during that window.
        // Re-resolve immediately before writing and abort if the path changed.
        let reResolvedEditPath = URL(fileURLWithPath:
            NSString(string: resolvedPath).expandingTildeInPath
        ).resolvingSymlinksInPath().path
        if reResolvedEditPath != resolvedPath {
            _ = try? await eventLog.append(event: EventRow(
                turnId: turnId, tool: "files.edit",
                argsSummary: "path=\(resolvedPath); edits=\(p.edits.count)",
                userConfirmed: userConfirmed, outcome: "blocked",
                reason: "path_changed_after_confirm", durationMs: elapsed(start)
            ))
            throw RPCError(
                code: RPCError.toolPermDenied,
                message: "files.edit: path changed after confirmation (symlink swap detected)",
                data: AnyCodable(["reason": "path_changed_after_confirm"])
            )
        }

        // ── Apply edits ────────────────────────────────────────────────────
        let applyResult = applyEdits(to: resolvedPath, edits: p.edits)
        switch applyResult {
        case .failure(let editErr):
            _ = try? await eventLog.append(event: EventRow(
                turnId: turnId, tool: "files.edit",
                argsSummary: "path=\(resolvedPath); edits=\(p.edits.count)",
                resultSummary: String(editErr.prefix(200)),
                userConfirmed: userConfirmed, outcome: "error",
                reason: editErr, durationMs: elapsed(start)
            ))
            throw RPCError(
                code: RPCError.invalidParams,
                message: "files.edit failed: \(editErr)",
                data: AnyCodable(["reason": editErr])
            )

        case .success(let (newContent, originalContent)):
            // Atomic write (backup-success is a precondition; see atomicWrite).
            do {
                try atomicWrite(
                    path: resolvedPath,
                    newContent: newContent,
                    originalContent: originalContent,
                    writeBackup: true
                )
            } catch {
                let isBackupFailure = error.localizedDescription.hasPrefix("backup_failed")
                let reason = isBackupFailure ? "backup_failed" : "write_error"
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId, tool: "files.edit",
                    argsSummary: "path=\(resolvedPath); edits=\(p.edits.count)",
                    resultSummary: String("\(reason): \(error.localizedDescription)".prefix(200)),
                    userConfirmed: userConfirmed, outcome: "error",
                    reason: reason, durationMs: elapsed(start)
                ))
                throw RPCError(
                    code: RPCError.internalError,
                    message: "files.edit: \(reason): \(error.localizedDescription)",
                    data: AnyCodable(["reason": reason])
                )
            }

            let bytesDiff = newContent.utf8.count - (originalContent?.utf8.count ?? 0)
            let resultSummary = "applied \(p.edits.count) edits; bytes_diff=\(bytesDiff)"
            _ = try? await eventLog.append(event: EventRow(
                turnId: turnId, tool: "files.edit",
                argsSummary: "path=\(resolvedPath); edits=\(p.edits.count)",
                resultSummary: String(resultSummary.prefix(200)),
                userConfirmed: userConfirmed, outcome: "success",
                durationMs: elapsed(start)
            ))

            log.info("files.edit: \(resolvedPath) applied \(p.edits.count) edits turn=\(turnId)")
            return try encodeResult(FilesEditResult(applied: p.edits.count))
        }
    }

    // MARK: - files.write handler

    private func handleWrite(
        params: AnyCodable?,
        actionGate: ActionGate,
        eventLog: EventLog
    ) async throws -> AnyCodable? {

        let p = try decodeParams(params, as: FilesWriteParams.self)
        let turnId = p.turn_id ?? "unknown"
        let start = Date()

        // Validate mode.
        guard ["create", "overwrite", "append"].contains(p.mode) else {
            throw RPCError(
                code: RPCError.invalidParams,
                message: "files.write: mode must be 'create', 'overwrite', or 'append'; got '\(p.mode)'",
                data: nil
            )
        }

        // ── Path validation ────────────────────────────────────────────────
        let resolvedPath: String
        do {
            resolvedPath = try validatePath(p.path, forTool: "files.write")
        } catch let err as RPCError {
            _ = try? await eventLog.append(event: EventRow(
                turnId: turnId, tool: "files.write",
                argsSummary: "\(p.mode) path=\(p.path) bytes=\(p.content.utf8.count)",
                userConfirmed: 0, outcome: "blocked",
                reason: err.message, durationMs: elapsed(start)
            ))
            throw err
        }

        // ── ActionGate ─────────────────────────────────────────────────────
        let insideWorkdir = PathAllowlist.isInsideWorkdir(resolvedPath)
        let gateArgs = ToolArgs.fileWrite(path: resolvedPath, insideWorkdir: insideWorkdir)
        let decision = await actionGate.evaluate(
            tool: "files.write", args: gateArgs, turnId: turnId,
            context: GateContext(
                presentation: extractPresentation(params),
                heartbeatTurnId: extractHeartbeatTurnId(params)
            )
        )

        if case .block(let reason) = decision {
            _ = try? await eventLog.append(event: EventRow(
                turnId: turnId, tool: "files.write",
                argsSummary: "\(p.mode) path=\(resolvedPath) bytes=\(p.content.utf8.count)",
                userConfirmed: 0, outcome: "blocked",
                reason: reason, durationMs: elapsed(start)
            ))
            throw RPCError(
                code: RPCError.toolPermDenied,
                message: "files.write blocked: \(reason)",
                data: AnyCodable(["reason": reason])
            )
        }

        var userConfirmed = 0
        if case .confirm(let prompt) = decision {
            let userDecision = await actionGate.presentConfirmation(prompt: prompt)
            await actionGate.record(
                tool: "files.write", args: gateArgs,
                decision: userDecision, turnId: turnId
            )
            switch userDecision {
            case .cancel:
                _ = try? await eventLog.append(event: EventRow(
                    turnId: turnId, tool: "files.write",
                    argsSummary: "\(p.mode) path=\(resolvedPath) bytes=\(p.content.utf8.count)",
                    userConfirmed: 0, outcome: "cancelled",
                    reason: "user_rejected", durationMs: elapsed(start)
                ))
                throw RPCError(code: RPCError.userCancelled,
                               message: "files.write cancelled by user", data: nil)
            case .allowOnce, .allowThisTurn, .allowAlways:
                userConfirmed = 1
            }
        }

        // ── Re-resolve symlinks after gate evaluation ─────────────────────
        // Same TOCTOU mitigation as handleEdit: re-resolve immediately before
        // writing and abort if the path changed during the Confirm dialog window.
        let reResolvedWritePath = URL(fileURLWithPath:
            NSString(string: resolvedPath).expandingTildeInPath
        ).resolvingSymlinksInPath().path
        if reResolvedWritePath != resolvedPath {
            _ = try? await eventLog.append(event: EventRow(
                turnId: turnId, tool: "files.write",
                argsSummary: "\(p.mode) path=\(resolvedPath) bytes=\(p.content.utf8.count)",
                userConfirmed: userConfirmed, outcome: "blocked",
                reason: "path_changed_after_confirm", durationMs: elapsed(start)
            ))
            throw RPCError(
                code: RPCError.toolPermDenied,
                message: "files.write: path changed after confirmation (symlink swap detected)",
                data: AnyCodable(["reason": "path_changed_after_confirm"])
            )
        }

        // ── Perform the write ──────────────────────────────────────────────
        let fileExists = FileManager.default.fileExists(atPath: resolvedPath)

        switch p.mode {
        case "create":
            if fileExists {
                throw RPCError(
                    code: RPCError.invalidParams,
                    message: "files.write(create): file already exists at '\(resolvedPath)'",
                    data: AnyCodable(["reason": "file_exists"])
                )
            }
            // Ensure parent directory.
            let dir = URL(fileURLWithPath: resolvedPath).deletingLastPathComponent().path
            try? FileManager.default.createDirectory(
                atPath: dir, withIntermediateDirectories: true, attributes: nil)
            do {
                try atomicWrite(path: resolvedPath, newContent: p.content,
                                originalContent: nil, writeBackup: false)
            } catch {
                throw RPCError(
                    code: RPCError.internalError,
                    message: "files.write(create): write failed: \(error.localizedDescription)",
                    data: nil
                )
            }

        case "overwrite":
            var originalContent: String? = nil
            if fileExists {
                originalContent = try? String(contentsOfFile: resolvedPath, encoding: .utf8)
            }
            let dir = URL(fileURLWithPath: resolvedPath).deletingLastPathComponent().path
            try? FileManager.default.createDirectory(
                atPath: dir, withIntermediateDirectories: true, attributes: nil)
            do {
                try atomicWrite(path: resolvedPath, newContent: p.content,
                                originalContent: originalContent, writeBackup: fileExists)
            } catch {
                throw RPCError(
                    code: RPCError.internalError,
                    message: "files.write(overwrite): write failed: \(error.localizedDescription)",
                    data: nil
                )
            }

        case "append":
            // No .echo-backup on append.
            let dir = URL(fileURLWithPath: resolvedPath).deletingLastPathComponent().path
            try? FileManager.default.createDirectory(
                atPath: dir, withIntermediateDirectories: true, attributes: nil)
            guard let data = p.content.data(using: .utf8) else {
                throw RPCError(
                    code: RPCError.internalError,
                    message: "files.write(append): content is not valid UTF-8",
                    data: nil
                )
            }
            if fileExists {
                guard let handle = FileHandle(forWritingAtPath: resolvedPath) else {
                    throw RPCError(
                        code: RPCError.internalError,
                        message: "files.write(append): cannot open file for writing at '\(resolvedPath)'",
                        data: nil
                    )
                }
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            } else {
                FileManager.default.createFile(atPath: resolvedPath, contents: data, attributes: nil)
            }

        default:
            break
        }

        let bytesWritten = p.content.utf8.count
        _ = try? await eventLog.append(event: EventRow(
            turnId: turnId, tool: "files.write",
            argsSummary: "\(p.mode) path=\(resolvedPath) bytes=\(bytesWritten)",
            resultSummary: "wrote \(bytesWritten) bytes",
            userConfirmed: userConfirmed, outcome: "success",
            durationMs: elapsed(start)
        ))

        log.info("files.write: \(p.mode) \(resolvedPath) \(bytesWritten) bytes turn=\(turnId)")
        return try encodeResult(FilesWriteResult())
    }

    // MARK: - Path validation

    /// Validate and resolve a path, applying all checks in the required order.
    /// Throws RPCError on failure.
    private func validatePath(_ inputPath: String, forTool tool: String) throws -> String {
        let decision = PathAllowlist.evaluate(inputPath)

        switch decision {
        case .systemZone(let resolved):
            throw RPCError(
                code: RPCError.invalidParams,
                message: "\(tool): path '\(inputPath)' is in a system-protected zone (resolved: \(resolved))",
                data: AnyCodable(["reason": "path_outside_allowlist"])
            )
        case .sensitiveZone(let resolved):
            throw RPCError(
                code: RPCError.toolPermDenied,
                message: "\(tool): path '\(inputPath)' matches a sensitive-path exclusion (resolved: \(resolved))",
                data: AnyCodable(["reason": "path_outside_allowlist"])
            )
        case .outsideAllowlist(let resolved):
            // Show the user exactly how to widen the allowlist.
            let extra = FileAccessConfig.additionalAllowedPaths()
            let extraList = extra.isEmpty ? "(none configured)"
                                          : extra.joined(separator: ", ")
            let msg = """
                \(tool) refused: '\(inputPath)' resolved to '\(resolved)', \
                which is outside the allowed zones.

                Allowed by default:
                  • your home directory (\(NSHomeDirectory()))
                  • the Echo workdir (\(EchoAppPaths.workdirPath))

                Extra paths from settings.json `files_allowed_paths`: \(extraList)

                To let Echo write here, add the path to the \
                `files_allowed_paths` array in \
                \(EchoAppPaths.settingsURL.path) and relaunch Echo.
                """
            throw RPCError(
                code: RPCError.toolPermDenied,
                message: msg,
                data: AnyCodable(["reason": "path_outside_allowlist"])
            )
        case .allowed:
            break
        }

        // Get the resolved path from PathAllowlist internals.
        let expanded = NSString(string: inputPath).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path

        // Reserved-path check.
        if let (reservedReason, reservedKey) = PathAllowlist.reservedPathInfo(path: inputPath) {
            throw RPCError(
                code: RPCError.invalidParams,
                message: "\(tool): \(reservedReason)",
                data: AnyCodable(["reason": reservedKey])
            )
        }

        return resolved
    }

    // MARK: - Binary-file detection

    /// Returns a non-nil reason string when the file is binary (null bytes or invalid UTF-8
    /// in the first 8 KB). Returns nil when the file is safe to edit as text.
    private func binaryFileCheck(_ resolvedPath: String) -> String? {
        guard let fh = FileHandle(forReadingAtPath: resolvedPath) else {
            return nil  // Can't open; let the edit step surface the error
        }
        let probe = fh.readData(ofLength: 8 * 1024)
        fh.closeFile()

        // Null byte check.
        if probe.contains(0x00) {
            return "binary file detected (null byte in first 8 KB): files.edit only supports UTF-8 text files"
        }

        // UTF-8 validity check.
        if String(data: probe, encoding: .utf8) == nil {
            return "binary file detected (invalid UTF-8 in first 8 KB): files.edit only supports UTF-8 text files"
        }

        return nil
    }

    // MARK: - Edit application

    private enum ApplyResult {
        case success((newContent: String, original: String?))
        case failure(String)
    }

    private enum EditSingleResult {
        case success(String)
        case failure(String)
    }

    /// Apply the edits sequentially to the file at `resolvedPath`.
    /// For `create`, the file must NOT exist; all others require the file to exist
    /// (except on the first edit in a batch if the file will be created).
    private func applyEdits(to resolvedPath: String, edits: [EditOperation]) -> ApplyResult {
        let fm = FileManager.default

        // Determine starting content.
        // If the ONLY edit is `create`, we start with nil (new file).
        // If there are non-create edits, we must read the existing file.
        var content: String
        var originalContent: String? = nil

        let hasCreate = edits.contains { if case .create = $0.type { return true } else { return false } }
        let hasNonCreate = edits.contains { if case .create = $0.type { return false } else { return true } }

        if hasCreate && hasNonCreate {
            return .failure("edit_batch_invalid: cannot mix 'create' with other edit types in one batch")
        }

        if hasCreate {
            // create: file must not exist.
            if fm.fileExists(atPath: resolvedPath) {
                return .failure("edit_0_failed: create_exists - file already exists at '\(resolvedPath)'")
            }
            content = ""
        } else {
            // Non-create edits: file must exist and be readable.
            guard fm.fileExists(atPath: resolvedPath) else {
                return .failure("edit_0_failed: file_not_found - '\(resolvedPath)' does not exist")
            }
            guard let existing = try? String(contentsOfFile: resolvedPath, encoding: .utf8) else {
                return .failure("edit_0_failed: file_not_readable - could not read '\(resolvedPath)' as UTF-8")
            }
            content = existing
            originalContent = existing
        }

        // Apply edits sequentially (each edit sees the post-previous-edit state).
        for (idx, edit) in edits.enumerated() {
            switch applySingleEdit(edit: edit, content: content, index: idx) {
            case .success(let updated):
                content = updated
            case .failure(let reason):
                return .failure(reason)
            }
        }

        return .success((newContent: content, original: originalContent))
    }

    private func applySingleEdit(edit: EditOperation, content: String, index: Int) -> EditSingleResult {
        switch edit.type {
        case .create(let newContent):
            // content is "" at this point (we validated file doesn't exist above).
            return .success(newContent)

        case .replace(let oldStr, let newStr, let expectUnique):
            let count = content.components(separatedBy: oldStr).count - 1
            if count == 0 {
                return .failure("edit_\(index)_failed: replace_no_match - old_str not found in file")
            }
            if expectUnique && count >= 2 {
                return .failure("edit_\(index)_failed: replace_ambiguous - old_str matched \(count) times; make it more specific or set expect_unique=false")
            }
            // Replace first occurrence.
            if let range = content.range(of: oldStr) {
                let updated = content.replacingCharacters(in: range, with: newStr)
                return .success(updated)
            }
            return .failure("edit_\(index)_failed: replace_no_match - old_str not found in file")

        case .insertAfter(let anchor, let insertContent):
            let count = content.components(separatedBy: anchor).count - 1
            if count == 0 {
                return .failure("edit_\(index)_failed: insert_after_no_match - anchor not found in file")
            }
            if count >= 2 {
                return .failure("edit_\(index)_failed: insert_after_ambiguous - anchor matched \(count) times; make it more specific")
            }
            if let range = content.range(of: anchor) {
                let insertAt = range.upperBound
                var updated = content
                updated.insert(contentsOf: insertContent, at: insertAt)
                return .success(updated)
            }
            return .failure("edit_\(index)_failed: insert_after_no_match - anchor not found")

        case .insertAt(let lineNumber, let insertContent):
            var lines = content.components(separatedBy: "\n")
            let lineCount = lines.count
            // 1-based: line=1 means before existing line 1; line=N+1 means at EOF.
            guard lineNumber >= 1 && lineNumber <= lineCount + 1 else {
                return .failure("edit_\(index)_failed: insert_at_out_of_range - line \(lineNumber) is out of range (file has \(lineCount) lines)")
            }
            lines.insert(insertContent, at: lineNumber - 1)
            return .success(lines.joined(separator: "\n"))

        case .deleteRange(let startLine, let endLine):
            guard startLine >= 1 else {
                return .failure("edit_\(index)_failed: delete_range_invalid - start_line must be >= 1")
            }
            guard startLine <= endLine else {
                return .failure("edit_\(index)_failed: delete_range_invalid - start_line (\(startLine)) > end_line (\(endLine))")
            }
            var lines = content.components(separatedBy: "\n")
            let lineCount = lines.count
            guard endLine <= lineCount else {
                return .failure("edit_\(index)_failed: delete_range_out_of_bounds - end_line \(endLine) exceeds file line count \(lineCount)")
            }
            // Convert to 0-based index.
            lines.removeSubrange((startLine - 1)...(endLine - 1))
            return .success(lines.joined(separator: "\n"))
        }
    }

    // MARK: - Atomic write + backup

    /// Write `newContent` to `path` atomically (via temp-file rename).
    ///
    /// If `writeBackup` is true and `originalContent` is non-nil, writes
    /// `originalContent` to `<path>.echo-backup` BEFORE the rename.
    ///
    /// Backup-write failure is authoritative: if the backup cannot be written,
    /// the entire edit is aborted (the temp file is removed) and this function
    /// throws. This makes the "backup before edits" mitigation a hard precondition
    /// rather than a best-effort courtesy.
    ///
    /// One backup per file per batch; overwrites any previous backup.
    func atomicWrite(
        path: String,
        newContent: String,
        originalContent: String?,
        writeBackup: Bool
    ) throws {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent().path

        // Write to a temp file in the same directory (same volume → rename is atomic).
        let uuid = UUID().uuidString
        let tempPath = "\(dir)/.echo-tmp-\(uuid)"
        guard let data = newContent.data(using: .utf8) else {
            throw NSError(domain: "FileEditTool", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "content is not valid UTF-8"])
        }

        try data.write(to: URL(fileURLWithPath: tempPath), options: .atomic)

        // Write .echo-backup BEFORE the rename; backup-success is a precondition
        // of commit. On failure, clean up the temp file and throw so the
        // caller can surface backup_failed without touching the original.
        if writeBackup, let original = originalContent {
            let backupPath = path + ".echo-backup"
            do {
                try original.write(toFile: backupPath, atomically: true, encoding: .utf8)
            } catch {
                // Best-effort temp cleanup; ignore secondary failure.
                try? fm.removeItem(atPath: tempPath)
                throw NSError(
                    domain: "FileEditTool",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey: "backup_failed: could not write .echo-backup: \(error.localizedDescription)",
                    ]
                )
            }
        }

        // Atomic rename.
        _ = try fm.replaceItemAt(
            URL(fileURLWithPath: path),
            withItemAt: URL(fileURLWithPath: tempPath),
            backupItemName: nil,
            options: []
        )
    }

    // MARK: - Helpers

    private func elapsed(_ since: Date) -> Int {
        Int(Date().timeIntervalSince(since) * 1000)
    }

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
        // Encode to JSON then decode via AnyCodable.init(from:) so that numeric
        // values are stored as Swift Int/Double (not NSNumber), which lets
        // AnyCodable.jsonCompatible round-trip correctly through the RPC layer.
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(AnyCodable.self, from: data)
    }
}
