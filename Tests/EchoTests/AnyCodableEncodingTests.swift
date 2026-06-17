/// Tests/EchoTests/AnyCodableEncodingTests.swift
///
/// Regression coverage for the AnyCodable encoder.
///
/// Background:
///   The default switch in `AnyCodable.encode(to:)` only matched
///   `[String: AnyCodable]`. When `RPCClient.callRaw` wrapped a typed param
///   struct via `encodeToAnyCodable(_:)`, the JSONSerialization output (an
///   `NSDictionary` bridged to `[String: Any]`) fell through to the default
///   case and was emitted as `null`. Every typed RPC therefore reached the
///   Python brain with `params: null`, which triggered -32602
///   "Invalid handle_user_message params: text Field required".
///
///   These tests pin the encoder's behaviour for the shapes that JSON
///   serialization actually produces (nested dicts, arrays, NSNumber
///   booleans/ints/doubles) so the regression cannot reintroduce itself.

import XCTest
@testable import Echo

final class AnyCodableEncodingTests: XCTestCase {

    private func encodeToJSON(_ ac: AnyCodable) throws -> String {
        let data = try JSONEncoder().encode(ac)
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - Plain Swift dict round-trip

    func test_AnyCodable_encodesPlainStringAnyDict() throws {
        // [String: Any] is what JSONSerialization.jsonObject(with:) returns.
        let raw: [String: Any] = ["text": "hello", "n": 42]
        let ac = AnyCodable(raw)
        let json = try encodeToJSON(ac)

        // Must NOT collapse to null - order isn't deterministic across runs.
        XCTAssertFalse(json == "null", "AnyCodable encoded a [String: Any] as null")
        XCTAssertTrue(json.contains("\"text\":\"hello\""), "missing text key: \(json)")
        XCTAssertTrue(json.contains("\"n\":42"),           "missing n=42 key: \(json)")
    }

    // MARK: - End-to-end: JSONSerialization output round-trips

    func test_AnyCodable_roundTripsJSONSerializationOutput() throws {
        struct Params: Codable {
            let text: String
            let attachments: [String]?
        }
        let p = Params(text: "hello", attachments: nil)
        let encoded = try JSONEncoder().encode(p)
        let obj     = try JSONSerialization.jsonObject(with: encoded)

        let json = try encodeToJSON(AnyCodable(obj))
        XCTAssertNotEqual(json, "null",
                          "JSONSerialization-produced NSDictionary lost in AnyCodable")
        XCTAssertEqual(json, "{\"text\":\"hello\"}")
    }

    // MARK: - Nested array of dicts

    func test_AnyCodable_encodesArrayOfDicts() throws {
        let raw: [Any] = [
            ["k": "a"] as [String: Any],
            ["k": "b"] as [String: Any],
        ]
        let json = try encodeToJSON(AnyCodable(raw))
        XCTAssertEqual(json, "[{\"k\":\"a\"},{\"k\":\"b\"}]")
    }

    // MARK: - NSNumber disambiguation

    func test_AnyCodable_encodesNSNumberBoolAsBool() throws {
        let json = try encodeToJSON(AnyCodable(NSNumber(value: true)))
        XCTAssertEqual(json, "true")
    }

    func test_AnyCodable_encodesNSNumberIntAsInt() throws {
        let json = try encodeToJSON(AnyCodable(NSNumber(value: 7)))
        XCTAssertEqual(json, "7")
    }

    // MARK: - jsonCompatible: response decode path (REGRESSION)

    /// JSONSerialization wraps every JSON number as NSNumber. Before this
    /// fix, `jsonCompatible` matched NSNumber via `as Bool` first - turning
    /// every integer response field into `true`, which then failed
    /// `JSONDecoder().decode(SomeStruct.self)` with "Expected to decode Int
    /// but found bool instead." Re-encoding the InitializeResult payload
    /// here pins the canonical Int representation.
    func test_jsonCompatible_preservesIntegerAcrossRoundTrip() throws {
        let pythonResponse = #"{"version":"0.1.0","capabilities":[],"soul_version":1,"pending_tasks":0}"#
        let parsed = try JSONSerialization.jsonObject(with: Data(pythonResponse.utf8))
        let recoded = try JSONSerialization.data(
            withJSONObject: AnyCodable(parsed).jsonCompatible
        )
        let normalized = String(data: recoded, encoding: .utf8) ?? ""

        // Booleans must remain "0/1" / "true/false" exactly as the original.
        XCTAssertTrue(normalized.contains("\"soul_version\":1"),
                      "soul_version must stay an Int, got: \(normalized)")
        XCTAssertTrue(normalized.contains("\"pending_tasks\":0"),
                      "pending_tasks must stay an Int, got: \(normalized)")
        XCTAssertFalse(normalized.contains("\"soul_version\":true"),
                       "integer must not be coerced to bool")
    }

    func test_jsonCompatible_preservesBooleanAcrossRoundTrip() throws {
        let pythonResponse = #"{"bedrock_configured":false,"hard_stop_active":true}"#
        let parsed = try JSONSerialization.jsonObject(with: Data(pythonResponse.utf8))
        let recoded = try JSONSerialization.data(
            withJSONObject: AnyCodable(parsed).jsonCompatible
        )
        let normalized = String(data: recoded, encoding: .utf8) ?? ""
        XCTAssertTrue(normalized.contains("\"bedrock_configured\":false"),
                      "bool false must stay bool, got: \(normalized)")
        XCTAssertTrue(normalized.contains("\"hard_stop_active\":true"),
                      "bool true must stay bool, got: \(normalized)")
    }

    /// End-to-end: simulate the full RPC response path through AnyCodable and
    /// confirm a strict `Codable` struct decodes without typeMismatch.
    func test_jsonCompatible_decodesInitializeResult() throws {
        struct LocalInitializeResult: Codable {
            let version: String
            let capabilities: [String]
            let soul_version: Int
        }
        let pythonResponse = #"{"jsonrpc":"2.0","id":1,"result":{"version":"0.1.0","capabilities":[],"soul_version":1}}"#
        let frame = try JSONSerialization.jsonObject(with: Data(pythonResponse.utf8)) as! [String: Any]
        let raw = AnyCodable(frame["result"])
        let bytes = try JSONSerialization.data(withJSONObject: raw.jsonCompatible)
        let decoded = try JSONDecoder().decode(LocalInitializeResult.self, from: bytes)
        XCTAssertEqual(decoded.version, "0.1.0")
        XCTAssertEqual(decoded.soul_version, 1)
        XCTAssertEqual(decoded.capabilities, [])
    }

    func test_AnyCodable_encodesNSNumberDoubleAsDouble() throws {
        let json = try encodeToJSON(AnyCodable(NSNumber(value: 1.5)))
        // Swift may emit 1.5 or 1.5e0 depending on platform; assert numeric round-trip
        // with .allowFragments because the encoded payload is a bare number.
        let parsed = try JSONSerialization.jsonObject(
            with: Data(json.utf8), options: [.allowFragments]
        )
        XCTAssertEqual((parsed as? NSNumber)?.doubleValue, 1.5)
    }
}
