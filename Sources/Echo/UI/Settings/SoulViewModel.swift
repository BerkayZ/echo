/// UI/Settings/SoulViewModel.swift
/// ViewModel for the Soul settings pane.
///
/// Backed by SoulService (actor). Exposes:
/// - currentVersion: Int?          header: live soul_version
/// - currentTimestamp: String?     header: last_edited
/// - currentEditor: String?        header: last_editor ("user" | "agent")
/// - versions: [SoulVersion]       history list, newest-first
/// - selectedVersion: SoulVersion? detail / diff view selection
/// - diffLines: [DiffLine]         simple line-diff vs current soul
/// - isLoading: Bool
/// - isFetchingDiff: Bool
/// - errorMessage: String?
/// - principlesChanged: Bool       warning flag for Operating Principles diffs
/// - diffUnavailable: Bool         get_soul_version RPC not present yet
///
/// Methods:
///   loadVersions() - populate versions + header from SoulService
///   selectVersion(_:) - load diff for selected version
///   rollback(to:) - calls SoulService.rollback; caller must confirm if principlesChanged
///   clearHistory() - calls SoulService.clearHistory
///   refresh() - called on soul.changed notification
///
/// ObservableObject (@MainActor) so SwiftUI views bind with @StateObject / @ObservedObject.
/// Heavy async work dispatched with Task + await back to MainActor.
/// The agent has NO path to this object - it is only reachable from the Settings UI.

import Foundation
import SwiftUI

// MARK: - SoulChangedNotification

/// Internal notification name posted by AppDelegate when `soul.changed` arrives.
/// SoulViewModel subscribes to this so the Soul pane stays live without being
/// coupled to AppDelegate directly.
extension Notification.Name {
    static let soulDidChange = Notification.Name("com.echo.soul.didChange")
}

// MARK: - DiffLine

/// One line of a simple two-sided diff used in the version detail view.
enum DiffKind: Equatable {
    case same
    case added    // present in current, not in the historical version (new addition)
    case removed  // present in the historical version, not in current (deleted since then)
}

struct DiffLine: Identifiable {
    let id: Int        // line index (unique within a diff)
    let kind: DiffKind
    let text: String
}

// MARK: - SoulViewModel

@MainActor
final class SoulViewModel: ObservableObject {

    // MARK: - Published state

    /// Current live soul version number (from the last reload or notification).
    @Published var currentVersion: Int?
    /// ISO-8601 timestamp of the current soul.md (frontmatter `last_edited`).
    @Published var currentTimestamp: String?
    /// Who last edited the current soul.md ("user" or "agent").
    @Published var currentEditor: String?

    /// History list, newest-first.
    @Published var versions: [SoulVersion] = []

    /// The version the user has selected in the history list.
    @Published var selectedVersion: SoulVersion? = nil

    /// Line-diff between the selected version and the current soul.md.
    /// Empty when no version is selected or diff is unavailable.
    @Published var diffLines: [DiffLine] = []

    /// True while versions / header are being fetched.
    @Published var isLoading = false

    /// True while the diff is being fetched for the selected version.
    @Published var isFetchingDiff = false

    /// Non-nil when any operation fails.
    @Published var errorMessage: String? = nil

    /// True when the selected version's Operating Principles differ from the
    /// current soul's principles (or when diff is unavailable - safe default: warn always).
    @Published var principlesChanged = false

    /// True when `get_soul_version` RPC is not yet available (pre-Wave-2 brain).
    /// In this state diff is hidden and principlesChanged defaults to true (warn always).
    @Published var diffUnavailable = false

    // MARK: - Dependencies

    /// The live SoulService - may be updated after init via `connectService(_:)`.
    private var soulService: SoulService

    /// NotificationCenter observer token; held to deregister on deinit.
    private var soulChangedObserver: NSObjectProtocol?

    // MARK: - Init

    init(soulService: SoulService) {
        self.soulService = soulService
    }

    deinit {
        if let token = soulChangedObserver {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Service connection (called by SoulPane after coordinator is available)

    /// Replace the placeholder SoulService with the real coordinator service
    /// and subscribe to soul.changed notifications.
    ///
    /// Must be called on the MainActor before `loadVersions()`.
    func connectService(_ service: SoulService) {
        soulService = service

        // Subscribe to soul.changed notification for live updates.
        // Remove any prior observer (idempotent for multiple calls).
        if let token = soulChangedObserver {
            NotificationCenter.default.removeObserver(token)
        }
        soulChangedObserver = NotificationCenter.default.addObserver(
            forName: .soulDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.refresh()
            }
        }
    }

    // MARK: - Public API

    /// Load the version list and update the header.
    ///
    /// The header (currentVersion / timestamp / editor) is derived from the
    /// newest entry in the returned list. If the list is empty the header is cleared.
    func loadVersions() async {
        isLoading = true
        errorMessage = nil
        do {
            let fetched = try await soulService.listVersions()  // newest-first
            versions = fetched
            // Update header from the most recent version in history.
            if let newest = fetched.first {
                currentVersion = newest.version
                currentTimestamp = newest.timestamp
                currentEditor = newest.lastEditor
            } else {
                currentVersion = nil
                currentTimestamp = nil
                currentEditor = nil
            }
        } catch {
            errorMessage = "Could not load soul version history: \(error.localizedDescription)"
        }
        isLoading = false
    }

    /// Select a history version and load its diff against the current soul.
    ///
    /// If `get_soul_version` is unavailable (`SoulServiceError.unknown` with
    /// method-not-found content, or any error), `diffUnavailable` is set to true
    /// and `principlesChanged` defaults to true (safe default: warn always).
    func selectVersion(_ version: SoulVersion) async {
        selectedVersion = version
        diffLines = []
        principlesChanged = false
        diffUnavailable = false
        isFetchingDiff = true

        do {
            // Fetch both the historical version and current version texts.
            async let historicalText = soulService.getSoulVersion(version.version)
            // "Current" is the newest version in history (already known from versions[0]).
            // If there's a newer version, fetch it; otherwise use a placeholder that
            // signals the diff is against the newest known version.
            let currentVersionNum = versions.first.map { $0.version }
            let currentText: String
            if let cv = currentVersionNum, cv != version.version {
                currentText = (try? await soulService.getSoulVersion(cv)) ?? ""
            } else {
                currentText = ""
            }
            let historical = try await historicalText

            // Compute the diff: historical is the "old" side, current is the "new" side.
            // This means lines added since the historical snapshot appear green (+/.added)
            // and lines that existed only in the older historical copy appear red (-/.removed).
            diffLines = computeDiff(from: historical, to: currentText)

            // Check if Operating Principles differ.
            principlesChanged = principlesDiffer(current: currentText, historical: historical)

        } catch {
            // If get_soul_version is unavailable (not-connected, method-not-found, etc.)
            // we set diffUnavailable=true and principlesChanged=true (warn always).
            diffUnavailable = true
            principlesChanged = true
            diffLines = []
        }
        isFetchingDiff = false
    }

    /// Perform a non-destructive rollback to the given version.
    ///
    /// Precondition: callers must show the principles-changed confirmation alert
    /// before calling this when `principlesChanged` is true. This method does
    /// not show any UI - confirmation is the view's responsibility.
    ///
    /// On success, refreshes the version list and clears the selection.
    ///
    /// - Parameter version: the version to restore.
    func rollback(to version: SoulVersion) async {
        isLoading = true
        errorMessage = nil
        do {
            let newVersion = try await soulService.rollback(to: version.version)
            // Refresh list after rollback (new forward version was created).
            await loadVersions()
            // Update header with the new version number returned by the RPC.
            currentVersion = newVersion
            selectedVersion = nil
            diffLines = []
        } catch {
            errorMessage = "Rollback failed: \(error.localizedDescription)"
        }
        isLoading = false
    }

    /// Delete all soul history files ("Clear History").
    ///
    /// Precondition: callers must show a destructive confirmation alert before
    /// calling this method.
    func clearHistory() async {
        isLoading = true
        errorMessage = nil
        do {
            _ = try await soulService.clearHistory()
            await loadVersions()
            selectedVersion = nil
            diffLines = []
        } catch {
            errorMessage = "Clear history failed: \(error.localizedDescription)"
        }
        isLoading = false
    }

    /// Refresh state in response to a `soul.changed` notification.
    ///
    /// Called by AppDelegate when the Python brain emits `soul.changed`.
    /// Reloads the version list and clears the current diff so the UI reflects
    /// the new live version.
    func refresh() async {
        await loadVersions()
        // Invalidate any open diff (the current version it compared against may
        // now be stale).
        if selectedVersion != nil {
            diffLines = []
            principlesChanged = false
            diffUnavailable = false
        }
    }

    // MARK: - Diff computation

    /// Compute a simple line-by-line diff (LCS-based) between two soul.md texts.
    ///
    /// Parameter semantics: `from` is the older/source side, `to` is the newer/target side.
    /// Returns an array of `DiffLine` entries tagged as `.same`, `.removed` (present in `from`
    /// but not in `to` — i.e. deleted), or `.added` (present in `to` but not in `from` — i.e.
    /// newly introduced).
    ///
    /// Call sites must pass (from: historical, to: current) so that additions in the current
    /// version appear green/`+` and lines deleted since the historical snapshot appear red/`-`.
    ///
    /// This is intentionally simple (no hunk context, no inline word diff) - sufficient
    /// for the soul diff view where files are small (< 3 KB).
    func computeDiff(from older: String, to newer: String) -> [DiffLine] {
        let olderLines = older.isEmpty ? [] : older.components(separatedBy: "\n")
        let newerLines = newer.isEmpty ? [] : newer.components(separatedBy: "\n")

        // Myers diff via a simple DP LCS.
        let lcs = longestCommonSubsequence(olderLines, newerLines)

        var result: [DiffLine] = []
        var lineIndex = 0
        var i = 0, j = 0, k = 0

        while i < olderLines.count || j < newerLines.count {
            if k < lcs.count {
                let (li, lj) = lcs[k]
                // Emit removals: lines in `older` before this LCS anchor (deleted since then).
                while i < li {
                    result.append(DiffLine(id: lineIndex, kind: .removed, text: olderLines[i]))
                    lineIndex += 1; i += 1
                }
                // Emit additions: lines in `newer` before this LCS anchor (added since then).
                while j < lj {
                    result.append(DiffLine(id: lineIndex, kind: .added, text: newerLines[j]))
                    lineIndex += 1; j += 1
                }
                // Emit the common line.
                result.append(DiffLine(id: lineIndex, kind: .same, text: olderLines[i]))
                lineIndex += 1; i += 1; j += 1; k += 1
            } else {
                // Past the last LCS anchor - all remaining lines are removals / additions.
                while i < olderLines.count {
                    result.append(DiffLine(id: lineIndex, kind: .removed, text: olderLines[i]))
                    lineIndex += 1; i += 1
                }
                while j < newerLines.count {
                    result.append(DiffLine(id: lineIndex, kind: .added, text: newerLines[j]))
                    lineIndex += 1; j += 1
                }
            }
        }
        return result
    }

    // MARK: - Principles diff

    /// Returns true if the Operating Principles section text differs between
    /// the current and historical soul.md contents.
    ///
    /// Normalization: strip trailing whitespace per line, drop fully blank lines,
    /// collapse internal runs. Order-sensitive comparison.
    func principlesDiffer(current: String, historical: String) -> Bool {
        let currentPrinciples  = extractPrinciples(from: current)
        let historicalPrinciples = extractPrinciples(from: historical)
        return normalizedLines(currentPrinciples) != normalizedLines(historicalPrinciples)
    }

    // MARK: - Private helpers

    /// Extract the `# Operating Principles` section body from a soul.md text.
    /// Returns an empty string if the section is absent (treats as different).
    private func extractPrinciples(from text: String) -> String {
        guard !text.isEmpty else { return "" }
        let lines = text.components(separatedBy: "\n")
        var inPrinciples = false
        var bodyLines: [String] = []
        for line in lines {
            if line.hasPrefix("# Operating Principles") {
                inPrinciples = true
                continue
            }
            if inPrinciples {
                // Next H1 heading ends the section.
                if line.hasPrefix("# ") { break }
                bodyLines.append(line)
            }
        }
        return bodyLines.joined(separator: "\n")
    }

    /// Normalize a section body for comparison (§2.3 rules).
    private func normalizedLines(_ text: String) -> [String] {
        text.components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                      .trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// LCS of two string arrays. Returns an array of (i, j) index pairs
    /// representing the common subsequence.
    private func longestCommonSubsequence(_ a: [String], _ b: [String]) -> [(Int, Int)] {
        let m = a.count, n = b.count
        // Empty input: no common subsequence.
        guard m > 0, n > 0 else { return [] }
        // For large files (> 1000 lines each) cap the DP to avoid O(n²) slowness -
        // soul.md is < 3 KB / ~60 lines so this cap is never hit in practice.
        guard m <= 1000 && n <= 1000 else { return [] }

        // Build the DP table (dimensions (m+1) x (n+1)).
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 1...m {
            for j in 1...n {
                if a[i - 1] == b[j - 1] {
                    dp[i][j] = dp[i - 1][j - 1] + 1
                } else {
                    dp[i][j] = max(dp[i - 1][j], dp[i][j - 1])
                }
            }
        }
        // Backtrack to extract the (a-index, b-index) pairs.
        var pairs: [(Int, Int)] = []
        var i = m, j = n
        while i > 0 && j > 0 {
            if a[i - 1] == b[j - 1] {
                pairs.append((i - 1, j - 1))
                i -= 1; j -= 1
            } else if dp[i - 1][j] >= dp[i][j - 1] {
                i -= 1
            } else {
                j -= 1
            }
        }
        return pairs.reversed()
    }
}
