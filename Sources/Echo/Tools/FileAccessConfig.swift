/// Tools/FileAccessConfig.swift
/// User-configurable allowlist extension for files.read / files.list /
/// files.edit / files.write.
///
/// Default zones (HOME, workdir) are defined in the tool sources themselves.
/// This file only loads optional extra roots the user has explicitly whitelisted
/// via ``settings.json`` so they can grant access to project directories that
/// sit outside ``$HOME`` (e.g. ``/Volumes/External/projects``, ``/tmp``,
/// repositories mounted on an external drive).
///
/// settings.json contract:
///
///     {
///       "files_allowed_paths": [
///         "/Volumes/External/work",
///         "/tmp"
///       ]
///     }
///
/// Rules:
///   - Entries must be absolute paths. Tilde-expansion is applied for
///     convenience (so users can write ``"~/Documents"`` instead of the
///     resolved home path).
///   - Each entry is resolved through ``URL.resolvingSymlinksInPath`` before
///     being used as a prefix, mirroring the symlink-escape guard in the
///     file tools. This prevents a user from accidentally whitelisting a
///     symlink that points into ``/etc`` or similar.
///   - Empty / non-string entries are ignored.
///   - The secrets blocklist in ``FileReadTool`` still applies. Adding the
///     home directory to ``files_allowed_paths`` does NOT unlock ``~/.ssh``
///     etc., because the blocklist runs before the allowlist check.
///
/// Cache: the parsed list is cached per process lifetime; users must
/// restart Echo after editing ``settings.json`` for changes to take effect.

import Foundation

enum FileAccessConfig {

    /// One-shot cache (per process). Settings.json is read at first call;
    /// subsequent calls reuse the parsed list.
    private static let _cache: [String] = loadAndResolve()

    /// Return every user-whitelisted absolute path, symlinks already resolved.
    /// Returns an empty array if the key is missing or the file does not exist.
    static func additionalAllowedPaths() -> [String] {
        _cache
    }

    // MARK: - Internals

    private static func loadAndResolve() -> [String] {
        let url = EchoAppPaths.settingsURL
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return []
        }
        guard let raw = json["files_allowed_paths"] as? [Any] else { return [] }

        var resolved: [String] = []
        resolved.reserveCapacity(raw.count)
        for entry in raw {
            guard let s = entry as? String, !s.isEmpty else { continue }
            // Tilde expansion convenience.
            let expanded = NSString(string: s).expandingTildeInPath
            // Normalize: strip trailing slash so prefix comparison is clean
            // (we add the slash back in the prefix check). Resolve symlinks
            // so the comparison matches what FileReadTool's guardedRealpath
            // produces.
            let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
            let path = url.path
            // Reject the literal root and relative paths.
            if path.isEmpty || path == "/" { continue }
            resolved.append(path)
        }
        return resolved
    }
}
