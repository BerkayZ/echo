/// UI/ChatWindow/ChatViewModel.swift
/// Observable view model for the chat window.
///
/// Owns all chat state: message array, active request_id, banner messages.
/// Subscribes to RPC notifications: stream.token, stream.tool_call,
/// stream.tool_result, stream.thinking, stream.done.
/// Dispatches handle_user_message and interrupt via RPCClient.
///
/// Token coalescing: incoming stream.token notifications are batched and
/// flushed to the view at 60 Hz max via a timer. This prevents SwiftUI
/// re-renders at the raw token rate under fast token streams.
///
/// Coalescer rate: at 60 Hz (1/60 ≈ 16.7ms interval) a 1 kHz token stream
/// produces at most 60 SwiftUI re-evals/second instead of 1000. Each timer
/// tick merges all queued deltas into one messages[idx] assignment.
/// See MarkdownStreamingPerfTests.testCoalescerSuppress1kHzStorm() for the
/// documented measurement.
///
/// Recoverable error flow:
///   When a turn fails with a retriable error (timeout, brain unhealthy,
///   Bedrock unreachable, spend-cap exceeded), the empty assistant placeholder
///   is removed and a `.recoverableError` message is appended in its place.
///   The user sees an inline "Retry" button that calls `retryLastTurn()`,
///   which re-invokes `send()` with the last user text.
///   Non-retriable errors (validation failures, blocked patterns, etc.) continue
///   to use `ChatMessage.system(isError: true)` rows.
///
/// Tool result sanitization: result_summary in stream.tool_result is passed through
/// TextSanitizer.sanitizeForDisplay before being stored in ChatMessage.
/// The raw RPC payload is never mutated.
///
/// Conversation persistence:
///   Three RPCs handle conversation management: new_conversation, list_conversations,
///   load_conversation. The view model owns the sidebar conversation list, the active
///   conversation id, and the loading/switching spinners. All sends include the active
///   conversation_id so the brain routes tokens to the correct thread. The
///   sidebar list refreshes after every handleDone so titles and ordering stay
///   current. Reloaded conversations show text only, no ArtifactCard re-renders
///   (ephemerality is preserved).

import Foundation
import SwiftUI

// MARK: - ChatMessage

/// Discriminated union of all message variants in the chat transcript.
enum ChatMessage: Identifiable, Sendable {
    case user(id: UUID = UUID(), text: String)
    case assistant(id: UUID = UUID(), text: String, isStreaming: Bool)
    case toolCall(id: UUID = UUID(), tool: String, argsSummary: String)
    /// `outcome` distinguishes normal / blocked / cancelled for coloured chip rendering.
    case toolResult(id: UUID = UUID(), tool: String, summary: String, outcome: ToolResultOutcome)
    case system(id: UUID = UUID(), text: String, isError: Bool)
    /// An artifact card rendered in a sandboxed WKWebView.
    /// - `id`:          Row UUID (for SwiftUI ForEach identity).
    /// - `requestID`:   The turn's `handle_user_message` request_id.
    /// - `artifactID`:  Server UUIDv4 for revision semantics.
    /// - `params`:      Full decoded notification params.
    case artifact(id: UUID = UUID(), requestID: String, artifactID: String, params: StreamArtifactParams)

    /// A retriable error row displayed in place of a stuck/empty assistant
    /// placeholder when the turn fails with a classified recoverable error.
    ///
    /// - `id`:          Row UUID for SwiftUI identity.
    /// - `text`:        Detail text (may duplicate errorKind.shortDescription;
    ///                  this is the full message from the brain, if any).
    /// - `errorKind`:   The classified error type (drives icon + label).
    /// - `retryPrompt`: The last user text to replay on Retry, or nil if
    ///                  no user turn precedes the error (should be rare).
    ///
    /// Added by `handleShowInChat` or `send()` when classification succeeds.
    /// Non-retriable errors continue to use `.system(isError: true)`.
    case recoverableError(id: UUID = UUID(), text: String, errorKind: ErrorKind, retryPrompt: String?)

    enum ToolResultOutcome: Sendable, Equatable {
        case success
        case error
        case blocked(reason: String?)
        case cancelled
    }

    var id: UUID {
        switch self {
        case .user(let id, _):                      return id
        case .assistant(let id, _, _):              return id
        case .toolCall(let id, _, _):               return id
        case .toolResult(let id, _, _, _):          return id
        case .system(let id, _, _):                 return id
        case .artifact(let id, _, _, _):            return id
        case .recoverableError(let id, _, _, _):    return id
        }
    }

    /// True when this is a streaming assistant message still receiving tokens.
    var isStreamingAssistant: Bool {
        if case .assistant(_, _, let streaming) = self { return streaming }
        return false
    }

    /// Return the text content, if any, for accessibility.
    var accessibilityText: String {
        switch self {
        case .user(_, let text):
            return "You: \(text)"
        case .assistant(_, let text, _):
            return "Echo: \(text)"
        case .toolCall(_, let tool, let args):
            return "Tool call: \(tool) with \(args)"
        case .toolResult(_, let tool, let s, let outcome):
            switch outcome {
            case .success, .error:
                return "Tool result from \(tool): \(s)"
            case .blocked(let reason):
                return "Blocked \(tool): \(reason ?? "permission denied")"
            case .cancelled:
                return "Cancelled \(tool)"
            }
        case .system(_, let text, let err):
            return err ? "Error: \(text)" : "System: \(text)"
        case .artifact(_, _, _, let params):
            return "Artifact: \(params.title)"
        case .recoverableError(_, let text, let kind, _):
            return "Error: \(kind.shortDescription). \(text)"
        }
    }
}

// MARK: - ChatViewModel

@MainActor
final class ChatViewModel: ObservableObject {

    // MARK: - Published state

    @Published var messages: [ChatMessage] = []

    /// Render-time grouped rows produced by `computeRenderRows()`.
    /// Updated whenever `messages` changes. `MessageListView` iterates this
    /// instead of `messages` directly so consecutive tool runs collapse into
    /// a single `ToolGroupPill`.
    @Published var renderRows: [ChatRowItem] = []

    /// Per-pill expand/collapse state keyed by the `toolGroup` stable id.
    /// Persists across re-renders; reset on conversation reset.
    @Published var pillStates: [UUID: ToolGroupPillState] = [:]

    @Published var isSubmitting: Bool = false
    @Published var inputText: String = ""
    @Published var bannerMessage: String? = nil
    @Published var bannerIsError: Bool = false

    /// Total character count of the currently-streaming assistant message.
    /// Incremented on every coalescer flush (~60 Hz while streaming).
    /// MessageListView observes this to drive auto-scroll while the AI is
    /// streaming tokens into an EXISTING message row (i.e. renderRows.count
    /// does not change during mid-message streaming, so a second trigger is
    /// needed).  Resets to 0 when streaming finalises or the conversation resets.
    @Published var streamingTextLength: Int = 0

    // MARK: - Conversation management

    /// The active conversation id. nil until set by newConversation / loadConversation /
    /// loadInitialConversations. The brain uses this to route tokens to the right thread.
    @Published var activeConversationID: String? = nil

    /// Sidebar conversation list (most-recent first). Empty until first load.
    @Published var conversations: [ConversationSummary] = []

    /// True while the initial conversation list is loading. Drives sidebar shimmer placeholders.
    @Published var isLoadingConversations: Bool = false

    /// True while a load-conversation operation is in progress. Drives main-area shimmer.
    @Published var isSwitchingConversation: Bool = false

    // MARK: - Private state

    /// The request_id of the current active turn, nil when idle.
    var activeRequestID: String? = nil

    /// Pending token delta accumulation for the current streaming message.
    /// Flushed to the messages array by the coalescing timer.
    var pendingTokens: String = ""

    /// The index into `messages` of the current streaming assistant message.
    var streamingMessageIndex: Int? = nil

    /// Coalescing timer: flushes pendingTokens to the messages array at 60Hz.
    private var coalesceTimer: Timer? = nil

    // MARK: Artifact lifecycle state

    /// Active-turns buffer: tracks request_ids that are eligible to receive
    /// stream.artifact notifications. A request_id is added when a turn starts
    /// (handle_user_message succeeds) and removed:
    ///   (a) 5 seconds after stream.done is received for that turn, or
    ///   (b) when a new turn starts (serialised turns), or
    ///   (c) when the conversation is reset.
    ///
    /// Eviction rule: option (a) is implemented. Revisions of prior-turn artifacts
    /// are not supported once the next turn starts. When a new turn begins, all
    /// previous request_ids are removed from the buffer immediately. A stream.artifact
    /// arriving for an evicted id is logged at warning and dropped with no system
    /// row (brain-side timing issue, not a user-facing error).
    /// Rationale: the brain cannot send a revision for turn T while turn T+1 is
    /// active without violating the serialised-turns contract. Simpler and
    /// safer than a per-(request_id, artifact_id) index.
    var activeRequestIDs: Set<String> = []

    /// Timer tasks for the 5-second post-done late-arrival windows, keyed by request_id.
    private var lateArrivalTimers: [String: Task<Void, Never>] = [:]

    /// Injected RPC client.
    private let rpcClient: RPCClient

    private let log = EchoLogger.brain

    // MARK: - Init

    init(rpcClient: RPCClient) {
        self.rpcClient = rpcClient
    }

    // MARK: - RPC notification registration

    /// Register all stream.* notification handlers on the RPCClient.
    /// Must be called ONCE at startup, after the RPC channel is live.
    /// See AppDelegate startup-order comment.
    func registerNotificationHandlers() async {
        await rpcClient.onNotification("stream.token")    { [weak self] params in await self?.handleToken(params) }
        await rpcClient.onNotification("stream.tool_call"){ [weak self] params in await self?.handleToolCall(params) }
        await rpcClient.onNotification("stream.tool_result") { [weak self] params in await self?.handleToolResult(params) }
        await rpcClient.onNotification("stream.thinking") { [weak self] params in await self?.handleThinking(params) }
        await rpcClient.onNotification("stream.done")     { [weak self] params in await self?.handleDone(params) }
        // Artifact notification from the brain. Validated, then
        // inserted into the chat transcript per the split rule.
        await rpcClient.onNotification("stream.artifact") { [weak self] params in await self?.handleArtifact(params) }
        // ui.show_in_chat carries system messages from the brain: Bedrock
        // errors, timeouts, spend-cap cancellations, etc. Without this
        // handler the brain's error notifications are silently dropped and
        // the chat just shows a brief typing indicator before disappearing.
        await rpcClient.onNotification("ui.show_in_chat") { [weak self] params in await self?.handleShowInChat(params) }
        log.info("ChatViewModel: registered stream.* notification handlers")
    }

    // MARK: - Submit

    /// Send a user message. Appends a .user message, calls handle_user_message,
    /// stores request_id, and sets isSubmitting = true.
    ///
    /// If the RPC call itself (the synchronous part) returns an error (e.g.,
    /// brain not initialized), classifies it:
    ///   - Retriable errors (timeout, brain-unhealthy, connection-closed)
    ///     → append `.recoverableError` row with Retry button.
    ///   - Non-retriable errors → append `.system(isError: true)` + banner.
    ///
    /// Streaming errors arrive later as stream.done with empty final_text and
    /// a preceding ui.show_in_chat system message from the brain.
    func send() {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSubmitting else { return }

        inputText = ""
        bannerMessage = nil

        // Append user message
        let userMsg = ChatMessage.user(text: text)
        messages.append(userMsg)

        // Append a pending assistant message with thinking indicator
        let assistantID = UUID()
        let assistantMsg = ChatMessage.assistant(id: assistantID, text: "", isStreaming: true)
        messages.append(assistantMsg)
        streamingMessageIndex = messages.count - 1

        computeRenderRows()

        isSubmitting = true
        startCoalesceTimer()

        Task {
            do {
                // Include the active conversation_id so the brain routes to the correct thread.
                let params = HandleUserMessageParams(
                    text: text,
                    attachments: nil,
                    conversation_id: activeConversationID
                )
                let result: HandleUserMessageResult = try await rpcClient.call(
                    "handle_user_message", params: params)
                activeRequestID = result.request_id
                // New turn: evict all previous request_ids from the active
                // buffer immediately (see activeRequestIDs doc comment).
                lateArrivalTimers.values.forEach { $0.cancel() }
                lateArrivalTimers.removeAll()
                activeRequestIDs.removeAll()
                activeRequestIDs.insert(result.request_id)
            } catch {
                // Synchronous RPC error (brain unhealthy, invalid params, etc.)
                finalizeStreaming()
                // Remove the empty assistant placeholder
                if let idx = streamingMessageIndex {
                    messages.remove(at: idx)
                    streamingMessageIndex = nil
                }
                // Classify the error: retriable → recoverableError row; else → system row + banner.
                if let kind = ErrorKind.classify(error) {
                    let errMsg = extractErrorMessage(error)
                    let prompt = lastUserText()
                    messages.append(ChatMessage.recoverableError(
                        text: errMsg,
                        errorKind: kind,
                        retryPrompt: prompt
                    ))
                } else {
                    let errMsg = extractErrorMessage(error)
                    messages.append(ChatMessage.system(text: errMsg, isError: true))
                    setBanner(errMsg, isError: true)
                }
                computeRenderRows()
            }
        }
    }

    // MARK: - Retry

    /// Re-invoke the last user turn.
    ///
    /// Finds the most recent `.user` message in the messages array, sets
    /// `inputText` to that text, removes any trailing `.recoverableError` row
    /// so the UI starts fresh, and calls `send()`.
    ///
    /// If no user message is found, this is a no-op (should not happen in
    /// normal operation (the Retry button is only shown when a user message
    /// preceded the error).
    func retryLastTurn() {
        guard !isSubmitting else { return }
        // Find the last user text.
        guard let prompt = lastUserText() else { return }
        // Remove the trailing recoverableError row if present, so send() produces
        // a clean new assistant placeholder after the user message.
        if let lastIdx = messages.indices.last,
           case .recoverableError = messages[lastIdx] {
            messages.remove(at: lastIdx)
        }
        inputText = prompt
        send()
    }

    // MARK: - Render-row computation

    /// Recompute `renderRows` from the current `messages`.
    /// Called after every mutation that could affect the grouped layout:
    ///   - message appended / replaced / removed
    ///   - streaming flush (tokens accumulate but don't change the grouping
    ///     structure; flush is cheap to call redundantly)
    ///
    /// Pure O(n) over messages; SwiftUI only re-renders rows whose identity changed.
    ///
    /// NOTE: `pillStates` is NOT seeded here. Seeding happens in `handleToolCall`
    /// immediately when a new toolCall message is created, using its stable UUID.
    /// This ensures `pillStates` writes and `renderRows` writes are separate
    /// @Published events and that user-toggled expand/collapse state is never
    /// overwritten by a concurrent recompute.
    func computeRenderRows() {
        renderRows = groupedMessages(messages)
    }

    // MARK: - Interrupt (Stop)

    func stopStreaming() {
        guard let reqID = activeRequestID else { return }
        Task {
            do {
                let _: InterruptResult = try await rpcClient.call(
                    "interrupt", params: InterruptParams(request_id: reqID))
            } catch {
                log.warning("ChatViewModel: interrupt RPC failed: \(error)")
            }
        }
    }

    // MARK: - Conversation management

    /// Refresh the sidebar conversation list. Called on app launch and after every
    /// newConversation() and after every stream.done (to update titles/ordering).
    func refreshConversations() async {
        do {
            let result: ListConversationsResult = try await rpcClient.call(
                "list_conversations", params: ListConversationsParams(limit: 50, offset: 0))
            await MainActor.run {
                self.conversations = result.conversations
            }
        } catch {
            // Non-fatal: log at debug and leave the sidebar as-is.
            log.debug("ChatViewModel: refreshConversations failed: \(error.localizedDescription)")
        }
    }

    /// Create a new empty conversation thread. Clears the message list, sets the new
    /// active conversation id, and refreshes the sidebar list.
    /// Called by the "New Chat" button in the sidebar.
    func newConversation() {
        Task {
            do {
                let result: NewConversationResult = try await rpcClient.call(
                    "new_conversation", params: NewConversationParams())
                await MainActor.run {
                    // Cancel any in-flight stream before resetting state.
                    if let reqID = self.activeRequestID {
                        _ = reqID // stopStreaming is synchronous-safe; call it here.
                    }
                    self.messages = []
                    self.renderRows = []
                    self.pillStates = [:]
                    self.streamingMessageIndex = nil
                    self.pendingTokens = ""
                    self.streamingTextLength = 0
                    self.activeRequestID = nil
                    self.activeConversationID = result.conversation_id
                    self.bannerMessage = nil
                    self.isSubmitting = false
                }
                await refreshConversations()
            } catch {
                await MainActor.run {
                    self.setBanner(
                        "Could not start a new conversation: \(error.localizedDescription)",
                        isError: true
                    )
                }
            }
        }
    }

    /// Switch to a different conversation by loading its turn history.
    /// If the requested id is already active this is a no-op.
    /// Cancels any in-flight stream before switching so state is consistent.
    /// Reloaded turns do not re-render ArtifactCard; tool turns render as
    /// orphan ToolResultChip rows (plain text only, ephemerality is preserved).
    func loadConversation(id: String) {
        guard id != activeConversationID else { return }

        // Cancel any in-flight stream before switching.
        if isSubmitting {
            stopStreaming()
        }
        // inputText is preserved intentionally. The user may want to send the
        // same message in the newly-loaded thread.

        Task {
            await MainActor.run { self.isSwitchingConversation = true }
            defer { Task { @MainActor in self.isSwitchingConversation = false } }
            do {
                let result: LoadConversationResult = try await rpcClient.call(
                    "load_conversation",
                    params: LoadConversationParams(conversation_id: id))
                let rebuilt = rebuildMessages(from: result.turns, truncated: result.truncated)
                await MainActor.run {
                    self.messages = rebuilt
                    self.renderRows = []
                    self.pillStates = [:]
                    self.streamingMessageIndex = nil
                    self.pendingTokens = ""
                    self.streamingTextLength = 0
                    self.activeRequestID = nil
                    self.activeConversationID = id
                    self.bannerMessage = nil
                    self.isSubmitting = false
                    self.computeRenderRows()
                }
            } catch {
                await MainActor.run {
                    self.setBanner(
                        "Could not load that conversation: \(error.localizedDescription)",
                        isError: true
                    )
                }
            }
        }
    }

    /// Convert brain TurnSummary records into ChatMessage rows.
    ///
    /// Artifacts are not re-rendered in loaded conversations (ephemerality preserved).
    /// Tool turns render as orphan ToolResultChip rows; no streaming-time grouping since
    /// the call/result are stored as separate turn records in the brain DB.
    ///
    /// Internal (not private) so the ChatViewModelConversationTests extension can call it.
    func rebuildMessages(from turns: [TurnSummary], truncated: Bool) -> [ChatMessage] {
        var rows: [ChatMessage] = []
        if truncated {
            rows.append(.system(
                text: "Showing the most recent 500 messages. Earlier history is preserved but not displayed.",
                isError: false
            ))
        }
        for turn in turns {
            switch turn.role {
            case "user":
                rows.append(.user(text: turn.content))
            case "assistant":
                rows.append(.assistant(text: turn.content, isStreaming: false))
            case "tool":
                // Best-effort orphan chip: show the tool name + content as
                // a success result chip. No ArtifactCard re-renders from history.
                let toolName = turn.metadata?.dictionaryValue?["tool"]?.stringValue ?? "tool"
                rows.append(.toolResult(
                    tool: toolName,
                    summary: turn.content,
                    outcome: .success
                ))
            default:
                break
            }
        }
        return rows
    }

    /// Called by AppDelegate after the brain RPC is connected and notification
    /// handlers are registered. Lists conversations and auto-loads the most recent
    /// one, or creates a new conversation if none exist.
    ///
    /// Safe to call on every (re)connect. If the brain restarts, the sidebar
    /// re-syncs and the user sees their thread list again.
    func loadInitialConversations() {
        Task {
            await MainActor.run { self.isLoadingConversations = true }
            defer { Task { @MainActor in self.isLoadingConversations = false } }
            await refreshConversations()
            if let mostRecent = await MainActor.run(body: { self.conversations.first }) {
                loadConversation(id: mostRecent.id)
            } else {
                newConversation()
            }
        }
    }

    // MARK: - Notification handlers (called on the actor's executor via Task.detached in RPCClient)
    // Internal (not private) so the test extension in ChatViewModelTests can call them directly.

    func handleToken(_ params: AnyCodable?) async {
        await MainActor.run {
            guard let p = decodeParams(StreamTokenParams.self, from: params),
                  p.request_id == activeRequestID else { return }
            pendingTokens += p.delta
            // Timer will flush to view at 60Hz
        }
    }

    func handleToolCall(_ params: AnyCodable?) async {
        await MainActor.run {
            guard let p = decodeParams(StreamToolCallParams.self, from: params),
                  p.request_id == activeRequestID else { return }
            // Flush pending tokens first so inline chips appear at the right position
            flushPendingTokens()
            let argsSummary = formatArgsSummary(p.args, tool: p.tool)
            // Allocate the message UUID explicitly so we can pre-seed pillStates
            // with the same UUID that groupedMessages() will derive as the group id.
            // The group id is the UUID of the FIRST toolCall in a contiguous run.
            // Pre-seeding here (before computeRenderRows) ensures that:
            //   (a) pillStates is only written once per new group (not on every recompute)
            //   (b) user-toggled expand/collapse state is never overwritten by a recompute
            //   (c) @Published pillStates and @Published renderRows fire as separate events,
            //       so SwiftUI can process each cleanly.
            let callID = UUID()
            let newMessage = ChatMessage.toolCall(id: callID, tool: p.tool, argsSummary: argsSummary)
            messages.append(newMessage)
            // Check whether this toolCall starts a new group (i.e., the previous message
            // is not itself a tool message). If it does, seed pillStates for this group.
            // If it is part of an existing group, its group id is the first call's UUID
            // (already seeded). We conservatively seed by callID; groupedMessages will
            // use callID as group id only if this is the first call in the run.
            // Checking for an existing group: scan back through messages to find if the
            // immediately preceding non-nil message is also a tool message. If not, this
            // toolCall starts a new group.
            let priorMessages = messages.dropLast()
            let isNewGroup = priorMessages.last.map { !isToolMsg($0) } ?? true
            if isNewGroup {
                pillStates[callID] = ToolGroupPillState(isExpanded: false, didAutoExpand: false)
            }
            computeRenderRows()
        }
    }

    /// Returns true if `message` is a `.toolCall` or `.toolResult`.
    /// Mirrors the file-level `isToolMessage` in ChatRowItem.swift; kept private here
    /// to avoid a cross-file dependency at the call site.
    private func isToolMsg(_ message: ChatMessage) -> Bool {
        switch message {
        case .toolCall, .toolResult: return true
        default: return false
        }
    }

    func handleToolResult(_ params: AnyCodable?) async {
        await MainActor.run {
            guard let p = decodeParams(StreamToolResultParams.self, from: params),
                  p.request_id == activeRequestID else { return }
            // Sanitize before display. Raw payload is not mutated.
            let displaySummary = TextSanitizer.sanitizeForDisplay(p.result_summary)
            let outcome = parseToolResultOutcome(p.result_summary)
            messages.append(ChatMessage.toolResult(
                tool: p.tool,
                summary: displaySummary,
                outcome: outcome
            ))
            computeRenderRows()
        }
    }

    /// Classify a result_summary string into a ToolResultOutcome.
    ///
    /// Blocked and cancelled outcomes arrive with a synthesised prefix from the
    /// agent loop: "BLOCKED: <reason>" or "CANCELLED by user".
    /// Error outcomes may arrive with "exit=<non-zero>" patterns from exec tools.
    private func parseToolResultOutcome(_ summary: String) -> ChatMessage.ToolResultOutcome {
        let upper = summary.uppercased()
        if upper.hasPrefix("BLOCKED:") || upper.hasPrefix("BLOCKED ") {
            // Extract reason after the first colon/space.
            let reason: String?
            if let colonIdx = summary.firstIndex(of: ":") {
                let after = summary[summary.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
                reason = after.isEmpty ? nil : after
            } else {
                reason = nil
            }
            return .blocked(reason: reason)
        }
        if upper.hasPrefix("CANCELLED") {
            return .cancelled
        }
        return .success
    }

    /// ui.show_in_chat: system message from the brain (Bedrock error,
    /// timeout, spend-cap cancellation, soul-edit feedback, etc.).
    /// Payload shape (loose): {role: "system", content: String, metadata?: {...}}.
    ///
    /// Routing:
    ///   - If `metadata.kind` classifies as a retriable error kind
    ///     (timeout / brain_unhealthy / bedrock_unreachable / spend_cap)
    ///     and the in-flight assistant placeholder is empty, append a
    ///     `.recoverableError` row with the Retry button wired to `retryLastTurn()`.
    ///   - Otherwise, append `.system(isError: true/false)` as before.
    ///
    /// Either way, the in-flight empty assistant placeholder is removed.
    func handleShowInChat(_ params: AnyCodable?) async {
        await MainActor.run {
            guard let dict = params?.dictionaryValue else { return }
            let content: String = dict["content"]?.stringValue ?? ""
            guard !content.isEmpty else { return }

            // Classify metadata.kind for routing.
            var recoverableKind: ErrorKind? = nil
            var isError = false
            if let meta = dict["metadata"]?.dictionaryValue,
               let kind = meta["kind"]?.stringValue {
                recoverableKind = ErrorKind.classifyKindString(kind)
                if recoverableKind == nil {
                    let k = kind.lowercased()
                    isError = k.contains("error") || k.contains("timeout") ||
                              k.contains("blocked") || k.contains("cancel")
                }
            }

            // Drop the in-flight assistant placeholder so the user sees the
            // brain's message instead of a stuck typing indicator.
            if let idx = streamingMessageIndex,
               idx < messages.count,
               case .assistant(_, let txt, _) = messages[idx],
               txt.isEmpty {
                messages.remove(at: idx)
                streamingMessageIndex = nil
            }

            if let kind = recoverableKind {
                // Retriable error → recoverableError row.
                let prompt = lastUserText()
                messages.append(ChatMessage.recoverableError(
                    text: content,
                    errorKind: kind,
                    retryPrompt: prompt
                ))
            } else {
                messages.append(ChatMessage.system(text: content, isError: isError))
            }
            computeRenderRows()
            // No banner here: an inline system message in the chat history is
            // already visible, and large multi-line errors (tool-blocked /
            // permission instructions) would expand the banner to several
            // hundred points and push the message list off-screen.
            // The banner is reserved for synchronous RPC failures in send()
            // where there's no chat row to fall back on.
        }
    }

    func handleThinking(_ params: AnyCodable?) async {
        // Thinking traces are not yet displayed in the UI. Log at debug so developers can see them.
        await MainActor.run {
            guard let p = decodeParams(StreamThinkingParams.self, from: params) else { return }
            log.debug("stream.thinking req=\(p.request_id) len=\(p.text.count)")
        }
    }

    func handleDone(_ params: AnyCodable?) async {
        await MainActor.run {
            guard let p = decodeParams(StreamDoneParams.self, from: params),
                  p.request_id == activeRequestID else { return }
            // Flush any remaining buffered tokens
            flushPendingTokens()
            // Finalize the streaming assistant message
            if let idx = streamingMessageIndex {
                if case .assistant(let id, let text, _) = messages[idx] {
                    let finalText = text.isEmpty ? p.final_text : text
                    messages[idx] = .assistant(id: id, text: finalText, isStreaming: false)
                }
                streamingMessageIndex = nil
            }
            computeRenderRows()
            finalizeStreaming()

            // Refresh the sidebar so the conversation's title and ordering
            // update after every completed turn.
            Task { await refreshConversations() }

            // Keep request_id in the active-turns buffer for 5 seconds after
            // stream.done, to accept late-arriving stream.artifact notifications
            // (e.g., a post-processing render step on the brain side).
            let reqID = p.request_id
            let timer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    self?.activeRequestIDs.remove(reqID)
                    self?.lateArrivalTimers.removeValue(forKey: reqID)
                    self?.log.debug("ChatViewModel: late-arrival window closed for request_id \(reqID)")
                }
            }
            lateArrivalTimers[reqID] = timer
        }
    }

    // MARK: - Artifact handler

    /// Handle a ``stream.artifact`` notification from the brain.
    ///
    /// Validation order:
    ///   1. Decode params. Drop on decode failure (missing required fields).
    ///   2. 256 KB byte-count check immediately after decode, before buffering.
    ///   3. Non-empty title check.
    ///   4. schema_version == 1 check.
    ///   5. mime == "text/html" check.
    ///   6. artifact_id UUIDv4 format check.
    ///   7. request_id must be in activeRequestIDs.
    ///
    /// On validation pass, applies the split rule (A.2.1) or revision semantics.
    func handleArtifact(_ params: AnyCodable?) async {
        await MainActor.run {
            // --- Decode ---
            guard let p = decodeParams(StreamArtifactParams.self, from: params) else {
                // Missing required field (brain-side issue). Drop silently.
                log.warning("stream.artifact: failed to decode params — dropping silently")
                return
            }

            // 256 KB byte-count check immediately after decode.
            // Performed before inserting into message list or doing any work.
            // The html field is a Swift String with UTF-16 backing; count bytes
            // using utf8 to match the wire-level spec (256 KB = 262144 UTF-8 bytes).
            let htmlByteCount = p.html.utf8.count
            let maxHTMLBytes  = 262_144  // 256 × 1024
            if htmlByteCount > maxHTMLBytes {
                let kbRoundedUp = (htmlByteCount + 1023) / 1024
                log.warning("stream.artifact: html too large (\(htmlByteCount) bytes) — dropping; emitting system row")
                messages.append(ChatMessage.system(
                    text: "Artifact too large (\(kbRoundedUp) KB); rendering aborted.",
                    isError: false
                ))
                return
            }

            // Non-empty title check
            guard !p.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                log.warning("stream.artifact: empty title — dropping silently")
                return
            }

            // schema_version must be 1
            guard p.schema_version == 1 else {
                log.warning("stream.artifact: unsupported schema_version \(p.schema_version)")
                messages.append(ChatMessage.system(
                    text: "Artifact schema version \(p.schema_version) not supported; rendering aborted.",
                    isError: false
                ))
                return
            }

            // mime must be text/html
            guard p.mime == "text/html" else {
                log.warning("stream.artifact: unsupported mime '\(p.mime)'")
                messages.append(ChatMessage.system(
                    text: "Artifact MIME type '\(p.mime)' not supported; only text/html is accepted in v1.",
                    isError: false
                ))
                return
            }

            // artifact_id must be UUIDv4
            // UUIDv4 regex: 8-4-4-4-12 hex groups, version nibble = 4,
            // variant nibble in {8,9,a,b,A,B}.
            let uuidPattern = #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-4[0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$"#
            let isValidUUID = p.artifact_id.range(of: uuidPattern, options: .regularExpression) != nil
            guard isValidUUID else {
                log.warning("stream.artifact: malformed artifact_id '\(p.artifact_id)' — dropping silently")
                return
            }

            // request_id must be in the active-turns buffer
            guard activeRequestIDs.contains(p.request_id) else {
                log.warning("stream.artifact: unknown request_id '\(p.request_id)' — dropping")
                return
            }

            // Revision semantics: same artifact_id, replace in place
            if let existingIdx = messages.firstIndex(where: {
                if case .artifact(_, _, let aid, _) = $0 { return aid == p.artifact_id }
                return false
            }) {
                // Replace existing artifact card at same position; no split rule.
                if case .artifact(let rowID, let reqID, _, _) = messages[existingIdx] {
                    messages[existingIdx] = .artifact(id: rowID, requestID: reqID, artifactID: p.artifact_id, params: p)
                }
                computeRenderRows()
                return
            }

            // Split rule
            // 1. Flush pending tokens into the current streaming assistant message.
            flushPendingTokens()

            // 2. Freeze the current streaming assistant message (isStreaming → false).
            if let idx = streamingMessageIndex,
               idx < messages.count,
               case .assistant(let aid, let text, _) = messages[idx] {
                messages[idx] = .assistant(id: aid, text: text, isStreaming: false)
            }

            // 3. Insert the artifact card after the (now-frozen) assistant message.
            messages.append(ChatMessage.artifact(
                requestID:  p.request_id,
                artifactID: p.artifact_id,
                params:     p
            ))

            // 4. Open a new streaming assistant message for subsequent tokens.
            //    Only if the turn is still active (not already done).
            if activeRequestID == p.request_id {
                let continuationID = UUID()
                let continuationMsg = ChatMessage.assistant(id: continuationID, text: "", isStreaming: true)
                messages.append(continuationMsg)
                streamingMessageIndex = messages.count - 1
            }
            computeRenderRows()
        }
    }

    // MARK: - Coalescing timer (60Hz flush)

    private func startCoalesceTimer() {
        coalesceTimer?.invalidate()
        coalesceTimer = Timer.scheduledTimer(
            withTimeInterval: 1.0 / 60.0,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.flushPendingTokens()
            }
        }
    }

    private func stopCoalesceTimer() {
        coalesceTimer?.invalidate()
        coalesceTimer = nil
    }

    func flushPendingTokens() {
        guard !pendingTokens.isEmpty, let idx = streamingMessageIndex else { return }
        guard idx < messages.count else { return }

        if case .assistant(let id, let existing, let streaming) = messages[idx] {
            let updated = existing + pendingTokens
            messages[idx] = .assistant(id: id, text: updated, isStreaming: streaming)
            // Signal streaming progress so MessageListView can auto-scroll
            // while tokens arrive into an existing row (renderRows.count stays constant
            // mid-stream, so onChange(of: renderRows.count) would never fire).
            streamingTextLength = updated.count
        }
        pendingTokens = ""
        // Recompute render rows so the streaming assistant text update propagates
        // to the grouped view without changing tool-group structure.
        computeRenderRows()
    }

    // MARK: - Helpers

    private func finalizeStreaming() {
        stopCoalesceTimer()
        isSubmitting = false
        activeRequestID = nil
        pendingTokens = ""
        streamingTextLength = 0
    }

    private func setBanner(_ text: String, isError: Bool) {
        bannerMessage = text
        bannerIsError = isError
    }

    func clearBanner() {
        bannerMessage = nil
    }

    /// Decode typed notification params from AnyCodable.
    private func decodeParams<T: Decodable>(_ type: T.Type, from params: AnyCodable?) -> T? {
        guard let params else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: params.jsonCompatible) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// Summarise a tool call's args dict for inline display.
    ///
    /// Tool-specific formatting:
    ///   exec.terminal       "$ <command first 60 chars>"
    ///   exec.js             "JS (<N chars>, net=<true/false>)"
    ///   input.execute_macro "<N steps>"
    ///   files.edit          "<path> (<N edits>)"
    ///   files.write         "<mode> <path>"
    ///   screen.analyze      "screenshot+AX" or "screenshot"
    ///   screen.get_ax_tree  "AX tree of <bundle_id or 'frontmost'>"
    ///
    /// Truncates long string values. Never exposes secret keys.
    func formatArgsSummary(_ args: [String: AnyCodable], tool: String = "") -> String {
        switch tool {
        case "exec.terminal":
            if let cmd = args["command"]?.stringValue {
                let truncated = cmd.count > 60 ? String(cmd.prefix(60)) : cmd
                return "$ \(truncated)"
            }
        case "exec.js":
            let code = args["code"]?.stringValue ?? ""
            let net  = args["allow_network"]?.boolValue ?? false
            return "JS (\(code.count) chars, net=\(net))"
        case "input.execute_macro":
            if let steps = args["steps"]?.arrayCount {
                return "\(steps) steps"
            }
        case "files.edit":
            let path   = args["path"]?.stringValue ?? ""
            let edits  = args["edits"]?.arrayCount ?? 0
            let p = path.split(separator: "/").last.map(String.init) ?? path
            return "\(p) (\(edits) edits)"
        case "files.write":
            let mode = args["mode"]?.stringValue ?? "write"
            let path = args["path"]?.stringValue ?? ""
            let p = path.split(separator: "/").last.map(String.init) ?? path
            return "\(mode) \(p)"
        case "screen.analyze":
            let hasAX = args["include_ax_tree"]?.boolValue ?? false
            return hasAX ? "screenshot+AX" : "screenshot"
        case "screen.get_ax_tree":
            let bundle = args["bundle_id"]?.stringValue ?? "frontmost"
            return "AX tree of \(bundle)"
        default:
            break
        }
        // Generic fallback: first 3 key=value pairs.
        let pairs = args.prefix(3).map { key, val -> String in
            let raw = val.stringValue ?? "\(val.value ?? "?")"
            let truncated = raw.count > 60 ? String(raw.prefix(57)) + "..." : raw
            return "\(key): \(truncated)"
        }
        return pairs.joined(separator: ", ")
    }

    private func extractErrorMessage(_ error: Error) -> String {
        if let rpc = error as? RPCClientError {
            return "Could not send message: \(rpc.description)"
        }
        return "Could not send message: \(error.localizedDescription)"
    }

    /// Find the text of the most recent `.user` message, if any.
    /// Used by `retryLastTurn()` and recoverable-error row construction.
    func lastUserText() -> String? {
        for msg in messages.reversed() {
            if case .user(_, let text) = msg { return text }
        }
        return nil
    }
}
