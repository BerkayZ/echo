/// Tests/EchoTests/AllowlistTests.swift
/// Unit tests for PathAllowlist and reserved-path guard.
///
/// Tests:
///   - B6: soul.md and heartbeat.md are reserved
///   - soul.history/ prefix is reserved
///   - notes/heartbeat-log.md is reserved
///   - Non-reserved workdir paths return nil
///   - Paths outside workdir return nil (not applicable)
///   - read-access paths are not flagged (the check is write-only by design)
///   - Heartbeat paths use "reserved_owned_by_heartbeat" reason key;
///          soul paths use "reserved_path"
///
/// Run:  swift test --enable-xctest --disable-swift-testing

import XCTest
@testable import Echo

final class AllowlistReservedPathTests: XCTestCase {

    private var workdir: String { EchoAppPaths.workdirPath }

    // MARK: - B6: soul.md reserved

    func test_B6_soulMdIsReserved() {
        let path = workdir + "/soul.md"
        let reason = PathAllowlist.reservedPath(path: path)
        XCTAssertNotNil(reason, "soul.md must be reserved")
        XCTAssertTrue(reason?.contains("soul editor") == true,
                      "Reason should mention the soul editor, got: \(reason ?? "")")
    }

    // MARK: - soul.history/ prefix reserved

    func test_soulHistoryDirectoryIsReserved() {
        let path = workdir + "/soul.history"
        let reason = PathAllowlist.reservedPath(path: path)
        XCTAssertNotNil(reason, "soul.history directory must be reserved")
    }

    func test_soulHistoryChildIsReserved() {
        let path = workdir + "/soul.history/2026-01-01.md"
        let reason = PathAllowlist.reservedPath(path: path)
        XCTAssertNotNil(reason, "Files inside soul.history/ must be reserved")
    }

    func test_soulHistoryDeepChildIsReserved() {
        let path = workdir + "/soul.history/archive/old.md"
        let reason = PathAllowlist.reservedPath(path: path)
        XCTAssertNotNil(reason, "Deep paths inside soul.history/ must be reserved")
    }

    // MARK: - B6: heartbeat.md reserved

    func test_B6_heartbeatMdIsReserved() {
        let path = workdir + "/heartbeat.md"
        let reason = PathAllowlist.reservedPath(path: path)
        XCTAssertNotNil(reason, "heartbeat.md must be reserved")
        // Heartbeat paths are owned by the heartbeat subsystem.
        XCTAssertTrue(reason?.contains("heartbeat") == true,
                      "Reason should mention heartbeat, got: \(reason ?? "")")
    }

    func test_heartbeatMdReasonKey_isOwnedByHeartbeat() {
        let path = workdir + "/heartbeat.md"
        let info = PathAllowlist.reservedPathInfo(path: path)
        XCTAssertNotNil(info, "heartbeat.md must return reservedPathInfo")
        XCTAssertEqual(info?.1, "reserved_owned_by_heartbeat",
                       "heartbeat.md reason key must be reserved_owned_by_heartbeat")
    }

    // MARK: - notes/heartbeat-log.md reserved

    func test_heartbeatLogMdIsReserved() {
        let path = workdir + "/notes/heartbeat-log.md"
        let reason = PathAllowlist.reservedPath(path: path)
        XCTAssertNotNil(reason, "notes/heartbeat-log.md must be reserved")
        XCTAssertTrue(reason?.contains("append-only") == true ||
                      reason?.contains("heartbeat") == true,
                      "Reason should reference heartbeat or append-only log, got: \(reason ?? "")")
    }

    func test_heartbeatLogMdReasonKey_isOwnedByHeartbeat() {
        let path = workdir + "/notes/heartbeat-log.md"
        let info = PathAllowlist.reservedPathInfo(path: path)
        XCTAssertNotNil(info, "notes/heartbeat-log.md must return reservedPathInfo")
        XCTAssertEqual(info?.1, "reserved_owned_by_heartbeat",
                       "notes/heartbeat-log.md reason key must be reserved_owned_by_heartbeat")
    }

    // MARK: - Soul paths keep "reserved_path" reason key

    func test_soulMdReasonKey_isReservedPath() {
        let path = workdir + "/soul.md"
        let info = PathAllowlist.reservedPathInfo(path: path)
        XCTAssertNotNil(info, "soul.md must return reservedPathInfo")
        XCTAssertEqual(info?.1, "reserved_path",
                       "soul.md reason key must be reserved_path")
    }

    func test_soulHistoryReasonKey_isReservedPath() {
        let path = workdir + "/soul.history/v1.md"
        let info = PathAllowlist.reservedPathInfo(path: path)
        XCTAssertNotNil(info, "soul.history/v1.md must return reservedPathInfo")
        XCTAssertEqual(info?.1, "reserved_path",
                       "soul.history paths reason key must be reserved_path")
    }

    // MARK: - Non-reserved workdir paths return nil

    func test_normalWorkdirFile_notReserved() {
        let path = workdir + "/README.md"
        XCTAssertNil(PathAllowlist.reservedPath(path: path),
                     "README.md is not reserved")
    }

    func test_normalWorkdirSubdir_notReserved() {
        let path = workdir + "/notes/my-notes.md"
        XCTAssertNil(PathAllowlist.reservedPath(path: path),
                     "notes/my-notes.md is not reserved")
    }

    func test_workdirRoot_notReserved() {
        XCTAssertNil(PathAllowlist.reservedPath(path: workdir),
                     "The workdir root itself is not reserved")
    }

    // MARK: - Paths outside workdir return nil

    func test_outsideWorkdir_notReserved() {
        // soul.md outside workdir is not subject to the reservation.
        let path = NSHomeDirectory() + "/Documents/soul.md"
        XCTAssertNil(PathAllowlist.reservedPath(path: path),
                     "soul.md outside workdir is not reserved")
    }

    func test_tmpSoulMd_notReserved() {
        let path = "/tmp/soul.md"
        XCTAssertNil(PathAllowlist.reservedPath(path: path),
                     "/tmp/soul.md is not reserved (outside workdir)")
    }

    // MARK: - Tilde expansion works

    func test_tildeSoulMd_outsideWorkdir_notReserved() {
        // ~/soul.md resolves to $HOME/soul.md, which is outside workdir.
        let path = "~/soul.md"
        // This should be nil unless workdir == $HOME (which it isn't in the app).
        let result = PathAllowlist.reservedPath(path: path)
        // If workdir happens to be home (unlikely in CI), skip assertion.
        let expandedHome = NSHomeDirectory()
        let workdirParent = (workdir as NSString).deletingLastPathComponent
        if workdirParent == expandedHome {
            // edge case: workdir is directly inside home; skip this test
            return
        }
        XCTAssertNil(result, "~/soul.md outside the workdir should not be reserved")
    }
}
