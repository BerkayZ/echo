/// Brain/RPCSchema.swift
/// Typed Swift representations of JSON-RPC 2.0 wire messages.
///
/// All types are Codable + Sendable.
/// AnyCodable is used for params/result fields whose shape varies per method.

import Foundation

// MARK: - Wire primitives

/// JSON-RPC error object.
struct RPCError: Codable, Sendable, Error {
    let code: Int
    let message: String
    let data: AnyCodable?

    // MARK: Error code constants
    static let parseError        = -32700
    static let invalidRequest    = -32600
    static let methodNotFound    = -32601
    static let invalidParams     = -32602
    static let internalError     = -32603
    static let toolPermDenied    = -32000
    static let userCancelled     = -32001
    static let timeout           = -32002
    static let brainUnhealthy    = -32003

    var localizedDescription: String { "RPCError(\(code)): \(message)" }
}

/// Outgoing request (Swift → Python).
struct RPCRequest: Codable, Sendable {
    let jsonrpc: String
    let id: RPCID
    let method: String
    let params: AnyCodable?

    init(id: RPCID, method: String, params: AnyCodable? = nil) {
        self.jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
    }
}

/// Incoming response (Python → Swift), correlates to an outgoing request id.
struct RPCResponse: Codable, Sendable {
    let jsonrpc: String
    let id: RPCID?
    let result: AnyCodable?
    let error: RPCError?
}

/// Outgoing notification (Swift → Python, no id, no response).
struct RPCNotification: Codable, Sendable {
    let jsonrpc: String
    let method: String
    let params: AnyCodable?

    init(method: String, params: AnyCodable? = nil) {
        self.jsonrpc = "2.0"
        self.method = method
        self.params = params
    }
}

/// Incoming request from Python (has id + method).
struct RPCIncomingRequest: Codable, Sendable {
    let jsonrpc: String
    let id: RPCID
    let method: String
    let params: AnyCodable?
}

/// Incoming notification from Python (method, no id).
struct RPCIncomingNotification: Codable, Sendable {
    let jsonrpc: String
    let method: String
    let params: AnyCodable?
}

// MARK: - RPCID

/// JSON-RPC id: either an Int or a String.
enum RPCID: Codable, Hashable, Sendable, CustomStringConvertible {
    case int(Int)
    case string(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.typeMismatch(
                RPCID.self,
                .init(codingPath: decoder.codingPath,
                      debugDescription: "id must be Int or String")
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let i):    try container.encode(i)
        case .string(let s): try container.encode(s)
        }
    }

    var description: String {
        switch self {
        case .int(let i):    return "\(i)"
        case .string(let s): return s
        }
    }
}

// MARK: - AnyCodable

/// Type-erased Codable wrapper for arbitrary JSON values.
/// Supports: null, Bool, Int, Double, String, [AnyCodable], [String:AnyCodable].
struct AnyCodable: Codable, @unchecked Sendable {
    let value: Any?

    init(_ value: Any?) { self.value = value }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = nil
        } else if let b = try? container.decode(Bool.self) {
            value = b
        } else if let i = try? container.decode(Int.self) {
            value = i
        } else if let d = try? container.decode(Double.self) {
            value = d
        } else if let s = try? container.decode(String.self) {
            value = s
        } else if let arr = try? container.decode([AnyCodable].self) {
            value = arr
        } else if let dict = try? container.decode([String: AnyCodable].self) {
            value = dict
        } else {
            value = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case nil:
            try container.encodeNil()
        // NSNumber must be checked BEFORE Bool/Int/Double: JSONSerialization
        // returns NSNumber for all numeric/bool values, and `as Bool` matches
        // every NSNumber (Bool(1) == true), so unordered casting would coerce
        // every integer to a Bool. Use objCType to disambiguate.
        case let n as NSNumber:
            let t = String(cString: n.objCType)
            if t == "c" || t == "B" {
                try container.encode(n.boolValue)
            } else if t == "f" || t == "d" {
                try container.encode(n.doubleValue)
            } else {
                try container.encode(n.intValue)
            }
        case let b as Bool:
            try container.encode(b)
        case let i as Int:
            try container.encode(i)
        case let d as Double:
            try container.encode(d)
        case let s as String:
            try container.encode(s)
        case let arr as [AnyCodable]:
            try container.encode(arr)
        case let dict as [String: AnyCodable]:
            try container.encode(dict)
        // Plain Swift collections (e.g. produced by JSONSerialization.jsonObject
        // or constructed by callers without wrapping leaves in AnyCodable). Wrap
        // each element/value in AnyCodable so they re-enter this switch.
        case let arr as [Any]:
            try container.encode(arr.map { AnyCodable($0) })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodable($0) })
        default:
            try container.encodeNil()
        }
    }

    /// Return the underlying value as a dictionary of AnyCodable, if it is one.
    /// Handles both [String: AnyCodable] (from Codable decoding) and
    /// [String: Any] (from JSONSerialization) transparently.
    var dictionaryValue: [String: AnyCodable]? {
        if let d = value as? [String: AnyCodable] { return d }
        if let d = value as? [String: Any] {
            return d.mapValues { AnyCodable($0) }
        }
        return nil
    }

    /// Return the underlying value as a String, if it is one.
    var stringValue: String? { value as? String }

    /// Return the underlying value as an Int, if it is one.
    var intValue: Int? { value as? Int }

    /// Return the underlying value as a Bool, if it is one.
    /// NSNumber (from JSON) coerces to Bool; plain Bool works too.
    var boolValue: Bool? {
        if let b = value as? Bool { return b }
        // NSNumber from JSONSerialization: compare against objcType
        if let n = value as? NSNumber {
            // Check objcType to distinguish Bool from Int
            let type = String(cString: n.objCType)
            if type == "c" || type == "B" { return n.boolValue }
        }
        return nil
    }

    /// Return the count of elements if the underlying value is an array.
    /// Used by ChatViewModel for tool-chip summaries (e.g., "N steps", "N edits").
    var arrayCount: Int? {
        if let arr = value as? [AnyCodable] { return arr.count }
        if let arr = value as? [Any]        { return arr.count }
        return nil
    }
}

// Convenience literal constructors
extension AnyCodable: ExpressibleByNilLiteral  { init(nilLiteral:  ())    { value = nil  } }
extension AnyCodable: ExpressibleByBooleanLiteral { init(booleanLiteral v: Bool)   { value = v } }
extension AnyCodable: ExpressibleByIntegerLiteral { init(integerLiteral v: Int)    { value = v } }
extension AnyCodable: ExpressibleByFloatLiteral   { init(floatLiteral v: Double)   { value = v } }
extension AnyCodable: ExpressibleByStringLiteral  { init(stringLiteral v: String)  { value = v } }

extension AnyCodable {
    /// Convert to a JSON-compatible `Any` (NSNull / Bool / Int / Double /
    /// String / Array / Dictionary) that `JSONSerialization` can serialise.
    ///
    /// IMPORTANT: NSNumber must be inspected by `objCType` BEFORE Bool/Int/Double.
    /// JSONSerialization.jsonObject(_:) wraps every numeric / boolean as
    /// NSNumber. The cast `nsNumber as Bool` succeeds for *every* NSNumber
    /// (because NSNumber bridges to Bool), so an unordered switch would
    /// turn `{"soul_version": 1}` into `{"soul_version": true}` and break
    /// every typed response that contains an integer field (initialize,
    /// get_status, list_soul_versions, …). The same disambiguation lives
    /// in `encode(to:)`; keep them in sync.
    var jsonCompatible: Any {
        switch value {
        case nil:
            return NSNull()
        case let n as NSNumber:
            let t = String(cString: n.objCType)
            if t == "c" || t == "B" {
                return n.boolValue
            } else if t == "f" || t == "d" {
                return n.doubleValue
            } else {
                return n.intValue
            }
        case let b as Bool:
            return b
        case let i as Int:
            return i
        case let d as Double:
            return d
        case let s as String:
            return s
        case let arr as [AnyCodable]:
            return arr.map { $0.jsonCompatible }
        case let dict as [String: AnyCodable]:
            return dict.mapValues { $0.jsonCompatible }
        // Handle nested plain Swift types that came in via AnyCodable(any)
        case let arr as [Any]:
            return arr.map { AnyCodable($0).jsonCompatible }
        case let dict as [String: Any]:
            return dict.mapValues { AnyCodable($0).jsonCompatible }
        default:
            return NSNull()
        }
    }
}

// MARK: - Typed param/result structs (Python-exposed, Swift calls these)

struct PingParams: Codable, Sendable {}
struct PingResult: Codable, Sendable { let pong: Bool }

struct InitializeParams: Codable, Sendable {
    let workdir: String
    let config: [String: AnyCodable]?
    let capabilities: [String]?
}
struct InitializeResult: Codable, Sendable {
    let version: String
    let capabilities: [String]
    let soul_version: Int
}

struct ShutdownParams: Codable, Sendable { let reason: String? }
struct ShutdownResult: Codable, Sendable {}

struct HandleUserMessageParams: Codable, Sendable {
    let text: String
    let attachments: [AnyCodable]?
    /// Optional explicit conversation override. Nil = current-active-thread behaviour.
    var conversation_id: String?

    init(text: String, attachments: [AnyCodable]? = nil, conversation_id: String? = nil) {
        self.text = text
        self.attachments = attachments
        self.conversation_id = conversation_id
    }
}
struct HandleUserMessageResult: Codable, Sendable { let request_id: String }

struct InterruptParams: Codable, Sendable { let request_id: String }
struct InterruptResult: Codable, Sendable {}

struct RunHeartbeatTickParams: Codable, Sendable { let timestamp: String }
struct RunHeartbeatTickResult: Codable, Sendable {}

struct IngestEventParams: Codable, Sendable {
    let type: String
    let payload: [String: AnyCodable]?
}
struct IngestEventResult: Codable, Sendable {}

struct ReloadSoulParams: Codable, Sendable {}
struct ReloadSoulResult: Codable, Sendable { let soul_version: Int }

// MARK: - Soul rollback and version-list RPC

/// `rollback_soul`: restore a history version as a new forward commit.
/// Non-destructive: rollback creates version N+1, not an in-place overwrite.
/// Python brain owns the handler; Swift calls this from the rollback UI.
struct RollbackSoulParams: Codable, Sendable {
    /// The history version number to restore (e.g. 3 → workdir/soul.history/v3.md).
    let version: Int
}
struct RollbackSoulResult: Codable, Sendable {
    /// The NEW version number after the non-destructive restore.
    let soul_version: Int
    let ok: Bool
}

/// `list_soul_versions`: enumerate available history entries for the rollback UI.
/// Python brain reads soul.history/ and returns metadata for each version file.
struct ListSoulVersionsParams: Codable, Sendable {}

/// One entry in the version history list.
struct SoulVersionEntry: Codable, Sendable {
    /// Version number (matches the v<N>.md filename number).
    let version: Int
    /// ISO-8601 timestamp from the `last_edited` frontmatter field.
    let timestamp: String
    /// "user" or "agent", from the `last_editor` frontmatter field.
    let last_editor: String
    /// Optional one-line summary (the `reason` from the soul.edit that produced
    /// this version, if available; nil for user-edited versions).
    let summary: String?
}

struct ListSoulVersionsResult: Codable, Sendable {
    /// Ordered newest-first (highest version number first).
    let versions: [SoulVersionEntry]
}

// MARK: - get_soul_version and clear_soul_history RPCs

/// `get_soul_version`: fetch the raw text of a specific history version.
/// Python handler reads `workdir/soul.history/v<version>.md` and returns its content.
/// Used by the diff preview in the rollback UI to compare a historical version
/// against the current soul.md.
///
/// If the Python handler is absent, callers should catch RPCError.methodNotFound
/// (-32601) and degrade gracefully (show no diff, show rollback warning unconditionally).
struct GetSoulVersionParams: Codable, Sendable {
    /// The version number to retrieve (matches v<N>.md filename).
    let version: Int
}
struct GetSoulVersionResult: Codable, Sendable {
    /// The raw text content of the historical soul.md version.
    let content: String
    /// The version number, echoed back for validation.
    let version: Int
}

/// `clear_soul_history`: delete all `workdir/soul.history/v*.md` files.
/// The current live `soul.md` is NOT deleted. History files only.
struct ClearSoulHistoryParams: Codable, Sendable {}
struct ClearSoulHistoryResult: Codable, Sendable {
    /// Number of history files deleted.
    let deleted_count: Int
    let ok: Bool
}

struct GetStatusParams: Codable, Sendable {}
struct GetStatusResult: Codable, Sendable {
    let state: String
    let pending_tasks: Int
    let last_error: String?
    /// Whether the Python side has accepted credentials via set_credentials.
    let bedrock_configured: Bool
}

struct SetCredentialsParams: Codable, Sendable {
    // NOTE: never log fields of this struct.
    let bedrock: [String: AnyCodable]
}
struct SetCredentialsResult: Codable, Sendable { let ok: Bool }

// MARK: - Notification params (Python → Swift)

struct StreamTokenParams: Codable, Sendable    { let request_id: String; let delta: String }
struct StreamToolCallParams: Codable, Sendable {
    let request_id: String; let tool: String; let args: [String: AnyCodable]
}
struct StreamToolResultParams: Codable, Sendable {
    let request_id: String; let tool: String; let result_summary: String
}
struct StreamThinkingParams: Codable, Sendable { let request_id: String; let text: String }
struct StreamDoneParams: Codable, Sendable     { let request_id: String; let final_text: String }

/// Notification payload for ``stream.artifact``.
///
/// The Python brain emits this when the agent generates a renderable artifact.
/// Swift renders ``html`` in a sandboxed WKWebView per the contract in
/// ``ArtifactCard.swift``.
///
/// - ``request_id``: correlates to the active ``handle_user_message`` request_id.
/// - ``artifact_id``: server-generated UUIDv4; Swift validates format.
///   Re-sent with the same id on revision; Swift replaces in place.
/// - ``schema_version``: must be 1; any other value causes a drop.
/// - ``mime``: must be ``"text/html"`` in v1; any other value causes a drop.
/// - ``title``: display title; trimmed to 80 characters by Swift.
/// - ``icon``: optional SF Symbol name; nil defaults to ``"doc.richtext"``;
///   invalid name falls back to ``"square.dashed"``.
/// - ``html``: full HTML document; Swift injects CSP into ``<head>`` before load.
///   Hard limit: 256 KB raw bytes. Larger payloads are dropped.
///
/// v1 scope: no inputs field, no outputs field, no host bridge protocol.
/// Interactivity is local-DOM-only.
struct StreamArtifactParams: Codable, Sendable, Equatable {
    let request_id:     String
    let artifact_id:    String
    let schema_version: Int
    let mime:           String
    let title:          String
    let icon:           String?
    let html:           String
}

struct LogParams: Codable, Sendable            {
    let level: String; let message: String; let context: [String: AnyCodable]?
}
struct SoulChangedParams: Codable, Sendable    { let version: Int; let summary: String }

/// Notification payload for `soul.audit` (Python → Swift).
/// Emitted on every soul.edit / soul.rollback attempt, committed and rejected.
///
/// Fields:
///   tool           - "soul.edit" | "soul.rollback"
///   section        - the soul section targeted
///   operation      - the specific operation within the section
///   outcome        - "success" | "blocked"
///   reason         - why the operation was blocked (nil for success)
///   old_version    - soul version before the operation
///   new_version    - soul version after the operation (same as old on blocked)
///   user_confirmed - true if the user explicitly approved the edit
///   turn_id        - the agent turn that triggered this audit event (nil for
///                    heartbeat-sourced edits or payloads without the field).
///                    Used to correlate soul.audit events.db rows with the
///                    Activity Log by turn_id.
struct SoulAuditParams: Codable, Sendable {
    let tool: String
    let section: String
    let operation: String
    let outcome: String
    let reason: String?
    let old_version: Int
    let new_version: Int
    let user_confirmed: Bool
    /// Optional: absent in heartbeat-triggered events and older payloads.
    let turn_id: String?
}

// MARK: - Notification params (Swift → Python)

struct EventAppFocusedParams: Codable, Sendable  { let bundle_id: String; let app_name: String }
struct EventUserIdleParams: Codable, Sendable     { let idle_for_ms: Int }
struct EventPermissionGrantedParams: Codable, Sendable { let permission: String }
struct EventWorkdirChangedParams: Codable, Sendable {
    let path: String; let kind: String
}

// MARK: - Settings RPC types
// Graceful-degrade path for each: catch RPCError -32601 (methodNotFound) and
// treat as "unavailable", showing a degraded but functional UI.

// MARK: set_model_config
// Pushes the user-selected model IDs to the brain.

struct SetModelConfigParams: Codable, Sendable {
    /// Bedrock model ID for the main agent, e.g. "us.anthropic.claude-sonnet-4-6-20260101-v1:0"
    let main_model_id: String
    /// Bedrock model ID for reflection/summarization, e.g. "us.anthropic.claude-haiku-4-5-..."
    let reflection_model_id: String
    /// Bedrock model ID for embeddings, e.g. "amazon.titan-embed-text-v2:0"
    let embeddings_model_id: String
    /// AWS region for Bedrock calls (mirrors the credential region but configurable separately).
    let region: String
}

struct SetModelConfigResult: Codable, Sendable {
    let ok: Bool
    /// Optional error message if the brain rejected the model IDs (e.g. not available in region).
    let error: String?
}

// MARK: verify_model_availability
// Asks the brain to call Bedrock ListFoundationModels or a lightweight test invocation.

struct VerifyModelAvailabilityParams: Codable, Sendable {
    /// The model ID to verify, e.g. "us.anthropic.claude-sonnet-4-6-20260101-v1:0"
    let model_id: String
    /// Region to check against.
    let region: String
}

struct VerifyModelAvailabilityResult: Codable, Sendable {
    let available: Bool
    /// Optional human-readable error from the brain, present only when the
    /// model is unavailable. Swift composes a display string locally from
    /// `available` + `error` so the JSON wire format matches the Python schema.
    let error: String?

    /// Convenience for the UI; never nil.
    var displayStatus: String {
        if available {
            return "Available in this region."
        }
        if let err = error, !err.isEmpty {
            return err
        }
        return "Not available in this region."
    }
}

// MARK: get_spend_status
// Returns current month-to-date spend and cap configuration.

struct GetSpendStatusParams: Codable, Sendable {}

struct GetSpendStatusResult: Codable, Sendable {
    /// Current month-to-date estimated spend in USD.
    let month_to_date_usd: Double
    /// Configured monthly cap in USD.
    let monthly_cap_usd: Double
    /// Percentage used (0-100+; may exceed 100 if over cap).
    let percent_used: Double
    /// True if spend is >= 110% of cap (hard-stop active).
    let hard_stop_active: Bool
    /// ISO-8601 timestamp of the last spend reset (start of billing cycle).
    let cycle_start: String
}

// MARK: set_spend_cap
// Persists the user-configured monthly cap to the brain's config.

struct SetSpendCapParams: Codable, Sendable {
    /// New monthly cap in USD.
    let monthly_cap_usd: Double
}

struct SetSpendCapResult: Codable, Sendable {
    let ok: Bool
}

// MARK: reset_spend_counter
// Clears the month-to-date counter (for testing or manual billing cycle reset).

struct ResetSpendCounterParams: Codable, Sendable {}
struct ResetSpendCounterResult: Codable, Sendable {
    let ok: Bool
    /// New month-to-date USD after reset (should be 0.0).
    let month_to_date_usd: Double
}

// MARK: set_crash_reporting_consent
// Persists crash reporting opt-in state to settings.json.

struct SetCrashReportingConsentParams: Codable, Sendable {
    /// Whether to send Swift-side (EchoApp) crash reports.
    let swift_enabled: Bool
    /// Whether to send Python-side (echo-brain) crash reports.
    let python_enabled: Bool
}

struct SetCrashReportingConsentResult: Codable, Sendable {
    let ok: Bool
}

// MARK: set_log_level
// Pushes the selected log level to the brain (affects Python ECHO_LOG_LEVEL env).

struct SetLogLevelParams: Codable, Sendable {
    /// One of: "debug", "info", "warning", "error"
    let level: String
}

struct SetLogLevelResult: Codable, Sendable {
    let ok: Bool
}

// MARK: - Conversation persistence RPCs

// new_conversation: hard-reset; create a fresh conversation thread.
struct NewConversationParams: Codable, Sendable {}
struct NewConversationResult: Codable, Sendable {
    let conversation_id: String
}

// list_conversations: paginated list of conversations, newest-first.
struct ListConversationsParams: Codable, Sendable {
    var limit: Int
    var offset: Int
    init(limit: Int = 20, offset: Int = 0) {
        self.limit = limit
        self.offset = offset
    }
}

/// One row returned by list_conversations.
/// title is derived from: summary (first 60 chars) > first user message > "New conversation".
struct ConversationSummary: Codable, Sendable, Identifiable, Equatable {
    let id: String
    /// ISO-8601 UTC string; use a JSONDecoder with `.iso8601` dateDecodingStrategy.
    let started_at: String
    /// ISO-8601 UTC string.
    let last_active_at: String
    let title: String
}

struct ListConversationsResult: Codable, Sendable {
    let conversations: [ConversationSummary]
}

// load_conversation: load all turns for a thread (capped at 500).
struct LoadConversationParams: Codable, Sendable {
    let conversation_id: String
}

/// One turn row returned by load_conversation.
/// Note: Not Equatable because metadata is AnyCodable (wraps Any?).
struct TurnSummary: Codable, Sendable, Identifiable {
    let id: String
    /// "user" | "assistant" | "tool"
    let role: String
    let content: String
    /// ISO-8601 UTC string.
    let ts: String
    let metadata: AnyCodable?
}

struct LoadConversationResult: Codable, Sendable {
    let turns: [TurnSummary]
    /// True when the conversation has more than 500 turns; only the most-recent
    /// 500 are returned. Callers should surface a "showing last 500 messages"
    /// banner in the UI. Reloaded conversations do not re-render artifacts.
    let truncated: Bool
}

// MARK: - ui.ask_user RPC types

/// Parameters for the ``ui.ask_user`` RPC method.
///
/// The Python brain calls ``ui.ask_user`` when the agent needs a direct
/// answer from the user before it can continue reasoning. The Swift UI
/// displays a slide-up panel and the brain's turn-budget clock is
/// paused until the user responds (no timeout, no Esc-cancel).
///
/// Field contract (mirrors ``UIAskUserParams`` in ``brain/echo_brain/rpc/schema.py``):
///
/// - ``prompt``:      The question to display; plain text; max 2000 characters.
/// - ``kind``:        ``"text"`` | ``"multiline"`` | ``"choice"``
/// - ``choices``:     Non-nil iff ``kind == "choice"``; 2-6 entries each up to 120 chars.
/// - ``placeholder``: Optional hint text for text/multiline kinds; up to 120 chars.
/// - ``default``:     Optional pre-filled value. For choice kind, must be one of
///                    the entries in ``choices``.
///
/// Validation: Swift validates field shapes and rejects with -32602 if malformed
/// (e.g. ``kind == "choice"`` but no ``choices``; ``choices`` count outside 2..6;
/// duplicate choices; ``default`` not in choices).
struct UIAskUserParams: Codable, Sendable {
    let prompt: String
    let kind: String            // "text" | "multiline" | "choice"
    let choices: [String]?
    let placeholder: String?
    let `default`: String?

    // MARK: - Validation

    enum ValidationError: Error {
        case promptTooLong(Int)
        case invalidKind(String)
        case choicesRequiredForChoice
        case choicesForbiddenForKind(String)
        case choicesCountOutOfRange(Int)
        case choiceEntryTooLong(String)
        case choicesDuplicates
        case defaultNotInChoices(String)
        case defaultTooLong(Int)
    }

    /// Validate all field constraints.  Returns an error if any constraint is
    /// violated; call this in the RPC handler before proceeding.
    ///
    /// Error code mapping: all validation failures → -32602 ``invalidParams``.
    func validate() throws {
        // prompt length
        guard prompt.count <= 2000 else {
            throw ValidationError.promptTooLong(prompt.count)
        }
        // kind membership
        guard ["text", "multiline", "choice"].contains(kind) else {
            throw ValidationError.invalidKind(kind)
        }
        if kind == "choice" {
            guard let ch = choices else {
                throw ValidationError.choicesRequiredForChoice
            }
            guard ch.count >= 2 && ch.count <= 6 else {
                throw ValidationError.choicesCountOutOfRange(ch.count)
            }
            for entry in ch where entry.count > 120 {
                throw ValidationError.choiceEntryTooLong(entry)
            }
            guard Set(ch).count == ch.count else {
                throw ValidationError.choicesDuplicates
            }
            if let d = `default` {
                guard ch.contains(d) else {
                    throw ValidationError.defaultNotInChoices(d)
                }
            }
        } else {
            if choices != nil {
                throw ValidationError.choicesForbiddenForKind(kind)
            }
            if let d = `default`, d.count > 2000 {
                throw ValidationError.defaultTooLong(d.count)
            }
        }
    }
}

/// Result returned from the ``ui.ask_user`` RPC.
///
/// - ``value``:     The user's answer. For ``"choice"`` kind, the chosen string
///                  from ``choices``. For ``"text"``/``"multiline"``, the typed string.
/// - ``cancelled``: Reserved for future use; always ``false`` in v1 (no
///                  cancel/timeout). The brain must not act on this field in v1.
struct UIAskUserResult: Codable, Sendable {
    let value: String
    let cancelled: Bool
}
