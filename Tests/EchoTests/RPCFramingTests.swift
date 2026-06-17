/// Tests/EchoTests/RPCFramingTests.swift
/// Framing round-trip, fuzz, and error-code invariant tests.

import XCTest
@testable import Echo

final class RPCFramingTests: XCTestCase {

    // MARK: - Encoder / decoder round-trip

    func testRoundTripRequest() throws {
        let req = RPCRequest(id: .int(42), method: "ping", params: nil)
        let data = try RPCFramer.encode(req)
        let (obj, consumed) = try RPCFramer.decode(from: data)!
        XCTAssertEqual(consumed, data.count)
        XCTAssertEqual(obj["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(obj["id"] as? Int, 42)
        XCTAssertEqual(obj["method"] as? String, "ping")
    }

    func testRoundTripResponse() throws {
        let resp = RPCResponse(
            jsonrpc: "2.0",
            id: .string("abc"),
            result: AnyCodable(["pong": AnyCodable(true)] as [String: AnyCodable]),
            error: nil
        )
        let data = try RPCFramer.encode(resp)
        let (obj, _) = try RPCFramer.decode(from: data)!
        XCTAssertEqual(obj["id"] as? String, "abc")
        let result = obj["result"] as? [String: Any]
        XCTAssertEqual(result?["pong"] as? Bool, true)
    }

    func testRoundTripNotification() throws {
        let notif = RPCNotification(
            method: "stream.token",
            params: AnyCodable(["request_id": "r1", "delta": "hello"] as [String: Any])
        )
        let data = try RPCFramer.encode(notif)
        let (obj, _) = try RPCFramer.decode(from: data)!
        XCTAssertEqual(obj["method"] as? String, "stream.token")
        XCTAssertNil(obj["id"])
    }

    func testRoundTripStringID() throws {
        let req = RPCRequest(id: .string("xyz-1"), method: "test", params: nil)
        let data = try RPCFramer.encode(req)
        let (obj, _) = try RPCFramer.decode(from: data)!
        XCTAssertEqual(obj["id"] as? String, "xyz-1")
    }

    // MARK: - Multiple frames in a buffer

    func testDecodeSequentialFrames() throws {
        var buffer = Data()
        for i in 0..<5 {
            let req = RPCRequest(id: .int(i), method: "m\(i)", params: nil)
            buffer.append(try RPCFramer.encode(req))
        }
        var offset = 0
        var count  = 0
        while offset < buffer.count {
            // Pass a fresh Data copy so RPCFramer.decode gets 0-based indices
            let slice = Data(buffer[offset...])
            guard let (_, consumed) = try RPCFramer.decode(from: slice) else { break }
            offset += consumed
            count  += 1
        }
        XCTAssertEqual(count, 5)
    }

    // MARK: - Oversized payload

    func testOversizedPayloadRejected() {
        // Build a fake header claiming a huge body
        let header = "Content-Length: 6000000\r\n\r\n".data(using: .ascii)!
        let body   = Data(repeating: 0x20, count: 100) // much smaller body
        let data   = header + body
        XCTAssertThrowsError(try RPCFramer.decode(from: data)) { error in
            guard case RPCClientError.oversizedPayload = error else {
                XCTFail("Expected oversizedPayload, got \(error)")
                return
            }
        }
    }

    // MARK: - Incomplete frame

    func testIncompleteFrameReturnsNil() throws {
        let req  = RPCRequest(id: .int(1), method: "ping", params: nil)
        let full = try RPCFramer.encode(req)
        // Truncate by 4 bytes
        let partial = full.dropLast(4)
        let result  = try RPCFramer.decode(from: partial)
        XCTAssertNil(result)
    }

    // MARK: - Non-UTF-8 body

    func testNonUTF8BodyThrows() {
        // Build a valid header pointing to an invalid UTF-8 body
        let body   = Data([0xFF, 0xFE, 0x00]) // not valid UTF-8
        let header = "Content-Length: \(body.count)\r\n\r\n".data(using: .ascii)!
        XCTAssertThrowsError(try RPCFramer.decode(from: header + body)) { error in
            guard case RPCClientError.invalidUTF8 = error else {
                XCTFail("Expected invalidUTF8, got \(error)")
                return
            }
        }
    }

    // MARK: - Negative Content-Length

    func testNegativeContentLength() {
        let header = "Content-Length: -1\r\n\r\n".data(using: .ascii)!
        XCTAssertThrowsError(try RPCFramer.decode(from: header)) { error in
            guard case RPCClientError.parseError = error else {
                XCTFail("Expected parseError, got \(error)")
                return
            }
        }
    }

    // MARK: - Error code constants

    func testErrorCodeConstants() {
        XCTAssertEqual(RPCError.parseError,      -32700)
        XCTAssertEqual(RPCError.invalidRequest,  -32600)
        XCTAssertEqual(RPCError.methodNotFound,  -32601)
        XCTAssertEqual(RPCError.invalidParams,   -32602)
        XCTAssertEqual(RPCError.internalError,   -32603)
        XCTAssertEqual(RPCError.toolPermDenied,  -32000)
        XCTAssertEqual(RPCError.userCancelled,   -32001)
        XCTAssertEqual(RPCError.timeout,         -32002)
        XCTAssertEqual(RPCError.brainUnhealthy,  -32003)
    }

    // MARK: - Fuzz: 1000 iterations of malformed frames (no crash requirement)

    func testFuzz1000Iterations() throws {
        var crashed = false
        let seed: UInt64 = 0xDEADBEEFCAFEBABE

        for i in 0..<1000 {
            let mutated = makeFuzzInput(seed: seed &+ UInt64(i), iteration: i)
            do {
                _ = try RPCFramer.decode(from: mutated)
                // nil return is fine - incomplete frame
            } catch {
                // Error is fine - framing errors are expected
                // What MUST NOT happen: a crash or an unhandled exception
                // that propagates beyond this try block.
            }
        }

        // If we reach here without a crash the test passes.
        XCTAssertFalse(crashed)
    }

    /// Generate a variety of fuzz inputs: truncated frames, random bytes,
    /// valid header with bad body, unicode stress, zero-length, large.
    private func makeFuzzInput(seed: UInt64, iteration: Int) -> Data {
        var rng = SeedRNG(seed: seed)

        switch iteration % 12 {
        case 0:
            // Completely random bytes
            return Data((0..<rng.next(min: 0, max: 512)).map { _ in UInt8.random(in: 0...255, using: &rng) })

        case 1:
            // Valid header, truncated body
            return "Content-Length: 100\r\n\r\nshort".data(using: .ascii)!

        case 2:
            // Header with non-integer content-length
            return "Content-Length: notanumber\r\n\r\n{}".data(using: .ascii)!

        case 3:
            // Header without content-length
            return "X-Custom: value\r\n\r\n{}".data(using: .ascii)!

        case 4:
            // Negative content-length
            return "Content-Length: -99\r\n\r\n{}".data(using: .ascii)!

        case 5:
            // Oversized content-length
            return "Content-Length: 999999999\r\n\r\n{}".data(using: .ascii)!

        case 6:
            // Valid frame with invalid JSON body
            let body = "not-json-at-all!!".data(using: .utf8)!
            let header = "Content-Length: \(body.count)\r\n\r\n".data(using: .ascii)!
            return header + body

        case 7:
            // Non-UTF-8 body
            let body = Data([0xFF, 0xFE, 0xFD, 0xFC])
            let header = "Content-Length: \(body.count)\r\n\r\n".data(using: .ascii)!
            return header + body

        case 8:
            // Empty data
            return Data()

        case 9:
            // Unicode stress: valid JSON with multi-byte chars
            let text = "{\"method\":\"ping\",\"jsonrpc\":\"2.0\",\"params\":{\"text\":\"日本語テスト\u{1F600}\"}}"
            let body = text.data(using: .utf8)!
            let header = "Content-Length: \(body.count)\r\n\r\n".data(using: .ascii)!
            return header + body

        case 10:
            // Multiple \r\n\r\n in header area
            return "Content-Length: 2\r\n\r\nContent-Length: 3\r\n\r\n{}\r".data(using: .ascii)!

        case 11:
            // Zero content-length with empty JSON object
            let body = "{}".data(using: .utf8)!
            let header = "Content-Length: \(body.count)\r\n\r\n".data(using: .ascii)!
            return header + body

        default:
            return Data()
        }
    }
}

// MARK: - Minimal seeded RNG for deterministic fuzz

private struct SeedRNG: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        // xorshift64
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    mutating func next(min: Int, max: Int) -> Int {
        let range = UInt64(max - min + 1)
        return min + Int(next() % range)
    }
}
