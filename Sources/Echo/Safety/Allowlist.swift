/// Safety/Allowlist.swift
/// Path allowlist and sensitive-path denylist shared by files.read,
/// files.edit, files.write, and files.delete.
///
/// Rules:
///   ALLOW: path inside $HOME or inside Echo workdir (resolved, no symlink escape).
///   DENY (structural, not user-overridable):
///     /System, /usr, /Library (system), /bin, /sbin, /etc, /var, /private/*
///     except /private/var/folders/<user> for TMPDIR semantics.
///   DENY (sensitive paths):
///     ~/.ssh, ~/Library/Keychains, ~/.aws
///   RESERVED (write denied, read allowed):
///     soul.md, soul.history/*, heartbeat.md, notes/heartbeat-log.md
///
/// Returns typed PathDecision so callers can produce the correct RPC error.

import Foundation

// MARK: - PathDecision

enum PathDecision: Sendable {
    case allowed
    /// Path is in a structural system zone: always refused, -32602.
    case systemZone(resolvedPath: String)
    /// Path matches the sensitive-paths denylist: refused, -32000.
    case sensitiveZone(resolvedPath: String)
    /// Path is outside home AND outside workdir: refused, -32000.
    case outsideAllowlist(resolvedPath: String)
}

// MARK: - PathAllowlist

enum PathAllowlist {

    /// Evaluate whether `inputPath` is allowed.
    ///
    /// Steps:
    ///   1. Expand `~` and resolve symlinks.
    ///   2. Check system-zone denylist (structural; -32602).
    ///   3. Check sensitive-path denylist (security; -32000).
    ///   4. Check allowlist zones (home / workdir).
    static func evaluate(_ inputPath: String) -> PathDecision {
        let expanded = NSString(string: inputPath).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path

        if isSystemZonePath(resolved) {
            return .systemZone(resolvedPath: resolved)
        }
        if isSensitivePath(resolved) {
            return .sensitiveZone(resolvedPath: resolved)
        }
        if isAllowedPath(resolved) {
            return .allowed
        }
        return .outsideAllowlist(resolvedPath: resolved)
    }

    /// Returns true when the resolved path should be inside workdir
    /// (vs. just inside $HOME).
    static func isInsideWorkdir(_ resolvedPath: String) -> Bool {
        let workdir = EchoAppPaths.workdirPath
        return resolvedPath == workdir || resolvedPath.hasPrefix(workdir + "/")
    }

    // MARK: - Internal checks

    private static func isAllowedPath(_ resolved: String) -> Bool {
        let homeDir = NSHomeDirectory()
        if resolved == homeDir || resolved.hasPrefix(homeDir + "/") {
            return true
        }
        let workdir = EchoAppPaths.workdirPath
        if resolved == workdir || resolved.hasPrefix(workdir + "/") {
            return true
        }
        // User-configured extra roots from settings.json.
        // System-zone and sensitive-path checks have already run in `evaluate`,
        // so a user cannot whitelist /etc or ~/.ssh through this knob.
        for extra in FileAccessConfig.additionalAllowedPaths() {
            if resolved == extra || resolved.hasPrefix(extra + "/") {
                return true
            }
        }
        return false
    }

    private static func isSystemZonePath(_ resolved: String) -> Bool {
        let systemZones = [
            "/System", "/usr", "/bin", "/sbin",
            "/Library",                  // system Library (not ~/Library)
        ]
        for zone in systemZones {
            if resolved == zone || resolved.hasPrefix(zone + "/") {
                // /usr/local/... inside home via /private (guard):
                if resolved.hasPrefix(NSHomeDirectory()) { return false }
                return true
            }
        }

        // /etc, /var, /private; allow /private/var/folders/<user> for TMPDIR.
        let privateZones = ["/etc", "/private/etc", "/private/var", "/var"]
        for zone in privateZones {
            if resolved == zone || resolved.hasPrefix(zone + "/") {
                // Exception: TMPDIR path (/private/var/folders/...)
                let tmpdir = ProcessInfo.processInfo.environment["TMPDIR"] ?? ""
                if !tmpdir.isEmpty && resolved.hasPrefix(tmpdir) { return false }
                return true
            }
        }
        return false
    }

    // MARK: - Reserved-path guard

    /// Returns a non-nil reason string when `path` refers to a workdir-relative
    /// file that must not be written or edited by files.write / files.edit.
    ///
    /// files.read MAY still read these paths (read-only access is safe).
    ///
    /// Return value is suitable for use as a human-readable message in the
    /// RPC error response. Use `reservedPathInfo(path:)` when you also need the
    /// machine-readable reason key.
    ///
    /// Reserved paths (relative to workdir):
    ///   soul.md                  - agent identity file
    ///   soul.history/...         - soul history directory
    ///   heartbeat.md             - live heartbeat state, owned by the heartbeat subsystem
    ///   notes/heartbeat-log.md   - append-only heartbeat log, owned by the heartbeat subsystem
    static func reservedPath(path: String) -> String? {
        reservedPathInfo(path: path).map { $0.0 }
    }

    /// Returns `(humanMessage, reasonKey)` for a reserved path, or nil if not reserved.
    ///
    /// `reasonKey` differentiates heartbeat-owned paths from soul/other reserved paths:
    ///   - soul.md / soul.history/  -> "reserved_path"  (managed by the soul editor)
    ///   - heartbeat.md / notes/heartbeat-log.md -> "reserved_owned_by_heartbeat"
    static func reservedPathInfo(path: String) -> (String, String)? {
        let expanded = NSString(string: path).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path

        let workdir = EchoAppPaths.workdirPath
        // Only applies to paths inside the workdir.
        guard resolved == workdir || resolved.hasPrefix(workdir + "/") else {
            return nil
        }

        // Build a relative path from workdir root.
        let relative: String
        if resolved == workdir {
            relative = ""
        } else {
            relative = String(resolved.dropFirst(workdir.count + 1)) // strip leading "/"
        }

        // Exact-match + prefix checks.
        if relative == "soul.md" {
            return ("soul.md is the agent identity file and is managed by the soul editor; direct writes are not permitted",
                    "reserved_path")
        }
        if relative == "soul.history" || relative.hasPrefix("soul.history/") {
            return ("soul.history/ is managed by the soul editor; direct writes are not permitted",
                    "reserved_path")
        }
        // Heartbeat-owned paths use a distinct reason key.
        if relative == "heartbeat.md" {
            return ("heartbeat.md is owned by the heartbeat subsystem; direct writes are not permitted",
                    "reserved_owned_by_heartbeat")
        }
        if relative == "notes/heartbeat-log.md" {
            return ("notes/heartbeat-log.md is a heartbeat append-only log; direct edits are not permitted to prevent fake history injection",
                    "reserved_owned_by_heartbeat")
        }

        return nil
    }

    private static func isSensitivePath(_ resolved: String) -> Bool {
        let homeDir = NSHomeDirectory()
        let sensitivePrefixes: [String] = [
            homeDir + "/.ssh",
            homeDir + "/.aws",
            homeDir + "/Library/Keychains",
        ]
        for prefix in sensitivePrefixes {
            if resolved == prefix || resolved.hasPrefix(prefix + "/") {
                return true
            }
        }

        let lower = (resolved as NSString).lastPathComponent.lowercased()
        let secretNames = [".env"]
        let secretExts  = [".pem", ".key", ".p12", ".pfx"]
        if secretNames.contains(lower) { return true }
        for ext in secretExts where lower.hasSuffix(ext) { return true }

        return false
    }
}
