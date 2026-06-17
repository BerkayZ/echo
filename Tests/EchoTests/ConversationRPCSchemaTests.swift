/// Tests/EchoTests/ConversationRPCSchemaTests.swift
/// Round-trip encode/decode tests for the conversation persistence RPC schema types.
///
/// Verifies that:
/// - NewConversationParams encodes to {} and NewConversationResult decodes correctly.
/// - ListConversationsParams encodes default values and overrides.
/// - ConversationSummary round-trips all fields including the derived title.
/// - ListConversationsResult round-trips an array of ConversationSummary.
/// - LoadConversationParams round-trips conversation_id.
/// - TurnSummary round-trips all fields; metadata is optional (nil is ok).
/// - LoadConversationResult round-trips turns + truncated flag.
/// - HandleUserMessageParams accepts the optional conversation_id field.

import XCTest
@testable import Echo
import Foundation

final class ConversationRPCSchemaTests: XCTestCase {

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        return e
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        return d
    }()

    // MARK: - NewConversationParams

    func test_NewConversationParams_encodesToEmptyObject() throws {
        let params = NewConversationParams()
        let data = try encoder.encode(params)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertNotNil(json)
        // Empty struct - no keys expected
        XCTAssertEqual(json?.count, 0)
    }

    func test_NewConversationResult_roundTrip() throws {
        let json = #"{"conversation_id": "abc-123-def"}"#.data(using: .utf8)!
        let result = try decoder.decode(NewConversationResult.self, from: json)
        XCTAssertEqual(result.conversation_id, "abc-123-def")

        let encoded = try encoder.encode(result)
        let decoded = try decoder.decode(NewConversationResult.self, from: encoded)
        XCTAssertEqual(decoded.conversation_id, result.conversation_id)
    }

    // MARK: - ListConversationsParams

    func test_ListConversationsParams_defaultValues() throws {
        let params = ListConversationsParams()
        XCTAssertEqual(params.limit, 20)
        XCTAssertEqual(params.offset, 0)
    }

    func test_ListConversationsParams_customValues() throws {
        let params = ListConversationsParams(limit: 50, offset: 10)
        let data = try encoder.encode(params)
        let decoded = try decoder.decode(ListConversationsParams.self, from: data)
        XCTAssertEqual(decoded.limit, 50)
        XCTAssertEqual(decoded.offset, 10)
    }

    func test_ListConversationsParams_decodesFromJSON() throws {
        let json = #"{"limit": 5, "offset": 3}"#.data(using: .utf8)!
        let params = try decoder.decode(ListConversationsParams.self, from: json)
        XCTAssertEqual(params.limit, 5)
        XCTAssertEqual(params.offset, 3)
    }

    // MARK: - ConversationSummary

    func test_ConversationSummary_roundTrip() throws {
        let json = """
        {
            "id": "conv-uuid-1",
            "started_at": "2026-05-25T10:00:00+00:00",
            "last_active_at": "2026-05-25T12:30:00+00:00",
            "title": "Hello there"
        }
        """.data(using: .utf8)!

        let summary = try decoder.decode(ConversationSummary.self, from: json)
        XCTAssertEqual(summary.id, "conv-uuid-1")
        XCTAssertEqual(summary.title, "Hello there")
        XCTAssertEqual(summary.started_at, "2026-05-25T10:00:00+00:00")
        XCTAssertEqual(summary.last_active_at, "2026-05-25T12:30:00+00:00")

        let encoded = try encoder.encode(summary)
        let decoded2 = try decoder.decode(ConversationSummary.self, from: encoded)
        XCTAssertEqual(decoded2, summary)
    }

    func test_ConversationSummary_newConversationTitle() throws {
        let json = """
        {
            "id": "conv-uuid-2",
            "started_at": "2026-05-25T09:00:00+00:00",
            "last_active_at": "2026-05-25T09:00:00+00:00",
            "title": "New conversation"
        }
        """.data(using: .utf8)!

        let summary = try decoder.decode(ConversationSummary.self, from: json)
        XCTAssertEqual(summary.title, "New conversation")
    }

    func test_ConversationSummary_truncatedTitle() throws {
        let longTitle = String(repeating: "A", count: 60) + "..."
        let jsonStr = """
        {
            "id": "conv-uuid-3",
            "started_at": "2026-05-25T08:00:00+00:00",
            "last_active_at": "2026-05-25T08:00:00+00:00",
            "title": "\(longTitle)"
        }
        """
        let json = jsonStr.data(using: .utf8)!
        let summary = try decoder.decode(ConversationSummary.self, from: json)
        XCTAssertTrue(summary.title.hasSuffix("..."))
    }

    // MARK: - ListConversationsResult

    func test_ListConversationsResult_emptyConversations() throws {
        let json = #"{"conversations": []}"#.data(using: .utf8)!
        let result = try decoder.decode(ListConversationsResult.self, from: json)
        XCTAssertEqual(result.conversations.count, 0)
    }

    func test_ListConversationsResult_multipleConversations() throws {
        let json = """
        {
            "conversations": [
                {
                    "id": "c1",
                    "started_at": "2026-05-25T12:00:00+00:00",
                    "last_active_at": "2026-05-25T13:00:00+00:00",
                    "title": "First conversation"
                },
                {
                    "id": "c2",
                    "started_at": "2026-05-25T10:00:00+00:00",
                    "last_active_at": "2026-05-25T11:00:00+00:00",
                    "title": "Second conversation"
                }
            ]
        }
        """.data(using: .utf8)!

        let result = try decoder.decode(ListConversationsResult.self, from: json)
        XCTAssertEqual(result.conversations.count, 2)
        XCTAssertEqual(result.conversations[0].id, "c1")
        XCTAssertEqual(result.conversations[1].id, "c2")
    }

    // MARK: - LoadConversationParams

    func test_LoadConversationParams_roundTrip() throws {
        let params = LoadConversationParams(conversation_id: "some-conv-id")
        let data = try encoder.encode(params)
        let decoded = try decoder.decode(LoadConversationParams.self, from: data)
        XCTAssertEqual(decoded.conversation_id, "some-conv-id")
    }

    // MARK: - TurnSummary

    func test_TurnSummary_withMetadata() throws {
        let json = """
        {
            "id": "turn-uuid-1",
            "role": "user",
            "content": "Hello world",
            "ts": "2026-05-25T10:00:01+00:00",
            "metadata": {"tool": "screen.capture"}
        }
        """.data(using: .utf8)!

        let turn = try decoder.decode(TurnSummary.self, from: json)
        XCTAssertEqual(turn.id, "turn-uuid-1")
        XCTAssertEqual(turn.role, "user")
        XCTAssertEqual(turn.content, "Hello world")
        XCTAssertEqual(turn.ts, "2026-05-25T10:00:01+00:00")
        XCTAssertNotNil(turn.metadata)
    }

    func test_TurnSummary_withNilMetadata() throws {
        let json = """
        {
            "id": "turn-uuid-2",
            "role": "assistant",
            "content": "Hi there",
            "ts": "2026-05-25T10:00:02+00:00",
            "metadata": null
        }
        """.data(using: .utf8)!

        let turn = try decoder.decode(TurnSummary.self, from: json)
        XCTAssertNil(turn.metadata)
    }

    func test_TurnSummary_withoutMetadataField() throws {
        // metadata is optional - absent field should decode without error
        let json = """
        {
            "id": "turn-uuid-3",
            "role": "tool",
            "content": "result",
            "ts": "2026-05-25T10:00:03+00:00"
        }
        """.data(using: .utf8)!

        let turn = try decoder.decode(TurnSummary.self, from: json)
        XCTAssertEqual(turn.role, "tool")
        XCTAssertNil(turn.metadata)
    }

    func test_TurnSummary_roles() throws {
        for role in ["user", "assistant", "tool"] {
            let json = """
            {"id":"t","role":"\(role)","content":"c","ts":"2026-05-25T10:00:00+00:00"}
            """.data(using: .utf8)!
            let turn = try decoder.decode(TurnSummary.self, from: json)
            XCTAssertEqual(turn.role, role)
        }
    }

    // MARK: - LoadConversationResult

    func test_LoadConversationResult_notTruncated() throws {
        let json = """
        {
            "turns": [
                {"id":"t1","role":"user","content":"hi","ts":"2026-05-25T10:00:00+00:00"}
            ],
            "truncated": false
        }
        """.data(using: .utf8)!

        let result = try decoder.decode(LoadConversationResult.self, from: json)
        XCTAssertEqual(result.turns.count, 1)
        XCTAssertFalse(result.truncated)
    }

    func test_LoadConversationResult_truncated() throws {
        let json = #"{"turns": [], "truncated": true}"#.data(using: .utf8)!
        let result = try decoder.decode(LoadConversationResult.self, from: json)
        XCTAssertTrue(result.truncated)
    }

    func test_LoadConversationResult_emptyTurns() throws {
        let json = #"{"turns": [], "truncated": false}"#.data(using: .utf8)!
        let result = try decoder.decode(LoadConversationResult.self, from: json)
        XCTAssertEqual(result.turns.count, 0)
        XCTAssertFalse(result.truncated)
    }

    // MARK: - HandleUserMessageParams with conversation_id

    func test_HandleUserMessageParams_withConversationId() throws {
        let json = """
        {
            "text": "hello",
            "conversation_id": "conv-abc-123"
        }
        """.data(using: .utf8)!

        let params = try decoder.decode(HandleUserMessageParams.self, from: json)
        XCTAssertEqual(params.text, "hello")
        XCTAssertEqual(params.conversation_id, "conv-abc-123")
    }

    func test_HandleUserMessageParams_withoutConversationId() throws {
        let json = #"{"text": "hello"}"#.data(using: .utf8)!
        let params = try decoder.decode(HandleUserMessageParams.self, from: json)
        XCTAssertEqual(params.text, "hello")
        XCTAssertNil(params.conversation_id)
    }

    func test_HandleUserMessageParams_conversationIdNullIsNil() throws {
        let json = #"{"text": "hello", "conversation_id": null}"#.data(using: .utf8)!
        let params = try decoder.decode(HandleUserMessageParams.self, from: json)
        XCTAssertNil(params.conversation_id)
    }

    func test_HandleUserMessageParams_encodesConversationId() throws {
        let params = HandleUserMessageParams(
            text: "test",
            attachments: nil,
            conversation_id: "my-conv-id"
        )
        let data = try encoder.encode(params)
        let decoded = try decoder.decode(HandleUserMessageParams.self, from: data)
        XCTAssertEqual(decoded.conversation_id, "my-conv-id")
    }
}
