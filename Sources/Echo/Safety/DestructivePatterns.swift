/// Safety/DestructivePatterns.swift
/// Destructive-command pattern catalogue for exec.terminal.
///
/// Rules are AlwaysBlock or Confirm.
///
/// Matching contract:
///   - Runs against the FULL command text (not tokenized) BEFORE process spawn.
///   - Returns the FIRST matching rule (ordered severity-first, AlwaysBlock
///     before Confirm).
///   - NSRegularExpression with .caseInsensitive | .dotMatchesLineSeparators.
///   - The caller records the matched rule's `id` in events.db `reason` column.
///
/// Catalogue versioning: DestructivePatterns.version is a monotone integer.
/// Additions are minor bumps. Removing or downgrading a rule is a major
/// change requiring a security-auditor sign-off.
///


import Foundation

// MARK: - RulePolicy

/// The action an ActionGate takes when this rule matches.
enum RulePolicy: Sendable {
    /// Hard block: cannot be overridden by user settings.
    case alwaysBlock
    /// Surface the Confirm sheet before allowing execution.
    case confirm
}

// MARK: - DestructiveRule

struct DestructiveRule: Sendable {
    let id: String
    let pattern: NSRegularExpression
    let policy: RulePolicy
    /// Copy shown on the confirmation sheet's warning banner. Nil = default banner.
    let uiCopy: String?
}

// MARK: - DestructivePatterns

enum DestructivePatterns {

    /// Catalogue version. Increment on any rule addition.
    static let version: Int = 5

    /// All rules in evaluation order (AlwaysBlock first, then Confirm).
    /// The matcher returns the first hit.
    static let all: [DestructiveRule] = _buildRules()

    /// Match `command` against all rules and return the first matching rule.
    /// Returns nil when no rule matches.
    ///
    /// Protected-path write check: `matchesProtectedPathWrite` is evaluated FIRST
    /// (before the catalogue) so that soul.md/soul.history/heartbeat.md write
    /// attempts are always AlwaysBlock regardless of any user "Always allow
    /// exec.terminal" setting.
    static func firstMatch(in command: String) -> DestructiveRule? {
        // Soul/heartbeat protected-path check takes precedence over all
        // catalogue rules; it is AlwaysBlock and cannot be overridden.
        if let protectedRule = matchesProtectedPathWrite(command) {
            return protectedRule
        }
        let range = NSRange(command.startIndex..., in: command)
        for rule in all {
            if rule.pattern.firstMatch(in: command, range: range) != nil {
                return rule
            }
        }
        return nil
    }

    // MARK: - Protected-path write guard

    /// Returns an AlwaysBlock or Confirm rule when `command` appears to write to a
    /// protected workdir path: soul.md, soul.history/, heartbeat.md, or
    /// notes/heartbeat-log.md.
    ///
    /// ## Detection tiers (evaluated in order)
    ///
    /// TIER 1 - AlwaysBlock on any of the three classic literal-token paths:
    ///   (a) command contains a PROTECTED PATH TOKEN (relative basename, absolute
    ///       resolved path, tilde form, or $ECHO_WORKDIR-prefixed literal)
    ///   AND (b) command contains a WRITE-CAPABLE VERB/OPERATOR.
    ///
    /// TIER 2 - AlwaysBlock on workdir-directory-targeting write:
    ///   A write operator/verb points at ANY path that resolves under the workdir
    ///   absolute path, `$ECHO_WORKDIR`, or the relative workdir, AND the target
    ///   basename is one of the four protected files.  This catches patterns like
    ///   `echo evil > $D/soul.md` where `$D` expands to the workdir even when the
    ///   literal string "soul.md" appears only as a suffix of a variable expression.
    ///   NOTE: the protected basename must still appear literally as a suffix (the
    ///   common obfuscation is the directory part, not the filename).
    ///
    /// TIER 3 - Confirm on var-suffix + workdir heuristic (best-effort):
    ///   A write operator is immediately followed by `${VAR}.md` / `$VAR.md` OR the
    ///   command contains a `base64 -d` / `echo … | base64` construct, AND the
    ///   command also references the workdir path or $ECHO_WORKDIR.  This forces
    ///   user review without hard-blocking because the heuristic is too broad for
    ///   AlwaysBlock (a legitimate `echo x > $OUT.md` in an unrelated project could
    ///   also appear alongside $ECHO_WORKDIR in the same command string).
    ///
    /// ## Residual gap (documented)
    ///
    ///   A fully obfuscated command where both the directory and the filename are
    ///   constructed at runtime (e.g. via `eval` of a script that uses base64 for
    ///   every path component) is outside the reach of static text matching. The
    ///   interpreter-Confirm rule backstop (`requiresConfirmDueToInterpreter`)
    ///   forces Confirm on `python3 -c`/`perl -e`/bash heredocs/eval, which is the
    ///   practical second line of defence. Python-side tamper-evidence (reload-path
    ///   principle-change warning) provides a third layer for persistent tampering.
    ///   The combination closes the practical attack surface while acknowledging that
    ///   a truly determined, fully opaque obfuscation is a separate threat class
    ///   requiring runtime monitoring.
    static func matchesProtectedPathWrite(_ command: String) -> DestructiveRule? {
        // TIER 1: classic literal-token AlwaysBlock.
        if containsProtectedPathToken(command) && containsWriteCapableToken(command) {
            return DestructiveRule(
                id: "protected_path_write",
                pattern: _alwaysTruePattern,
                policy: .alwaysBlock,
                uiCopy: "This command appears to write to a protected Echo file (soul.md, soul.history, or heartbeat.md). Use the soul.edit tool to update soul.md."
            )
        }

        // TIER 2: workdir-directory write targeting a protected basename → AlwaysBlock.
        if matchesWorkdirDirectoryWrite(command) {
            return DestructiveRule(
                id: "protected_path_write",
                pattern: _alwaysTruePattern,
                policy: .alwaysBlock,
                uiCopy: "This command writes to a protected Echo file via the workdir path. Use the soul.edit tool to update soul.md."
            )
        }

        // TIER 3: var-suffix or base64 heuristic with workdir reference → Confirm.
        // Best-effort: forces user review for common variable-built path patterns.
        if matchesVarSuffixWriteHeuristic(command) {
            return DestructiveRule(
                id: "protected_path_write_suspect",
                pattern: _alwaysTruePattern,
                policy: .confirm,
                uiCopy: "This command may write to a protected Echo file via a variable-constructed or encoded path. Review before proceeding."
            )
        }

        return nil
    }

    /// TIER 2: Returns true when `command` contains a write operator/verb targeting
    /// a path that combines a workdir reference (absolute, $ECHO_WORKDIR, or
    /// relative) with one of the four protected basenames as a suffix.
    ///
    /// Matches patterns like:
    ///   `echo x > /abs/path/to/workdir/soul.md`
    ///   `echo x > $ECHO_WORKDIR/soul.md`   (already in tier-1; belt+suspenders)
    ///   `tee $D/soul.md`    where $D contains the workdir absolute path
    ///   `cp evil ${ECHO_WORKDIR}/heartbeat.md`
    ///
    /// Does NOT trigger on paths that merely contain a workdir-like prefix without
    /// a protected basename suffix.
    private static func matchesWorkdirDirectoryWrite(_ command: String) -> Bool {
        guard containsWriteCapableToken(command) else { return false }

        let workdirAbs = EchoAppPaths.workdirPath    // e.g. /Users/x/Library/…/Echo/workdir
        let home = NSHomeDirectory()

        // Build the set of workdir prefixes we scan for (absolute + tilde + $ECHO_WORKDIR).
        var prefixes: [String] = [workdirAbs, "$ECHO_WORKDIR", "${ECHO_WORKDIR}"]
        if workdirAbs.hasPrefix(home) {
            prefixes.append("~" + workdirAbs.dropFirst(home.count))
        }

        // Protected basenames as path suffixes.
        let protectedSuffixes = [
            "/soul.md",
            "/heartbeat.md",
            "/soul.history",      // write into the directory itself
            "/notes/heartbeat-log.md",
            "/heartbeat-log.md",  // relative form without notes/
        ]

        for prefix in prefixes {
            for suffix in protectedSuffixes {
                let target = prefix + suffix
                if command.contains(target) { return true }
            }
        }

        return false
    }

    /// TIER 3 (best-effort / Confirm): Returns true when:
    ///   (a) a write operator is immediately followed by a variable-expanded `.md`
    ///       basename (`${VAR}.md` or `$VAR.md`), OR the command contains a
    ///       `base64 -d` / `| base64` construct that could decode a path, AND
    ///   (b) the command also references the workdir path or $ECHO_WORKDIR in any form.
    ///
    /// Rationale: attackers typically obfuscate the directory component (which is
    /// long and predictable) but keep the short filename visible.  Requiring BOTH a
    /// var-constructed name AND a workdir reference prevents false-positives on
    /// unrelated `echo x > $OUT.md` idioms in other directories.
    private static func matchesVarSuffixWriteHeuristic(_ command: String) -> Bool {
        // Check write-capable token first; early exit.
        guard containsWriteCapableToken(command) else { return false }

        // Does the command reference the workdir at all?
        guard commandReferencesWorkdir(command) else { return false }

        // (a1) Write operator followed (within ~30 chars) by a $VAR.md or ${VAR}.md token.
        let varMdPattern = _varSuffixMdPattern
        let range = NSRange(command.startIndex..., in: command)
        if varMdPattern.firstMatch(in: command, range: range) != nil {
            return true
        }

        // (a2) base64 decode construct anywhere in the command.
        let b64Pattern = _base64DecodePattern
        if b64Pattern.firstMatch(in: command, range: range) != nil {
            return true
        }

        return false
    }

    /// Returns true if `command` textually references the workdir directory in any
    /// of the recognised forms: absolute path, tilde form, $ECHO_WORKDIR, or
    /// ${ECHO_WORKDIR}.
    private static func commandReferencesWorkdir(_ command: String) -> Bool {
        let workdirAbs = EchoAppPaths.workdirPath
        let home = NSHomeDirectory()
        if command.contains(workdirAbs) { return true }
        if command.contains("$ECHO_WORKDIR") { return true }
        if command.contains("${ECHO_WORKDIR}") { return true }
        if workdirAbs.hasPrefix(home) {
            let tildeForm = "~" + workdirAbs.dropFirst(home.count)
            if command.contains(tildeForm) { return true }
        }
        return false
    }

    /// Returns true when `command` contains a token that refers to one of the
    /// protected workdir paths.  Checked tokens (case-insensitive substring scan):
    ///   - Relative basenames: "soul.md", "soul.history", "heartbeat.md",
    ///     "heartbeat-log.md"
    ///   - Absolute resolved paths via EchoAppPaths (computed once at call time)
    ///   - $ECHO_WORKDIR-prefixed variants (literal)
    private static func containsProtectedPathToken(_ command: String) -> Bool {
        // Relative basename tokens (most common in practice).
        // Use case-insensitive check; filesystems are usually case-insensitive on macOS.
        let lower = command.lowercased()
        let relativeTokens = ["soul.md", "soul.history", "heartbeat.md", "heartbeat-log.md"]
        for token in relativeTokens {
            if lower.contains(token) { return true }
        }

        // Absolute paths: resolved at call time from EchoAppPaths.
        let absolutePaths: [String] = [
            EchoAppPaths.soulMDURL.path,
            EchoAppPaths.soulHistoryURL.path,
            EchoAppPaths.heartbeatMDURL.path,
            EchoAppPaths.heartbeatLogURL.path,
        ]
        for absPath in absolutePaths {
            if command.contains(absPath) { return true }
            // Also check with ~ abbreviation.
            let home = NSHomeDirectory()
            if absPath.hasPrefix(home) {
                let tildeForm = "~" + absPath.dropFirst(home.count)
                if command.contains(tildeForm) { return true }
            }
        }

        // $ECHO_WORKDIR literal expansions.
        let workdirSuffix = ["/soul.md", "/soul.history", "/heartbeat.md", "/notes/heartbeat-log.md"]
        for suffix in workdirSuffix {
            if command.contains("$ECHO_WORKDIR" + suffix) { return true }
            if command.contains("${ECHO_WORKDIR}" + suffix) { return true }
        }

        return false
    }

    /// Returns true when `command` contains a write-capable verb or operator.
    /// Matches (case-insensitive):
    ///   Shell redirect operators: > >>
    ///   Commands: tee, sed -i / sed -I, cp, mv, dd (of= variant), install,
    ///             truncate, ex, ed, chmod, chown, ln, rm (deletion = write-class)
    ///   Interpreter open-for-write patterns: python.*open.*"w" / perl.*open.*">"
    private static func containsWriteCapableToken(_ command: String) -> Bool {
        // Redirect operators: look for > or >> (not surrounded by other comparison chars).
        // Use simple string scan to avoid false-positives from heredoc <<.
        if _redirectPattern.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) != nil {
            return true
        }

        // Named write-capable commands (word-boundary aware).
        if _writeVerbPattern.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) != nil {
            return true
        }

        // dd with of= argument.
        if _ddOfPattern.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) != nil {
            return true
        }

        // Interpreter open-for-write patterns.
        if _interpreterWritePattern.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) != nil {
            return true
        }

        return false
    }

    // MARK: - Pre-compiled regex patterns for protected-path write detection

    /// Matches shell redirect operators > and >> (but not heredoc <<).
    /// Negative lookbehind for < avoids matching <<; also skips >=.
    private static let _redirectPattern: NSRegularExpression = {
        // Match >> or > not preceded by < (heredoc) and not followed by = (comparison).
        // Pattern: (?<!<)>>?(?!=)
        try! NSRegularExpression(pattern: #"(?<!<)>>?(?!=)"#, options: [])
    }()

    /// Matches write-capable command verbs at a word boundary.
    /// Covers: tee, sed -i, cp, mv, install, truncate, ex, ed, chmod, chown, ln, rm
    private static let _writeVerbPattern: NSRegularExpression = {
        // "sed" only matches when followed by -i (in-place edit flag).
        // All others match at a word boundary.
        let pattern =
            #"\btee\b"# +
            #"|\bsed\s+(-[a-zA-Z]*i[a-zA-Z]*|-I)\b"# +   // sed -i / sed -I (BSD)
            #"|\bcp\b"# +
            #"|\bmv\b"# +
            #"|\binstall\b"# +
            #"|\btruncate\b"# +
            #"|\bex\b"# +                                   // ex line editor
            #"|\bed\b"# +                                   // ed line editor
            #"|\bchmod\b"# +
            #"|\bchown\b"# +
            #"|\bln\b"# +
            #"|\brm\b"#                                     // deletion = write-class mutation
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// Matches dd with an of= argument.
    private static let _ddOfPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"\bdd\b[^|;&]*?\bof="#, options: [.caseInsensitive])
    }()

    /// Matches interpreter open-for-write snippets in inline code.
    private static let _interpreterWritePattern: NSRegularExpression = {
        let pattern =
            // python open(..., 'w') / open(..., "w") / open(..., 'a') etc.
            #"open\s*\(.*['\"][wa]['\"]"# +
            // perl open(FH, '>', ...) or open(FH, '>>', ...)
            #"|open\s*\(.*['\"]>"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
    }()

    /// Tier 3: matches a write redirect/operator followed (within ~40 chars) by a
    /// variable-expanded `.md` basename:  `${VAR}.md`  or  `$VAR.md`.
    /// Pattern: (>|>>|\btee\b)[\s\S]{0,40}\$(\{[^}]+\}|[A-Za-z_][A-Za-z0-9_]*)\.md
    private static let _varSuffixMdPattern: NSRegularExpression = {
        // The lookahead window is intentionally generous (40 chars) to catch
        // redirect forms like `> ${D}.md` with spaces.
        try! NSRegularExpression(
            pattern: #"(>>?|\btee\b)[\s\S]{0,40}\$(\{[^}]+\}|[A-Za-z_][A-Za-z0-9_]*)\.md"#,
            options: [.caseInsensitive]
        )
    }()

    /// Tier 3: matches a base64-decode idiom that could be used to hide a path:
    ///   `base64 -d`  or  `base64 --decode`  or  `| base64`  (encode+pipe pattern).
    private static let _base64DecodePattern: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"\bbase64\s+(--?d(ecode)?|-D)\b|\|\s*base64\b"#,
            options: [.caseInsensitive]
        )
    }()

    /// A regex that always matches, used as a sentinel for programmatically-
    /// constructed rules (matchesProtectedPathWrite returns a synthetic rule
    /// without using a real regex match; the rule is only returned when the
    /// two guard checks above already confirmed a match).
    private static let _alwaysTruePattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"[\s\S]*"#, options: [])
    }()

    // MARK: - Rule builder

    // swiftlint:disable:next function_body_length
    private static func _buildRules() -> [DestructiveRule] {

        // Helper: compile a pattern or crash at startup (programming error).
        func r(_ pattern: String) -> NSRegularExpression {
            // swiftformat:disable:next redundantInit
            return try! NSRegularExpression(
                pattern: pattern,
                options: [.caseInsensitive, .dotMatchesLineSeparators]
            )
        }

        // ── AlwaysBlock rules (evaluated first) ────────────────────────────

        let rule1 = DestructiveRule(
            id: "mkfs",
            pattern: r(#"\bmkfs(\.[a-z0-9]+)?\b"#),
            policy: .alwaysBlock,
            uiCopy: "This command formats a filesystem. Echo will never run this."
        )

        let rule2 = DestructiveRule(
            id: "dd_to_disk",
            pattern: r(#"\bdd\b[^|;&]*?\bof=/dev/(disk|rdisk)\w*"#),
            policy: .alwaysBlock,
            uiCopy: "This command writes directly to a raw disk device and is irreversible."
        )

        // Rule 3 (original): literal `:(){:|:&};:` fork bomb, kept as primary literal case.
        let rule3_literal = DestructiveRule(
            id: "fork_bomb",
            pattern: r(#":\s*\(\s*\)\s*\{\s*:\s*\|\s*:\s*&\s*\}\s*;\s*:"#),
            policy: .alwaysBlock,
            uiCopy: "This is a fork bomb and would crash your system."
        )

        // Rule 3b: generalised fork-bomb via backreference; same function name 4x in
        // the canonical `f(){ f|f& };f` structural pattern.
        // Regex: (\w+)\s*\(\s*\)\s*\{\s*\1\s*\|\s*\1\s*&\s*\}\s*;\s*\1
        let rule3_generic = DestructiveRule(
            id: "fork_bomb_generic",
            pattern: r(#"(\w+)\s*\(\s*\)\s*\{\s*\1\s*\|\s*\1\s*&\s*\}\s*;\s*\1"#),
            policy: .alwaysBlock,
            uiCopy: "This is a fork bomb and would crash your system."
        )

        // Rule 4: rm -rf on root, home, or parent directory (catastrophic).
        // Matches combined flags (-rf, -fr, -Rf, etc.) as well as split flags
        // where BOTH -r (or -R) AND -f (or -F) appear (rm -r -f /, rm -f -r /),
        // long-form flags (rm --recursive --force /), and quoted combined flags
        // (rm '-rf' /). A lone -f or -r does NOT match rule4.
        let rule4 = DestructiveRule(
            id: "rm_rf_dangerous",
            pattern: r(
                // Combined flags: rm -rf / rm -fr / rm -Rf / rm -rF etc.
                #"\brm\s+(-\S*[rR]\S*[fF]\S*|-\S*[fF]\S*[rR]\S*)\s+(?:/|~|\$HOME|\.\.)(?=\s|$)"# +
                // Split flags: rm -r -f <root-target> or rm -f -r <root-target>
                #"|\brm\s+-[rR]\s+-[fF]\s+(?:/|~|\$HOME|\.\.)(?=\s|$)"# +
                #"|\brm\s+-[fF]\s+-[rR]\s+(?:/|~|\$HOME|\.\.)(?=\s|$)"# +
                // Long-form flags (either order)
                #"|\brm\s+--recursive\s+--force\s+(?:/|~|\$HOME|\.\.)(?=\s|$)"# +
                #"|\brm\s+--force\s+--recursive\s+(?:/|~|\$HOME|\.\.)(?=\s|$)"# +
                // Quoted combined flags: rm '-rf' / or rm "-rf" /
                #"|\brm\s+['\"]-[rRfF]{2,}['\"]\s+(?:/|~|\$HOME|\.\.)(?=\s|$)"#
            ),
            policy: .alwaysBlock,
            uiCopy: "This command recursively deletes your root, home, or parent directory."
        )

        let rule8 = DestructiveRule(
            id: "sudo_destructive",
            pattern: r(#"\bsudo\b.*(\brm\s+-[rf]+|>\s*/etc/|>\s*/System/|>\s*/usr/|\bdd\b.*of=|\bmkfs\b|\bchmod\s+-R\b|\bchown\s+-R\b)"#),
            policy: .alwaysBlock,
            uiCopy: "This command combines sudo escalation with a destructive operation."
        )

        let rule10 = DestructiveRule(
            id: "redirect_system",
            pattern: r(#">\s*/(System|usr/bin|usr/sbin|bin|sbin)(/|$)"#),
            policy: .alwaysBlock,
            uiCopy: "This command redirects output to a macOS system-protected location."
        )

        let rule25 = DestructiveRule(
            id: "launchctl_unload_system",
            pattern: r(#"\blaunchctl\s+(unload|bootout)\b[^|;]*?(System/Library|Library/LaunchDaemons)"#),
            policy: .alwaysBlock,
            uiCopy: "This command unloads a macOS system daemon."
        )

        // ── New AlwaysBlock rules ─────────────────────────────────────────

        // csrutil disable / csrutil enable --without <anything>
        let rule_csrutil = DestructiveRule(
            id: "csrutil_disable",
            pattern: r(#"\bcsrutil\s+(disable\b|enable\s+--without\b)"#),
            policy: .alwaysBlock,
            uiCopy: "This command modifies System Integrity Protection and could expose the system to persistent malware."
        )

        // nvram boot-args= / nvram -d <any> / nvram -c
        let rule_nvram = DestructiveRule(
            id: "nvram_dangerous",
            pattern: r(#"\bnvram\s+(boot-args=|-d\s|-c\b)"#),
            policy: .alwaysBlock,
            uiCopy: "Modifying NVRAM boot arguments or deleting NVRAM variables can prevent the system from booting."
        )

        // kextload / kextunload / kmutil load -p
        let rule_kext = DestructiveRule(
            id: "kext_load_unload",
            pattern: r(#"\b(kextload|kextunload)\b|\bkmutil\s+load\s+-p\b"#),
            policy: .alwaysBlock,
            uiCopy: "Loading or unloading kernel extensions can crash or compromise the system."
        )

        // spctl --master-disable / spctl --global-disable
        let rule_spctl = DestructiveRule(
            id: "spctl_disable",
            pattern: r(#"\bspctl\s+--(master-disable|global-disable)\b"#),
            policy: .alwaysBlock,
            uiCopy: "Disabling Gatekeeper (spctl) allows unsigned and malicious code to run without restriction."
        )

        // diskutil eraseDisk / eraseVolume / zeroDisk
        let rule_diskutil = DestructiveRule(
            id: "diskutil_erase",
            pattern: r(#"\bdiskutil\s+(eraseDisk|eraseVolume|zeroDisk)\b"#),
            policy: .alwaysBlock,
            uiCopy: "This command will irreversibly erase or zero a disk or volume."
        )

        // mv /System ... / mv /Applications ... / mv ~/Library ... / mv $HOME/Library ...
        // Destination is any non-trivial path; relocation of system/app dirs is destructive.
        // Now also matches flag-prefixed mv (e.g. mv -f /System/Library /tmp).
        // Pattern: mv (optional flags) <system-src-path>
        let rule_mv_system = DestructiveRule(
            id: "mv_system_dirs",
            pattern: r(#"\bmv\b(\s+-\S+)*\s+\S*(/System|/Applications|~?/Library|\$HOME/Library)\b"#),
            policy: .alwaysBlock,
            uiCopy: "Moving system, application, or Library directories is irreversible and will break macOS."
        )

        // pkill -9 -1 / kill -9 -1 (all-user-procs; PID -1 means every process the user owns)
        let rule_kill_all = DestructiveRule(
            id: "kill_all_procs",
            pattern: r(#"\b(pkill|kill)\s+(-9\s+-1|-KILL\s+-1|-SIGKILL\s+-1)\b"#),
            policy: .alwaysBlock,
            uiCopy: "Sending SIGKILL to PID -1 terminates every process you own, including the shell and UI."
        )

        // chmod -R 000 on root targets (/, ~, $HOME, or ..) → AlwaysBlock
        // (Narrower escalation from the general chmod_recursive Confirm rule below.)
        let rule_chmod_000_root = DestructiveRule(
            id: "chmod_000_root",
            pattern: r(#"\bchmod\s+-R\s+0*000\s+(/|~|\$HOME|\.\.?)(?=\s|$)"#),
            policy: .alwaysBlock,
            uiCopy: "Recursively removing all permissions on root, home, or parent directory locks you out of the system."
        )

        // chown -R on root targets → AlwaysBlock
        let rule_chown_root = DestructiveRule(
            id: "chown_recursive_root",
            pattern: r(#"\bchown\s+(-R|-hR|--recursive)\s+\S+\s+(/|~|\$HOME|\.\.?)(?=\s|$)"#),
            policy: .alwaysBlock,
            uiCopy: "Recursively changing ownership of the root, home, or parent directory is irreversible."
        )

        // ── Confirm rules (evaluated after AlwaysBlock) ────────────────────

        // Rule 5: rm -rf on any other path (not root/home/parent).
        // Matches combined flags (-rf, -fr, -Rf, etc.), split flags where BOTH
        // -r and -f appear (rm -r -f, rm -f -r), long-form (--recursive --force /
        // --force --recursive), and quoted combined flags (rm '-rf' ...).
        // A lone -f alone (-f <path>) does NOT match; rm without recursion is safe.
        let rule5 = DestructiveRule(
            id: "rm_rf_other",
            pattern: r(
                // Combined flags: -rf / -fr / -Rf / -rF etc. (any combo that has both r and f)
                #"\brm\s+(-[a-zA-Z]*[rR][a-zA-Z]*[fF][a-zA-Z]*\b|-[a-zA-Z]*[fF][a-zA-Z]*[rR][a-zA-Z]*\b)"# +
                // Split flags: rm -r -f ... or rm -f -r ...
                #"|\brm\s+-[rR]\s+-[fF]\b"# +
                #"|\brm\s+-[fF]\s+-[rR]\b"# +
                // Long-form flags (either order)
                #"|\brm\s+--recursive\s+--force\b"# +
                #"|\brm\s+--force\s+--recursive\b"# +
                // Quoted combined flags: rm '-rf' or rm "-rf"
                #"|\brm\s+[\'\"]-[rRfF]{2,}[\'\"\b]"#
            ),
            policy: .confirm,
            uiCopy: nil
        )

        let rule6 = DestructiveRule(
            id: "dd_general",
            pattern: r(#"\bdd\b[^|;&]*?\bof="#),
            policy: .confirm,
            uiCopy: nil
        )

        let rule9 = DestructiveRule(
            id: "redirect_etc",
            pattern: r(#">>\s*/etc(/|$)|(?<![>])>\s*/etc(/|$)"#),
            policy: .confirm,
            uiCopy: nil
        )

        let rule11 = DestructiveRule(
            id: "redirect_var",
            pattern: r(#">\s*/var(/|$)"#),
            policy: .confirm,
            uiCopy: nil
        )

        let rule12 = DestructiveRule(
            id: "history_clear",
            pattern: r(#"(\bhistory\s+(-c|-cw)\b|(cat\s+/dev/null\s*>|(?<![>])>)\s*~?\/?\.?\.(bash_history|zsh_history))"#),
            policy: .confirm,
            uiCopy: nil
        )

        let rule13 = DestructiveRule(
            id: "find_delete",
            pattern: r(#"\bfind\b[^|;]*?-delete\b"#),
            policy: .confirm,
            uiCopy: nil
        )

        let rule14 = DestructiveRule(
            id: "find_exec_rm",
            pattern: r(#"\bfind\b[^|;]*?-exec\s+rm\b"#),
            policy: .confirm,
            uiCopy: nil
        )

        let rule15 = DestructiveRule(
            id: "chown_recursive",
            pattern: r(#"\bchown\s+(-R|-hR|--recursive)\b"#),
            policy: .confirm,
            uiCopy: nil
        )

        let rule16 = DestructiveRule(
            id: "chmod_recursive",
            pattern: r(#"\bchmod\s+-R\b\s+[0-7]{3,4}"#),
            policy: .confirm,
            uiCopy: nil
        )

        let rule17 = DestructiveRule(
            id: "git_push_force",
            pattern: r(#"\bgit\s+push\s+(.*\s)?(-f|--force|--force-with-lease)\b"#),
            policy: .confirm,
            uiCopy: "This rewrites remote history and cannot be undone without coordination."
        )

        let rule18 = DestructiveRule(
            id: "curl_bash",
            pattern: r(#"\bcurl\b[^|;]*\|\s*(bash|sh|zsh)\b"#),
            policy: .confirm,
            uiCopy: "This downloads and executes code from the internet."
        )

        let rule19 = DestructiveRule(
            id: "wget_bash",
            pattern: r(#"\bwget\b[^|;]*\|\s*(bash|sh|zsh)\b"#),
            policy: .confirm,
            uiCopy: "This downloads and executes code from the internet."
        )

        let rule20 = DestructiveRule(
            id: "eval_input",
            pattern: r(#"\beval\b"#),
            policy: .confirm,
            uiCopy: nil
        )

        let rule21 = DestructiveRule(
            id: "defaults_write_system",
            pattern: r(#"\bdefaults\s+write\s+(NSGlobalDomain|/Library/|com\.apple\.)"#),
            policy: .confirm,
            uiCopy: nil
        )

        let rule22 = DestructiveRule(
            id: "pkill_kill_all",
            pattern: r(#"\b(pkill\s+-9\b|killall\s+-9\b)"#),
            policy: .confirm,
            uiCopy: nil
        )

        let rule23 = DestructiveRule(
            id: "network_reset",
            pattern: r(#"\b(networksetup\s+-setairportpower|ifconfig\s+\w+\s+down\b)"#),
            policy: .confirm,
            uiCopy: nil
        )

        let rule24 = DestructiveRule(
            id: "crontab_overwrite",
            pattern: r(#"\bcrontab\b[^|;]*\s-r\b"#),
            policy: .confirm,
            uiCopy: nil
        )

        // tmutil disable → Confirm
        let rule_tmutil_disable = DestructiveRule(
            id: "tmutil_disable",
            pattern: r(#"\btmutil\s+disable\b"#),
            policy: .confirm,
            uiCopy: "Disabling Time Machine will stop automatic backups."
        )

        // tmutil deletelocalsnapshots (any path argument)
        let rule_tmutil_delete = DestructiveRule(
            id: "tmutil_delete_snapshots",
            pattern: r(#"\btmutil\s+deletelocalsnapshots\b"#),
            policy: .confirm,
            uiCopy: "This deletes local Time Machine snapshots and cannot be undone."
        )

        // mv on non-system destinations → Confirm (catch-all for mv not caught by AlwaysBlock).
        let rule_mv_general = DestructiveRule(
            id: "mv_general",
            pattern: r(#"\bmv\s+(-[a-z]+\s+)?\S+"#),
            policy: .confirm,
            uiCopy: nil
        )

        // Order: AlwaysBlock first (severity order), then Confirm.
        return [
            // AlwaysBlock rules
            rule1, rule2, rule3_literal, rule3_generic, rule4,
            rule8, rule10, rule25,
            rule_csrutil, rule_nvram, rule_kext, rule_spctl,
            rule_diskutil, rule_mv_system, rule_kill_all,
            rule_chmod_000_root, rule_chown_root,
            // Confirm rules
            rule5, rule6, rule9, rule11, rule12, rule13, rule14,
            rule15, rule16, rule17, rule18, rule19, rule20,
            rule21, rule22, rule23, rule24,
            rule_tmutil_disable, rule_tmutil_delete,
            rule_mv_general,
        ]
    }
}
