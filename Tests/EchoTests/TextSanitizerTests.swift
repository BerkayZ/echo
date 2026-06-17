/// Tests/EchoTests/TextSanitizerTests.swift
/// TextSanitizer unit tests.
///
/// Test inventory:
///   T1  ANSI CSI strip: "\x1b[31merror\x1b[0m" → "error"
///   T2  ANSI CSI strip: multi-color sequence
///   T3  OSC BEL strip:  ESC ] ... BEL
///   T4  OSC ST strip:   ESC ] ... ESC \
///   T5  Bare ESC strip: ESC + single byte
///   T6  NFC normalization: decomposed "é" → precomposed "é"
///   T7  Cf strip: U+200B (zero-width space) removed
///   T8  Cf strip: U+FEFF (BOM mid-string) removed
///   T9  Cf strip: U+200C, U+200D removed
///   T10 Cf allow-list: U+00AD (soft hyphen) preserved
///   T11 Newlines and tabs preserved
///   T12 Clean string: no mutation (fast path)
///   T13 Combining ANSI + Cf in one string
///   T14 Zl/Zp (line/paragraph separator) stripped

import XCTest
@testable import Echo

final class TextSanitizerTests: XCTestCase {

    // MARK: - T1: ANSI red text wrap

    func test_T1_ansiCSIRedText() {
        let input    = "\u{1B}[31merror\u{1B}[0m"
        let output   = TextSanitizer.sanitizeForDisplay(input)
        XCTAssertEqual(output, "error",
                       "ANSI CSI color sequences should be stripped; got: \(output.debugDescription)")
    }

    // MARK: - T2: multi-color CSI sequence

    func test_T2_ansiMultiColor() {
        // Bold + green + text + reset
        let input  = "\u{1B}[1;32mSuccess\u{1B}[0m — all done"
        let output = TextSanitizer.sanitizeForDisplay(input)
        XCTAssertEqual(output, "Success — all done")
    }

    // MARK: - T3: OSC BEL-terminated (e.g., iTerm2 link)

    func test_T3_oscBEL() {
        // ESC ] 8 ; ; url BEL text ESC ] 8 ; ; BEL
        let input  = "\u{1B}]8;;https://example.com\u{07}Click here\u{1B}]8;;\u{07}"
        let output = TextSanitizer.sanitizeForDisplay(input)
        XCTAssertEqual(output, "Click here")
    }

    // MARK: - T4: OSC ST-terminated (7-bit string terminator)

    func test_T4_oscST() {
        let input  = "\u{1B}]0;window title\u{1B}\\"
        let output = TextSanitizer.sanitizeForDisplay(input)
        XCTAssertEqual(output, "")
    }

    // MARK: - T5: bare ESC (cursor movement etc.)

    func test_T5_bareESC() {
        // ESC M (reverse line feed) + text + ESC 7 (save cursor)
        let input  = "\u{1B}Mfoo\u{1B}7bar"
        let output = TextSanitizer.sanitizeForDisplay(input)
        XCTAssertEqual(output, "foobar")
    }

    // MARK: - T6: NFC normalization

    func test_T6_NFCNormalization() {
        // "e" + combining acute (NFD) should become precomposed é (NFC)
        let decomposed = "re\u{0301}sume\u{0301}"   // re + combining acute + sume + combining acute
        let output     = TextSanitizer.sanitizeForDisplay(decomposed)
        XCTAssertEqual(output, "résumé",
                       "NFD input should normalize to NFC; got: \(output.debugDescription)")
    }

    // MARK: - T7: U+200B zero-width space stripped

    func test_T7_zeroWidthSpaceStripped() {
        let input  = "hel\u{200B}lo"   // zero-width space inserted mid-word
        let output = TextSanitizer.sanitizeForDisplay(input)
        XCTAssertEqual(output, "hello",
                       "U+200B zero-width space (Cf) should be stripped; got: \(output.debugDescription)")
    }

    // MARK: - T8: U+FEFF BOM mid-string stripped

    func test_T8_BOMStripped() {
        let input  = "line1\u{FEFF}line2"
        let output = TextSanitizer.sanitizeForDisplay(input)
        XCTAssertEqual(output, "line1line2",
                       "U+FEFF BOM mid-string (Cf) should be stripped; got: \(output.debugDescription)")
    }

    // MARK: - T9: U+200C and U+200D stripped

    func test_T9_ZWNJandZWJStripped() {
        let input  = "word\u{200C}break\u{200D}joiner"
        let output = TextSanitizer.sanitizeForDisplay(input)
        // Primary: the scalars themselves must be gone.
        XCTAssertFalse(output.unicodeScalars.contains(where: {
            $0.value == 0x200C || $0.value == 0x200D
        }), "Neither ZWNJ (U+200C) nor ZWJ (U+200D) should survive sanitization")
        // Secondary: visible characters are preserved.
        XCTAssertEqual(output, "wordbreakjoiner",
                       "Visible characters must be preserved after stripping ZWNJ/ZWJ")
    }

    // MARK: - T10: U+00AD soft hyphen preserved

    func test_T10_softHyphenPreserved() {
        // U+00AD is in the Cf category but is in our allow-list.
        let input  = "non\u{00AD}break"
        let output = TextSanitizer.sanitizeForDisplay(input)
        XCTAssertTrue(output.unicodeScalars.contains(where: { $0.value == 0x00AD }),
                      "U+00AD soft hyphen should be preserved through sanitization")
    }

    // MARK: - T11: newlines and tabs preserved

    func test_T11_newlinesAndTabsPreserved() {
        let input  = "line1\nline2\tindented"
        let output = TextSanitizer.sanitizeForDisplay(input)
        XCTAssertEqual(output, "line1\nline2\tindented",
                       "Newlines and tabs must be preserved")
    }

    // MARK: - T12: clean string fast path (no mutation)

    func test_T12_cleanStringUnchanged() {
        let input = "Hello, world! This is plain ASCII."
        let output = TextSanitizer.sanitizeForDisplay(input)
        XCTAssertEqual(output, input, "Plain ASCII strings should pass through unchanged")
    }

    // MARK: - T13: combined ANSI + Cf

    func test_T13_combinedANSIandCf() {
        // ANSI-colored text + zero-width space injected inside the visible text.
        let input  = "\u{1B}[32mOK\u{200B}\u{1B}[0m"
        let output = TextSanitizer.sanitizeForDisplay(input)
        XCTAssertEqual(output, "OK",
                       "Both ANSI sequences and Cf chars should be removed; got: \(output.debugDescription)")
    }

    // MARK: - T14: Zl / Zp stripped

    func test_T14_lineParagraphSeparatorStripped() {
        // U+2028 LINE SEPARATOR, U+2029 PARAGRAPH SEPARATOR - both Zl/Zp, not Cf.
        let input  = "line\u{2028}paragraph\u{2029}end"
        let output = TextSanitizer.sanitizeForDisplay(input)
        XCTAssertFalse(output.unicodeScalars.contains(where: {
            $0.value == 0x2028 || $0.value == 0x2029
        }), "Zl/Zp separators should be stripped from display strings")
        XCTAssertEqual(output, "lineparagraphend")
    }
}
