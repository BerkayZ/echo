/// Tests/EchoTests/QuietHoursTests.swift
/// QuietHours unit tests.
///
/// Covers:
///   QH1  Non-wrap window: in-window
///   QH2  Non-wrap window: out-window (before start)
///   QH3  Non-wrap window: out-window (after end)
///   QH4  Overnight wrap: in-window (after start)
///   QH5  Overnight wrap: in-window (before end)
///   QH6  Overnight wrap: out-window (between end and start)
///   QH7  nil window: never quiet
///   QH8  Degenerate window (start == end): never quiet
///   QH9  Boundary: exactly at start (non-wrap) - should be IN quiet hours
///   QH10 Boundary: exactly at end (non-wrap) - should be OUT (exclusive end)
///   QH11 Malformed window: treated as no quiet hours
///   QH12 nextFireDate: not in quiet hours → candidate = now + interval
///   QH13 nextFireDate: inside quiet hours → advances to end-of-window
///   QH14 parseTime: valid inputs (including single-digit hour)
///   QH15 parseTime: invalid inputs return nil
///   QH16 Overnight wrap boundary exactly at start
///   QH17 Overnight wrap boundary exactly at end (exclusive)
///   QH18 parseTime: single-digit-hour roundtrip

import XCTest
@testable import Echo

final class QuietHoursTests: XCTestCase {

    // MARK: - Helpers

    /// Build a Date for today at the given hour and minute (local time).
    private func today(hour: Int, minute: Int) -> Date {
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour   = hour
        comps.minute = minute
        comps.second = 0
        return Calendar.current.date(from: comps) ?? Date()
    }

    // MARK: - QH1: Non-wrap in-window

    func test_QH1_nonWrapInWindow() {
        // Window 09:00-17:00; test at 12:00 -> in window.
        let d = today(hour: 12, minute: 0)
        XCTAssertTrue(QuietHours.isQuietNow(d, window: ["09:00", "17:00"]),
                      "12:00 should be inside 09:00–17:00")
    }

    // MARK: - QH2: Non-wrap out-window (before start)

    func test_QH2_nonWrapBeforeStart() {
        let d = today(hour: 8, minute: 59)
        XCTAssertFalse(QuietHours.isQuietNow(d, window: ["09:00", "17:00"]),
                       "08:59 should be outside 09:00–17:00")
    }

    // MARK: - QH3: Non-wrap out-window (after end)

    func test_QH3_nonWrapAfterEnd() {
        let d = today(hour: 17, minute: 1)
        XCTAssertFalse(QuietHours.isQuietNow(d, window: ["09:00", "17:00"]),
                       "17:01 should be outside 09:00–17:00")
    }

    // MARK: - QH4: Overnight wrap in-window (after start)

    func test_QH4_overnightWrapAfterStart() {
        // Window 22:00-08:00; test at 23:30 -> in window.
        let d = today(hour: 23, minute: 30)
        XCTAssertTrue(QuietHours.isQuietNow(d, window: ["22:00", "08:00"]),
                      "23:30 should be inside overnight window 22:00–08:00")
    }

    // MARK: - QH5: Overnight wrap in-window (before end)

    func test_QH5_overnightWrapBeforeEnd() {
        let d = today(hour: 3, minute: 0)
        XCTAssertTrue(QuietHours.isQuietNow(d, window: ["22:00", "08:00"]),
                      "03:00 should be inside overnight window 22:00–08:00")
    }

    // MARK: - QH6: Overnight wrap out-window (between end and start)

    func test_QH6_overnightWrapOutWindow() {
        let d = today(hour: 10, minute: 0)
        XCTAssertFalse(QuietHours.isQuietNow(d, window: ["22:00", "08:00"]),
                       "10:00 should be outside overnight window 22:00–08:00")
    }

    // MARK: - QH7: nil window → never quiet

    func test_QH7_nilWindow() {
        let d = today(hour: 2, minute: 0)
        XCTAssertFalse(QuietHours.isQuietNow(d, window: nil),
                       "nil window should never be quiet")
    }

    // MARK: - QH8: Degenerate window (start == end) → never quiet

    func test_QH8_degenerateWindow() {
        let d = today(hour: 12, minute: 0)
        XCTAssertFalse(QuietHours.isQuietNow(d, window: ["12:00", "12:00"]),
                       "Degenerate window start==end should be treated as no quiet hours")
    }

    // MARK: - QH9: Boundary at start (inclusive)

    func test_QH9_boundaryAtStart() {
        let d = today(hour: 9, minute: 0)
        XCTAssertTrue(QuietHours.isQuietNow(d, window: ["09:00", "17:00"]),
                      "09:00 exactly should be inside (inclusive start)")
    }

    // MARK: - QH10: Boundary at end (exclusive)

    func test_QH10_boundaryAtEnd() {
        let d = today(hour: 17, minute: 0)
        XCTAssertFalse(QuietHours.isQuietNow(d, window: ["09:00", "17:00"]),
                       "17:00 exactly should be outside (exclusive end)")
    }

    // MARK: - QH11: Malformed window → no quiet hours

    func test_QH11_malformedWindow() {
        let d = today(hour: 12, minute: 0)
        // Wrong count
        XCTAssertFalse(QuietHours.isQuietNow(d, window: ["09:00"]))
        // Bad time string
        XCTAssertFalse(QuietHours.isQuietNow(d, window: ["9am", "5pm"]))
        // Out-of-range
        XCTAssertFalse(QuietHours.isQuietNow(d, window: ["25:00", "08:00"]))
    }

    // MARK: - QH12: nextFireDate - not in quiet hours

    func test_QH12_nextFireDateNotInQuietHours() {
        // Candidate lands outside quiet hours - no advancement.
        let now = today(hour: 10, minute: 0)   // outside 22:00-08:00
        let next = QuietHours.nextFireDate(from: now, intervalMinutes: 30, window: ["22:00", "08:00"])
        // Should be approximately now + 30 min (within 5s tolerance for test timing).
        let expected = now.addingTimeInterval(30 * 60)
        XCTAssertEqual(next.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 5,
                       "nextFireDate should be now + interval when not in quiet hours")
    }

    // MARK: - QH13: nextFireDate - inside quiet hours → advance to end

    func test_QH13_nextFireDateInsideQuietHoursAdvancesToEnd() {
        // Candidate lands at 22:30 (inside 22:00-08:00); should advance to 08:00.
        let now = today(hour: 22, minute: 15)   // now is 22:15
        let next = QuietHours.nextFireDate(from: now, intervalMinutes: 15, window: ["22:00", "08:00"])
        // nextFire candidate = 22:30 (inside quiet hours) → should advance past midnight to 08:00.
        let comps = Calendar.current.dateComponents([.hour, .minute], from: next)
        XCTAssertEqual(comps.hour, 8, "nextFireDate should advance to quiet-hours end (08:00 hour)")
        XCTAssertEqual(comps.minute, 0, "nextFireDate should advance to quiet-hours end (minute=0)")
    }

    // MARK: - QH14: parseTime valid

    func test_QH14_parseTimeValid() {
        XCTAssertEqual(QuietHours.parseTime("00:00"), 0)
        XCTAssertEqual(QuietHours.parseTime("08:00"), 480)
        XCTAssertEqual(QuietHours.parseTime("22:30"), 22*60+30)
        XCTAssertEqual(QuietHours.parseTime("23:59"), 23*60+59)
    }

    // MARK: - QH15: parseTime invalid

    func test_QH15_parseTimeInvalid() {
        // Note: "9:00" is VALID (single-digit hour accepted).
        // Invalid cases are inputs that cannot represent a valid 24-hour time.
        XCTAssertNil(QuietHours.parseTime("25:00"))   // hour out of range
        XCTAssertNil(QuietHours.parseTime("09:60"))   // minute out of range
        XCTAssertNil(QuietHours.parseTime("noon"))    // non-numeric
        XCTAssertNil(QuietHours.parseTime(""))        // empty
        XCTAssertNil(QuietHours.parseTime("9:0"))     // minute must be 2 digits
        XCTAssertNil(QuietHours.parseTime("9"))       // no colon
    }

    // MARK: - QH18: single-digit hour roundtrip

    func test_QH18_singleDigitHourParsed() {
        // Python regex accepts "9:00"; Swift parseTime must agree.
        XCTAssertEqual(QuietHours.parseTime("9:00"), 9 * 60,
                       "single-digit hour '9:00' must parse as 540 minutes")
        XCTAssertEqual(QuietHours.parseTime("0:00"), 0,
                       "'0:00' must parse as 0 minutes")
        XCTAssertEqual(QuietHours.parseTime("9:30"), 9 * 60 + 30,
                       "'9:30' must parse as 570 minutes")

        // isQuietNow must work end-to-end with single-digit hour.
        let d = today(hour: 9, minute: 15)
        XCTAssertTrue(QuietHours.isQuietNow(d, window: ["9:00", "17:00"]),
                      "isQuietNow with single-digit hour '9:00' must match 09:15")
        let dBefore = today(hour: 8, minute: 59)
        XCTAssertFalse(QuietHours.isQuietNow(dBefore, window: ["9:00", "17:00"]),
                       "08:59 should be outside [9:00, 17:00]")
    }

    // MARK: - QH16: Overnight wrap boundary exactly at start (inclusive)

    func test_QH16_overnightWrapExactlyAtStart() {
        let d = today(hour: 22, minute: 0)
        XCTAssertTrue(QuietHours.isQuietNow(d, window: ["22:00", "08:00"]),
                      "22:00 should be inside overnight window (inclusive start)")
    }

    // MARK: - QH17: Overnight wrap boundary exactly at end (exclusive)

    func test_QH17_overnightWrapExactlyAtEnd() {
        let d = today(hour: 8, minute: 0)
        XCTAssertFalse(QuietHours.isQuietNow(d, window: ["22:00", "08:00"]),
                       "08:00 should be outside overnight window (exclusive end)")
    }
}
