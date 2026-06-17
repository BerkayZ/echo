/// UI/ChatWindow/TextSanitizer.swift
/// ANSI / Unicode normalization for stdout/stderr rendered in chat.
///
/// Called by ChatViewModel on the `result_summary` field of
/// `stream.tool_result` before appending to the messages array.
/// The raw RPC payload is never mutated - only the display string.
///
/// Policy:
/// - Strip ANSI CSI sequences: ESC [ ... final-byte
/// - Strip ANSI OSC sequences: ESC ] ... ST (BEL or ESC \)
/// - Normalize Unicode to NFC (combining-character normalization)
/// - Strip Unicode general-category Cf (format characters), EXCEPT:
///       U+00AD SOFT HYPHEN - kept (legitimate line-break hint)
///     All other Cf characters, notably:
///       U+200B ZERO WIDTH SPACE
///       U+200C/D ZERO WIDTH NON-JOINER/JOINER
///       U+FEFF BOM / ZERO WIDTH NO-BREAK SPACE
///       U+2028/2029 LINE/PARAGRAPH SEPARATOR (Zl/Zp - also stripped)
///     are removed.
/// - Preserve newlines (\n), carriage returns (\r), tabs (\t), and all
///     printable Unicode above. No other transformations.
///
/// Cf allow-list rationale:
///   U+00AD is the only Cf character with a widely-used, non-adversarial
///   semantic in plain text. U+200C/D (ZWJ/ZWNJ) affect emoji rendering but
///   their presence in exec output is nearly always accidental ANSI residue or
///   copy-paste artefact. U+FEFF as a mid-string BOM is a mis-encoding. All
///   others - zero-width space, line/paragraph separator - are attack vectors
///   for invisible text injection that could cause the displayed summary to
///   look different from what the model received. Stripping is the safe choice.

import Foundation

enum TextSanitizer {

    // MARK: - Public API

    /// Sanitize a string for safe display in the chat view.
    ///
    /// - Parameter s: The raw string (e.g., `result_summary` from a tool result).
    /// - Returns: A display-safe string with ANSI escapes, OSC sequences, and
    ///   format characters stripped, and Unicode NFC-normalized.
    static func sanitizeForDisplay(_ s: String) -> String {
        var result = s

        // 1. Strip ANSI CSI: ESC [ <params> <final>
        //    Pattern: \x1B\[[0-?]*[ -/]*[@-~]
        //    Breakdown:
        //      \x1B\[ - ESC followed by [
        //      [0-?]* - parameter bytes (0x30-0x3F)
        //      [ -/]* - intermediate bytes (0x20-0x2F)
        //      [@-~] - final byte (0x40-0x7E)
        result = ansiCSIRegex.stringByReplacingMatches(
            in: result,
            range: NSRange(result.startIndex..., in: result),
            withTemplate: ""
        )

        // 2. Strip ANSI OSC (BEL-terminated): ESC ] ... BEL
        //    Pattern: \x1B\][^\x07]*\x07
        result = oscBELRegex.stringByReplacingMatches(
            in: result,
            range: NSRange(result.startIndex..., in: result),
            withTemplate: ""
        )

        // 3. Strip ANSI OSC (ST-terminated): ESC ] ... ESC \
        //    Pattern: \x1B\][^\x1B]*\x1B\\
        result = oscSTRegex.stringByReplacingMatches(
            in: result,
            range: NSRange(result.startIndex..., in: result),
            withTemplate: ""
        )

        // 4. Strip any bare ESC sequences not caught above (ESC + 1 byte).
        //    Catches ESC c (reset), ESC 7/8, ESC M, etc.
        result = bareESCRegex.stringByReplacingMatches(
            in: result,
            range: NSRange(result.startIndex..., in: result),
            withTemplate: ""
        )

        // 5. NFC normalization.
        result = result.precomposedStringWithCanonicalMapping

        // 6. Strip Unicode Cf (format) characters except the allow-list,
        //    and also strip Zl (line separator) and Zp (paragraph separator)
        //    which have no useful meaning in plain display text.
        result = stripFormatCharacters(result)

        return result
    }

    // MARK: - Private helpers

    /// Strip Unicode Cf, Zl, Zp category characters, preserving the allow-list.
    ///
    /// Allow-list: U+00AD (SOFT HYPHEN) only.
    ///
    /// Swift's `Unicode.Scalar.Properties.generalCategory` gives us the
    /// Unicode general category for each scalar, so we don't need a table.
    private static func stripFormatCharacters(_ s: String) -> String {
        // Fast-path: if the string has no characters above U+00FF, format
        // chars are unlikely (only U+00AD would survive, so skip the scan).
        // We still run the full scan for correctness; the fast-path just
        // avoids building a new string when there is nothing to strip.
        var needsScan = false
        for scalar in s.unicodeScalars {
            let cat = scalar.properties.generalCategory
            if cat == .format || cat == .lineSeparator || cat == .paragraphSeparator {
                needsScan = true
                break
            }
        }
        guard needsScan else { return s }

        var out = String()
        out.reserveCapacity(s.unicodeScalars.count)
        for scalar in s.unicodeScalars {
            let cat = scalar.properties.generalCategory
            switch cat {
            case .format, .lineSeparator, .paragraphSeparator:
                // Allow U+00AD (SOFT HYPHEN) through; strip everything else.
                if scalar == "\u{00AD}" {
                    out.unicodeScalars.append(scalar)
                }
                // All other Cf/Zl/Zp scalars: drop.
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    // MARK: - Compiled regexes (compiled once, thread-safe)

    /// ANSI CSI: ESC [ <param bytes> <intermediate bytes> <final byte>
    private static let ansiCSIRegex: NSRegularExpression = {
        // \x1B = ESC (U+001B)
        // [0-?]* = parameter bytes 0x30-0x3F
        // [ -/]* = intermediate bytes 0x20-0x2F (note: space is 0x20)
        // [@-~]  = final byte 0x40-0x7E
        // swiftlint:disable:next force_try
        try! NSRegularExpression(
            pattern: "\u{1B}\\[[0-?]*[ -/]*[@-~]",
            options: []
        )
    }()

    /// ANSI OSC BEL-terminated: ESC ] ... BEL (0x07)
    private static let oscBELRegex: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(
            pattern: "\u{1B}\\][^\u{07}]*\u{07}",
            options: [.dotMatchesLineSeparators]
        )
    }()

    /// ANSI OSC ST-terminated: ESC ] ... ESC \
    private static let oscSTRegex: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(
            pattern: "\u{1B}\\][^\u{1B}]*\u{1B}\\\\",
            options: [.dotMatchesLineSeparators]
        )
    }()

    /// Bare ESC + one character (catch-all for remaining escape types).
    /// Runs last so it doesn't consume the [ or ] that CSI/OSC patterns need.
    private static let bareESCRegex: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(
            pattern: "\u{1B}.",
            options: [.dotMatchesLineSeparators]
        )
    }()
}
