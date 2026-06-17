/// Safety/SecretScanner.swift
/// Secret-pattern redaction for stdout/stderr produced by exec.terminal and exec.js.
///
/// Call `SecretScanner.redact(_:)` on stdout/stderr before feeding text to the
/// model and before writing to events.db `result_summary`.
/// The `command_full` column is NOT scrubbed; that's the user's verbatim command.
/// Replacement tokens are `<REDACTED:<kind>>` so the model can reason about
/// what was stripped without seeing the value.
///
/// Conservative by design: better to miss an edge-case secret than to redact
/// paragraphs of legitimate program output.
///
/// Increment `patternVersion` on any pattern addition.

import Foundation

// MARK: - SecretScanner

enum SecretScanner {

    /// Pattern catalogue version. Increment on any pattern addition or change.
    static let patternVersion: Int = 1

    /// Redact known secret patterns in `text`.
    ///
    /// Replacements:
    ///   `<REDACTED:aws_access_key>` - AKIA/ASIA + 16 uppercase alphanumeric chars
    ///   `<REDACTED:github_token>`   - ghp_, gho_, ghs_, ghu_ tokens
    ///   `<REDACTED:slack_token>`    - xoxb-, xoxp-, xoxa- tokens
    ///   `<REDACTED:jwt>`            - three base64url segments, middle >= 20 chars
    ///
    /// - Parameter text: raw stdout/stderr text from a tool execution.
    /// - Returns: `text` with matched secret values replaced by `<REDACTED:<kind>>`.
    static func redact(_ text: String) -> String {
        var result = text
        for (regex, replacement) in _patterns {
            result = regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: NSRange(result.startIndex..., in: result),
                withTemplate: replacement
            )
        }
        return result
    }

    // MARK: - Compiled patterns (built once at first use)

    /// Pairs of (compiled regex, replacement template).
    static let _patterns: [(NSRegularExpression, String)] = _buildPatterns()

    private static func _buildPatterns() -> [(NSRegularExpression, String)] {
        func r(_ pattern: String) -> NSRegularExpression {
            // These are programming-error crashes; patterns are static strings.
            // swiftlint:disable:next force_try
            return try! NSRegularExpression(pattern: pattern, options: [])
        }

        return [
            // AWS access key IDs: AKIA or ASIA followed by exactly 16 uppercase alphanum chars.
            // Anchored with word-boundary lookaheads to avoid partial matches inside longer tokens.
            (
                r(#"(?<![A-Za-z0-9])(AKIA[A-Z0-9]{16}|ASIA[A-Z0-9]{16})(?![A-Za-z0-9])"#),
                "<REDACTED:aws_access_key>"
            ),

            // GitHub personal/OAuth/server/user tokens.
            // gh[posh]_ prefix + 36+ alphanumeric chars. `ghu_` for user-to-server OAuth.
            (
                r(#"gh[poshu]_[A-Za-z0-9]{36,}"#),
                "<REDACTED:github_token>"
            ),

            // Slack bot / user / app tokens.
            (
                r(#"xox[bpa]-[\w-]+"#),
                "<REDACTED:slack_token>"
            ),

            // JWT shape: three base64url segments separated by dots.
            // Segment characters: [A-Za-z0-9_-]. Padding `=` allowed at end of each segment.
            // Guard: header ≥ 10 chars, payload ≥ 20 chars (to avoid short false positives),
            // signature ≥ 20 chars.
            // The pattern is conservative; real JWTs are much longer, this avoids matching
            // short dotted identifiers like version strings ("1.2.3").
            (
                r(#"(?<![A-Za-z0-9_\-.])[A-Za-z0-9_\-]{10,}={0,2}\.[A-Za-z0-9_\-]{20,}={0,2}\.[A-Za-z0-9_\-]{20,}={0,2}(?![A-Za-z0-9_\-.])"#),
                "<REDACTED:jwt>"
            ),
        ]
    }
}
