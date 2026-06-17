/// Tests/EchoTests/FileReadToolTests.swift
/// Integration + unit tests for FileReadTool.
///
/// All file operations use a fresh temporary directory; never the user's
/// home directory. The tool's allowlist is temporarily extended to cover
/// the tmp dir by symlinking it inside the Echo workdir.
///
/// Test cases:
///   T1  Read small file; returns full content.
///   T2  Read large file (>10 MB) -> -32000 error "file too large".
///   T3  Symlink escape → -32000 error.
///   T4  Secret path (~/.ssh) → -32000 error.
///   T5  Path outside allowlist (/private/etc) → -32000 error.
///   T6  List dir with glob pattern.
///   T7  List dir recursive.
///   T8  List dir max_results limit.
///   T9  List non-directory → -32002 invalid params error.
///   T10 .env filename → -32000 error.
///
/// Run:  swift test --enable-xctest --disable-swift-testing

import XCTest
@testable import Echo

final class FileReadToolTests: XCTestCase {

    // MARK: - Fixtures

    /// Temporary directory used as a scratch space within the Echo workdir
    /// so it passes the allowlist check.
    private var tmpDir: URL!
    private var tool: FileReadTool!

    override func setUpWithError() throws {
        tool = FileReadTool()

        // Create a scratch directory inside Echo workdir so it's allowlisted.
        let workdir = URL(fileURLWithPath: EchoAppPaths.workdirPath)
        try FileManager.default.createDirectory(
            at: workdir, withIntermediateDirectories: true, attributes: nil)
        let scratch = workdir.appendingPathComponent("test-scratch-\(UUID().uuidString)",
                                                      isDirectory: true)
        try FileManager.default.createDirectory(
            at: scratch, withIntermediateDirectories: true, attributes: nil)
        tmpDir = scratch
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
        tmpDir = nil
        tool = nil
    }

    // MARK: - T1: Read small file returns full content

    func testReadSmallFile() async throws {
        let content = "Hello, Echo!\nThis is a test file.\n"
        let fileURL = tmpDir.appendingPathComponent("small.txt")
        try content.write(to: fileURL, atomically: true, encoding: .utf8)

        let handler = tool.makeReadHandler()
        let result = try await handler(AnyCodable(["path": fileURL.path]))
        let dict = try XCTUnwrap(result?.dictionaryValue)

        let returned = try XCTUnwrap(dict["content"]?.stringValue)
        XCTAssertEqual(returned, content)
        XCTAssertEqual(dict["encoding"]?.stringValue, "utf-8")
        print("[PASS] T1: read small file content matches")
    }

    // MARK: - T2: Read >10 MB file returns -32000

    func testReadLargeFileReturnsError() async throws {
        // Create a ~11 MB file (exceeds the 10 MB guard).
        let fileURL = tmpDir.appendingPathComponent("large.bin")
        let chunk = Data(repeating: 0x41, count: 1024) // 1 KB
        var data = Data()
        for _ in 0..<(11 * 1024) { data.append(chunk) } // 11 MB
        try data.write(to: fileURL, options: .atomic)

        let handler = tool.makeReadHandler()
        do {
            _ = try await handler(AnyCodable(["path": fileURL.path]))
            XCTFail("Expected RPCError for large file")
        } catch let err as RPCError {
            // Size limit returns -32603 (internalError), not -32000 (toolPermDenied).
            // toolPermDenied is reserved for access-control rejections;
            // a size ceiling is a capability/resource constraint.
            XCTAssertEqual(err.code, RPCError.internalError,
                           "large file should return -32603 (internalError), not -32000 (toolPermDenied)")
            XCTAssertTrue(err.message.contains("too large"),
                          "error message should mention 'too large'")
            print("[PASS] T2: large file → -32603: \(err.message)")
        }
    }

    // MARK: - T3: Symlink escape → -32000

    func testSymlinkEscapeRejected() async throws {
        // Create a symlink inside tmpDir that points to /private/etc.
        let linkURL = tmpDir.appendingPathComponent("escape-link")
        try FileManager.default.createSymbolicLink(
            at: linkURL, withDestinationURL: URL(fileURLWithPath: "/private/etc"))

        let handler = tool.makeReadHandler()
        do {
            _ = try await handler(AnyCodable(["path": linkURL.path + "/passwd"]))
            XCTFail("Expected RPCError for symlink escape")
        } catch let err as RPCError {
            XCTAssertEqual(err.code, RPCError.toolPermDenied)
            print("[PASS] T3: symlink escape → -32000: \(err.message)")
        }
    }

    // MARK: - T4: Secret path ~/.ssh rejected

    func testSecretPathSSHRejected() async throws {
        let handler = tool.makeReadHandler()
        let sshPath = NSHomeDirectory() + "/.ssh/id_rsa"
        do {
            _ = try await handler(AnyCodable(["path": sshPath]))
            XCTFail("Expected RPCError for secrets path")
        } catch let err as RPCError {
            XCTAssertEqual(err.code, RPCError.toolPermDenied)
            XCTAssertTrue(err.message.contains("secrets") || err.message.contains("exclusion"),
                          "message should explain secrets exclusion")
            print("[PASS] T4: ~/.ssh path → -32000: \(err.message)")
        }
    }

    // MARK: - T5: Path outside allowlist (/private/etc) rejected

    func testOutsideAllowlistRejected() async throws {
        let handler = tool.makeReadHandler()
        do {
            _ = try await handler(AnyCodable(["path": "/private/etc/hosts"]))
            XCTFail("Expected RPCError for path outside allowlist")
        } catch let err as RPCError {
            XCTAssertEqual(err.code, RPCError.toolPermDenied)
            XCTAssertTrue(err.message.contains("outside") || err.message.contains("allowed"),
                          "message should explain allowlist rejection")
            print("[PASS] T5: /private/etc → -32000: \(err.message)")
        }
    }

    // MARK: - T6: List dir with glob pattern

    func testListWithGlobPattern() async throws {
        // Create files with different extensions.
        try "a".write(to: tmpDir.appendingPathComponent("file1.txt"), atomically: true, encoding: .utf8)
        try "b".write(to: tmpDir.appendingPathComponent("file2.txt"), atomically: true, encoding: .utf8)
        try "c".write(to: tmpDir.appendingPathComponent("other.md"),  atomically: true, encoding: .utf8)

        let handler = tool.makeListHandler()
        let result = try await handler(AnyCodable(["path": tmpDir.path, "pattern": "*.txt"]))
        let dict = try XCTUnwrap(result?.dictionaryValue)
        let entriesRaw = dict["entries"]?.value as? [[String: Any]] ?? []

        XCTAssertEqual(entriesRaw.count, 2, "Only .txt files should match")
        let names = entriesRaw.compactMap { $0["name"] as? String }.sorted()
        XCTAssertEqual(names, ["file1.txt", "file2.txt"])
        print("[PASS] T6: glob *.txt matched \(names)")
    }

    // MARK: - T7: List dir recursive

    func testListRecursive() async throws {
        let subDir = tmpDir.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try "top".write(to: tmpDir.appendingPathComponent("top.txt"), atomically: true, encoding: .utf8)
        try "sub".write(to: subDir.appendingPathComponent("sub.txt"), atomically: true, encoding: .utf8)

        let handler = tool.makeListHandler()
        let result = try await handler(AnyCodable(["path": tmpDir.path, "recursive": true]))
        let dict = try XCTUnwrap(result?.dictionaryValue)
        let entriesRaw = dict["entries"]?.value as? [[String: Any]] ?? []

        // Should include: subdir/, top.txt, sub.txt.
        XCTAssertGreaterThanOrEqual(entriesRaw.count, 3,
                                    "Recursive list should include subdirectory and its contents")
        print("[PASS] T7: recursive list returned \(entriesRaw.count) entries")
    }

    // MARK: - T8: List dir respects max_results

    func testListMaxResults() async throws {
        for i in 0..<10 {
            try "\(i)".write(to: tmpDir.appendingPathComponent("f\(i).txt"),
                             atomically: true, encoding: .utf8)
        }

        let handler = tool.makeListHandler()
        let result = try await handler(AnyCodable(["path": tmpDir.path, "max_results": 5]))
        let dict = try XCTUnwrap(result?.dictionaryValue)
        let entriesRaw = dict["entries"]?.value as? [[String: Any]] ?? []
        XCTAssertLessThanOrEqual(entriesRaw.count, 5, "max_results=5 should cap output")
        print("[PASS] T8: max_results capped to \(entriesRaw.count)")
    }

    // MARK: - T9: List on a file (not directory) → invalid params

    func testListOnFileFails() async throws {
        let fileURL = tmpDir.appendingPathComponent("not-a-dir.txt")
        try "x".write(to: fileURL, atomically: true, encoding: .utf8)

        let handler = tool.makeListHandler()
        do {
            _ = try await handler(AnyCodable(["path": fileURL.path]))
            XCTFail("Expected RPCError when listing a file")
        } catch let err as RPCError {
            XCTAssertEqual(err.code, RPCError.invalidParams)
            print("[PASS] T9: listing file → -32602: \(err.message)")
        }
    }

    // MARK: - T10: .env file rejected

    func testEnvFileRejected() async throws {
        // Create a .env file inside the workdir (allowlisted zone).
        let envFile = tmpDir.appendingPathComponent(".env")
        try "SECRET=abc".write(to: envFile, atomically: true, encoding: .utf8)

        let handler = tool.makeReadHandler()
        do {
            _ = try await handler(AnyCodable(["path": envFile.path]))
            XCTFail("Expected RPCError for .env file")
        } catch let err as RPCError {
            XCTAssertEqual(err.code, RPCError.toolPermDenied)
            XCTAssertTrue(err.message.contains("secrets") || err.message.contains("exclusion"))
            print("[PASS] T10: .env → -32000: \(err.message)")
        }
    }

    // MARK: - T11: .pem extension rejected

    func testPEMExtensionRejected() async throws {
        let pemFile = tmpDir.appendingPathComponent("server.pem")
        try "CERT".write(to: pemFile, atomically: true, encoding: .utf8)

        let handler = tool.makeReadHandler()
        do {
            _ = try await handler(AnyCodable(["path": pemFile.path]))
            XCTFail("Expected RPCError for .pem file")
        } catch let err as RPCError {
            XCTAssertEqual(err.code, RPCError.toolPermDenied)
            print("[PASS] T11: .pem → -32000: \(err.message)")
        }
    }

    // MARK: - T12: files.read missing params → invalid params

    func testReadMissingParamsFails() async throws {
        let handler = tool.makeReadHandler()
        do {
            _ = try await handler(nil)
            XCTFail("Expected RPCError for missing params")
        } catch let err as RPCError {
            XCTAssertEqual(err.code, RPCError.invalidParams)
            print("[PASS] T12: nil params → -32602")
        }
    }
}
