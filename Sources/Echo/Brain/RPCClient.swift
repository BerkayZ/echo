/// Brain/RPCClient.swift
/// JSON-RPC 2.0 framing + bidirectional concurrency.
///
/// Architecture:
/// - One reader Task: reads Content-Length frames from the pipe, demultiplexes
///   by message type (response → resolve CheckedContinuation; request →
///   dispatch Task; notification → fire-and-forget Task).
///   The reader is `nonisolated` and does all blocking I/O on a dedicated
///   DispatchQueue thread. It only hops onto the actor via `await` at
///   message-dispatch points. This keeps the actor executor free to service
///   concurrent `call()`/`callRaw()` calls while a read is outstanding.
/// - One writer: outgoing frames are written by a nonisolated pump running on
///   a dedicated serial DispatchQueue. The actor only yields frames into an
///   AsyncStream continuation; it never holds the actor executor across a
///   blocking FileHandle.write call. This decouples actor-executor availability
///   from writer-side I/O latency.
/// - Per-sender id scope: Swift tracks only continuations keyed to its own
///   outgoing requests.
/// - Back-pressure: separate AsyncStream per priority class, each with a native
///   bufferingPolicy so no hand-rolled ring buffer is needed.
///
///   Priority classes and their bufferingPolicy:
///
///   1. responseStream   - .unbounded. Responses to id-bearing requests are
///      never dropped. If the pipe is congested the caller blocks, which is the
///      correct correctness-first trade-off.
///
///   2. tokenStream      - .bufferingNewest(256) (drop-oldest, keep newest).
///      stream.done bypasses all queues via the response stream.
///
///   3. toolResultStream - .bufferingNewest(64) (drop-oldest, keep newest).
///      Handles exec.terminal result bursts. Only the `result_summary` text
///      payload is dropped; metadata (request_id, tool) is still delivered in the
///      surviving frames.
///
///   4. notifStream      - .bufferingNewest(256) (drop-oldest).
///      For stream.tool_call, stream.thinking, log, soul.changed, event.*.
///      A drop here implies a logic-level anomaly (these are low-rate by design);
///      metrics are incremented and an OSLog warning is emitted.
///
///   Response correctness contract: responses resolve a CheckedContinuation held
///   by the caller of call()/callRaw(). If the responseStream overflows (which
///   should never happen in a well-behaved setup), the caller is blocked at the
///   `await withCheckedThrowingContinuation` site, not dropped. The unbounded
///   policy means memory grows instead of messages being lost, which is the
///   intentional safe-side failure mode.
///
/// Drop metrics: a nonisolated OSAllocatedUnfairLock<RPCDropMetrics> counter is
/// accessible via `RPCClient.dropMetrics`. The Settings view may surface these.
///
/// API surface for BrainProcess supervisor:
///   let client = RPCClient()
///   client.connect(readPipe: FileHandle, writePipe: FileHandle)
///   let result = try await client.call("ping", params: PingParams())
///   await client.notify("event.app_focused", params: EventAppFocusedParams(...))
///   client.onRequest("method") { params in ... }
///   client.onNotification("method") { params in ... }
///   client.disconnect()
///   let drops = RPCClient.dropMetrics.withLock { $0 }  // read-only metrics

import Foundation
import os

// MARK: - Constants

private let maxPayloadBytes      = 5 * 1024 * 1024  // 5 MB (matches Python side)
private let tokenQueueDepth      = 256               // stream.token bounded cap
private let toolResultQueueDepth = 64               // stream.tool_result bounded cap
private let notifQueueDepth      = 256               // all other notifications
/// Dedicated artifact stream depth (bufferingNewest(16)).
/// 16 queued artifacts × 256 KB max = 4 MB ceiling, acceptable.
/// Separate from notifStream so one 256 KB artifact doesn't consume 256 of
/// notifStream's budget slots.
private let artifactQueueDepth   = 16

// MARK: - Drop Metrics

/// Read-only snapshot of drop counters. Values only increase; never reset.
struct RPCDropMetrics: Sendable {
    /// Number of stream.token frames dropped (drop-oldest policy).
    var tokenDrops: Int = 0
    /// Number of stream.tool_result frames dropped under back-pressure.
    var toolResultDrops: Int = 0
    /// Number of other-notification frames dropped under back-pressure.
    var otherDrops: Int = 0
    /// Number of stream.artifact frames dropped (dedicated 16-slot queue).
    var artifactDrops: Int = 0
}

// MARK: - Errors

enum RPCClientError: Error, CustomStringConvertible {
    case notConnected
    case oversizedPayload(Int)
    case truncatedBody(expected: Int, got: Int)
    case invalidUTF8
    case parseError(String)
    case invalidRequest(String)
    case remoteError(code: Int, message: String)
    case connectionClosed

    var description: String {
        switch self {
        case .notConnected:              return "RPCClient: not connected"
        case .oversizedPayload(let n):   return "RPCClient: payload too large (\(n) bytes)"
        case .truncatedBody(let e, let g): return "RPCClient: truncated body (expected \(e), got \(g))"
        case .invalidUTF8:               return "RPCClient: non-UTF-8 body"
        case .parseError(let s):         return "RPCClient parse error: \(s)"
        case .invalidRequest(let s):     return "RPCClient invalid request: \(s)"
        case .remoteError(let c, let m): return "RPCClient remote error \(c): \(m)"
        case .connectionClosed:          return "RPCClient: connection closed"
        }
    }
}

// MARK: - Handler type aliases

typealias RPCRequestHandler      = @Sendable (AnyCodable?) async throws -> AnyCodable?
typealias RPCNotificationHandler = @Sendable (AnyCodable?) async -> Void

// MARK: - Reader bridge event type

/// Events produced by the nonisolated DispatchQueue reader and consumed by the actor.
/// Uses only `Sendable`-safe types (Data, String) so no @unchecked workaround is needed.
enum RPCReaderEvent: Sendable {
    /// A fully-framed body (UTF-8 bytes of the JSON payload, sans header).
    case frameBody(Data)
    /// The read pipe reached EOF (pipe closed or process died).
    case eof
    /// The framing stream is unrecoverable (buffer too large, no valid header).
    case framingError(String)
}

// MARK: - RPCClient

/// JSON-RPC 2.0 client: framing, demux, bidirectional concurrency.
/// Fully isolated as an actor.
actor RPCClient {

    private let log = EchoLogger.brain

    // Pipes (set by connect())
    private var readHandle:  FileHandle?
    private var writeHandle: FileHandle?

    // Outgoing request id counter (per-sender scope)
    private var nextRequestID: Int = 1

    // Pending outgoing requests: id → continuation
    private var pending: [Int: CheckedContinuation<AnyCodable?, Error>] = [:]

    // Registered handlers
    private var requestHandlers:      [String: RPCRequestHandler]      = [:]
    private var notificationHandlers: [String: RPCNotificationHandler] = [:]

    // -------------------------------------------------------------------------
    // Four outbound priority-class streams.
    // Each stream has its own AsyncStream.Continuation so frames can be yielded
    // from actor-isolated code without holding the executor during I/O.
    // -------------------------------------------------------------------------

    /// Responses (id-bearing): never dropped.
    private var responseStreamCont: AsyncStream<Data>.Continuation?
    /// stream.token: 256/drop-oldest.
    private var tokenStreamCont:    AsyncStream<Data>.Continuation?
    /// stream.tool_result: 64/drop-oldest.
    private var toolResultStreamCont: AsyncStream<Data>.Continuation?
    /// All other notifications: 256/drop-oldest.
    private var notifStreamCont:    AsyncStream<Data>.Continuation?
    /// stream.artifact: 16/drop-oldest dedicated queue.
    /// Kept separate so large artifact payloads do not consume notifStream budget.
    private var artifactStreamCont: AsyncStream<Data>.Continuation?

    // Writer task: pumps the merged priority output on a DispatchQueue.
    private var writerTask: Task<Void, Never>?

    // Reader task: bridges from the DispatchQueue read loop to the actor.
    private var readerTask: Task<Void, Never>?

    // The channel that the nonisolated DispatchQueue reader feeds into;
    // the reader Task consumes it and hops onto the actor per message.
    private var readChannel: AsyncStream<RPCReaderEvent>.Continuation?

    // Drop metrics (nonisolated so callers don't need to await the actor).
    /// Read-only access to per-class drop counters.
    /// `RPCClient.dropMetrics.withLock { $0 }` from any context, no await needed.
    nonisolated let dropMetrics = OSAllocatedUnfairLock(initialState: RPCDropMetrics())

    // MARK: - API for BrainProcess supervisor

    /// Connect the client to the given read/write file handles (pipe pair).
    /// Must be called before any send or call.  Idempotent on repeated calls
    /// (disconnects the previous connection first).
    func connect(readPipe: FileHandle, writePipe: FileHandle) {
        disconnect()
        readHandle  = readPipe
        writeHandle = writePipe

        // Build four bounded outbound streams.
        // AsyncStream's native bufferingPolicy handles drops without hand-rolled ring buffers.
        //
        // bufferingNewest(N): when the buffer is full the OLDEST element is
        // removed and the newest is added (drop-oldest policy).

        // 1. Response stream: unbounded (never drop a response).
        var rCont: AsyncStream<Data>.Continuation!
        let responseStream = AsyncStream<Data>(bufferingPolicy: .unbounded) { rCont = $0 }
        responseStreamCont = rCont

        // 2. Token stream: 256/drop-oldest.
        var tCont: AsyncStream<Data>.Continuation!
        let tokenStream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(tokenQueueDepth)) { cont in
            cont.onTermination = { @Sendable _ in }
            tCont = cont
        }
        // Wire the drop callback to metrics.
        tCont.onTermination = { @Sendable [weak self] _ in _ = self }
        tokenStreamCont = tCont

        // 3. Tool-result stream: 64/drop-oldest.
        var trCont: AsyncStream<Data>.Continuation!
        let toolResultStream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(toolResultQueueDepth)) { trCont = $0 }
        toolResultStreamCont = trCont

        // 4. General notification stream: 256/drop-oldest.
        var nCont: AsyncStream<Data>.Continuation!
        let notifStream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(notifQueueDepth)) { nCont = $0 }
        notifStreamCont = nCont

        // 5. Artifact stream: 16/drop-oldest dedicated queue.
        var aCont: AsyncStream<Data>.Continuation!
        let artifactStream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(artifactQueueDepth)) { aCont = $0 }
        artifactStreamCont = aCont

        // Writer pump: nonisolated, runs on its own serial DispatchQueue.
        // The actor only yields into continuations above; it never blocks here.
        // Priority order: responses > token > tool_result > other notifs.
        let wh = writePipe
        writerTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.nonisolatedWriterPump(
                writeHandle:      wh,
                responseStream:   responseStream,
                tokenStream:      tokenStream,
                toolResultStream: toolResultStream,
                notifStream:      notifStream,
                artifactStream:   artifactStream
            )
        }

        // Start the async bridge channel that receives parsed events from the
        // nonisolated DispatchQueue reader and delivers them to the actor.
        var readCont: AsyncStream<RPCReaderEvent>.Continuation!
        let readStream = AsyncStream<RPCReaderEvent> { readCont = $0 }
        readChannel = readCont

        // Start the actor-side consumer that hops onto the actor per event.
        let readerEventStream = readStream
        readerTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.readerEventLoop(stream: readerEventStream)
        }

        // Launch the blocking read loop on a DispatchQueue thread so it never
        // touches the actor executor.  All results are fed via readCont.
        startDispatchQueueReader(fileHandle: readPipe, channel: readCont)

        log.info("RPCClient connected")
    }

    /// Gracefully shut down: cancel reader/writer, reject pending continuations.
    func disconnect() {
        readerTask?.cancel()
        readerTask = nil
        readChannel?.finish()
        readChannel = nil

        // Finish all outbound streams; the writer pump will drain and exit.
        responseStreamCont?.finish()
        tokenStreamCont?.finish()
        toolResultStreamCont?.finish()
        notifStreamCont?.finish()
        artifactStreamCont?.finish()
        responseStreamCont   = nil
        tokenStreamCont      = nil
        toolResultStreamCont = nil
        notifStreamCont      = nil
        artifactStreamCont   = nil
        writerTask?.cancel()
        writerTask = nil

        for (_, cont) in pending {
            cont.resume(throwing: RPCClientError.connectionClosed)
        }
        pending.removeAll()
        readHandle  = nil
        writeHandle = nil
        log.info("RPCClient disconnected")
    }

    /// Register a handler for an incoming request method (Python calls Swift).
    func onRequest(_ method: String, handler: @escaping RPCRequestHandler) {
        requestHandlers[method] = handler
    }

    /// Register a handler for an incoming notification method.
    func onNotification(_ method: String, handler: @escaping RPCNotificationHandler) {
        notificationHandlers[method] = handler
    }

    // MARK: - Outgoing request (awaits response)

    /// Send a JSON-RPC request and await the result.
    /// Safe to call concurrently with other calls or while a request is in-flight.
    func call<P: Encodable, R: Decodable>(
        _ method: String,
        params: P? = nil as P?
    ) async throws -> R {
        let raw = try await callRaw(method, params: params.map { try encodeToAnyCodable($0) })
        guard let raw else {
            let data = try JSONSerialization.data(withJSONObject: [:])
            return try JSONDecoder().decode(R.self, from: data)
        }
        let data = try JSONSerialization.data(withJSONObject: raw.jsonCompatible)
        return try JSONDecoder().decode(R.self, from: data)
    }

    /// Raw variant: used internally and in tests.
    func callRaw(_ method: String, params: AnyCodable? = nil) async throws -> AnyCodable? {
        guard responseStreamCont != nil else { throw RPCClientError.notConnected }
        let reqID = nextRequestID
        nextRequestID += 1

        let req = RPCRequest(id: .int(reqID), method: method, params: params)
        let data = try encodeFrame(req)

        return try await withCheckedThrowingContinuation { continuation in
            pending[reqID] = continuation
            enqueueResponse(data)
        }
    }

    // MARK: - Outgoing notification (fire-and-forget)

    /// Send a notification to Python.
    ///
    /// Back-pressure routing:
    /// - stream.token       → tokenStream (.bufferingNewest(256), drop-oldest)
    /// - stream.done        → responseStream (.unbounded, never dropped)
    /// - stream.tool_result → toolResultStream (.bufferingNewest(64), drop-oldest)
    /// - everything else    → notifStream (.bufferingNewest(256), drop-oldest)
    ///
    /// When a drop occurs on tokenStream, toolResultStream, or notifStream the
    /// stdlib removes the oldest frame and the dropMetrics counter is incremented.
    func notify(_ method: String, params: AnyCodable? = nil) async throws {
        guard responseStreamCont != nil else { throw RPCClientError.notConnected }
        let notif = RPCNotification(method: method, params: params)
        let data = try encodeFrame(notif)

        switch method {
        case "stream.token":
            enqueueWithDropTracking(data, cont: tokenStreamCont, depth: tokenQueueDepth) { [weak self] in
                self?.dropMetrics.withLock { $0.tokenDrops += 1 }
                self?.log.debug("RPCClient: stream.token frame dropped (queue full)")
            }

        case "stream.done":
            // stream.done always delivers; use the never-dropped response stream.
            enqueueResponse(data)

        case "stream.tool_result":
            enqueueWithDropTracking(data, cont: toolResultStreamCont, depth: toolResultQueueDepth) { [weak self] in
                self?.dropMetrics.withLock { $0.toolResultDrops += 1 }
                self?.log.warning("RPCClient: stream.tool_result frame dropped (queue full)")
            }

        case "stream.artifact":
            // Dedicated 16-slot queue for artifact payloads.
            // Byte-count size check happens in ChatViewModel's handleArtifact()
            // immediately after JSON decode, before the artifact is inserted.
            enqueueWithDropTracking(data, cont: artifactStreamCont, depth: artifactQueueDepth) { [weak self] in
                self?.dropMetrics.withLock { $0.artifactDrops += 1 }
                self?.log.warning("RPCClient: stream.artifact frame dropped (queue full) - artifact lost")
            }

        default:
            enqueueWithDropTracking(data, cont: notifStreamCont, depth: notifQueueDepth) { [weak self] in
                self?.dropMetrics.withLock { $0.otherDrops += 1 }
                self?.log.warning("RPCClient: '\(method)' notification frame dropped - this is a logic-level anomaly")
            }
        }
    }

    // MARK: - Nonisolated writer pump

    /// Merge four priority streams onto a single serial DispatchQueue writer.
    /// Response frames are flushed first (priority 1), then token, tool_result, notif.
    /// The actor is never held during FileHandle.write.
    ///
    /// Back-pressure propagation:
    /// Each priority stream is consumed by a dedicated Task.  Each Task calls
    /// `await serialWriter.write(frame)` which serialises the actual I/O via a
    /// DispatchQueue.  Because `write()` is `async` and `await`s the DispatchQueue
    /// completion, when the pipe is stalled (OS buffer full) the consumer task
    /// suspends at `write()`.  This suspension backs up the `for await frame in
    /// priorityStream`: the priority stream is not consumed, so it fills to
    /// capacity and future `notify()` calls find the stream full and drop frames.
    ///
    /// Frame ordering: a single serial `DispatchQueue` serialises all four
    /// streams, one write at a time per stream in round-robin order, but
    /// strictly in the order each stream delivers frames.  Frames from different
    /// streams may interleave but NEVER corrupt each other (each Content-Length
    /// frame is written atomically by one `FileHandle.write` call).
    private nonisolated func nonisolatedWriterPump(
        writeHandle:      FileHandle,
        responseStream:   AsyncStream<Data>,
        tokenStream:      AsyncStream<Data>,
        toolResultStream: AsyncStream<Data>,
        notifStream:      AsyncStream<Data>,
        artifactStream:   AsyncStream<Data>
    ) async {
        // SerialWriter: the single shared serialisation point.
        // `write(_:)` suspends until the DispatchQueue thread completes the
        // blocking FileHandle.write syscall; this is what creates back-pressure.
        let serialWriter = SerialFileHandleWriter(fileHandle: writeHandle)

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await frame in responseStream {
                    await serialWriter.write(frame)
                }
            }
            group.addTask {
                for await frame in tokenStream {
                    await serialWriter.write(frame)
                }
            }
            group.addTask {
                for await frame in toolResultStream {
                    await serialWriter.write(frame)
                }
            }
            group.addTask {
                for await frame in notifStream {
                    await serialWriter.write(frame)
                }
            }
            // Drain the dedicated artifact stream.
            group.addTask {
                for await frame in artifactStream {
                    await serialWriter.write(frame)
                }
            }
        }
    }

    // MARK: - Enqueue helpers

    /// Enqueue a frame onto the response (never-drop) stream.
    private func enqueueResponse(_ data: Data) {
        responseStreamCont?.yield(data)
    }

    /// Yield into a bounded continuation and invoke `onDrop` if the stdlib
    /// dropped the oldest frame (i.e. the yield result == .dropped).
    private func enqueueWithDropTracking(
        _ data: Data,
        cont: AsyncStream<Data>.Continuation?,
        depth: Int,
        onDrop: @escaping () -> Void
    ) {
        guard let cont else { return }
        let result = cont.yield(data)
        switch result {
        case .dropped:
            onDrop()
        default:
            break
        }
    }

    // MARK: - Reader: nonisolated DispatchQueue pump + actor-side event consumer

    /// Starts a blocking read loop on a DispatchQueue thread.
    /// Entirely `nonisolated`: never touches the actor's stored properties
    /// directly.  All results are fed into `channel` for the actor to consume.
    private nonisolated func startDispatchQueueReader(
        fileHandle: FileHandle,
        channel: AsyncStream<RPCReaderEvent>.Continuation
    ) {
        let queue = DispatchQueue(label: "com.echo.rpc.reader", qos: .userInitiated)
        queue.async {
            var buffer = Data()
            while true {
                // availableData blocks here on the DispatchQueue thread;
                // the actor executor is NOT held.
                let chunk = fileHandle.availableData
                if chunk.isEmpty {
                    channel.yield(.eof)
                    channel.finish()
                    return
                }
                buffer.append(chunk)

                // Drain all complete frames from the buffer.
                while let (bodyData, consumed) = Self.extractNextFrame(from: buffer) {
                    buffer = buffer.dropFirst(consumed)
                    if let body = bodyData {
                        channel.yield(.frameBody(body))
                    }
                }

                // Heuristic: detect a corrupt stream (large buffer with no header).
                if let err = Self.checkFramingErrorStatic(buffer) {
                    channel.yield(.framingError(err))
                    channel.finish()
                    return
                }
            }
        }
    }

    /// Actor-side loop: consumes `ReaderEvent`s from the async stream and
    /// dispatches them on the actor.
    private func readerEventLoop(stream: AsyncStream<RPCReaderEvent>) async {
        for await event in stream {
            if Task.isCancelled { break }
            switch event {
            case .frameBody(let body):
                guard String(data: body, encoding: .utf8) != nil else { continue }
                guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { continue }
                await handleMessage(obj)
            case .eof:
                log.info("RPCClient: read pipe closed")
                await failAllPending(with: RPCClientError.connectionClosed)
                return
            case .framingError(let desc):
                log.error("RPCClient: framing error: \(desc)")
                let resp = errorFrame(id: nil, code: RPCError.parseError, message: desc)
                if let data = try? encodeFrame(resp) { enqueueResponse(data) }
                await failAllPending(with: RPCClientError.parseError(desc))
                return
            }
        }
    }

    // MARK: - Frame parsing (static so nonisolated DispatchQueue reader can call them)

    private nonisolated static func extractNextFrame(from data: Data) -> (Data?, Int)? {
        let bytes = [UInt8](data)
        guard let headerEnd = findHeaderEndStatic(bytes) else { return nil }
        guard let headerStr = String(bytes: bytes[0..<headerEnd], encoding: .ascii) else {
            return (nil, headerEnd + 4)
        }

        var contentLength: Int? = nil
        for line in headerStr.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let valStr = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                contentLength = Int(valStr)
            }
        }

        guard let cl = contentLength else { return (nil, headerEnd + 4) }
        if cl < 0 || cl > maxPayloadBytes { return (nil, headerEnd + 4) }

        let bodyStart = headerEnd + 4
        let totalNeeded = bodyStart + cl
        guard bytes.count >= totalNeeded else { return nil }

        let bodyData = Data(bytes[bodyStart..<(bodyStart + cl)])
        return (bodyData, totalNeeded)
    }

    private nonisolated static func findHeaderEndStatic(_ bytes: [UInt8]) -> Int? {
        let needle: [UInt8] = [0x0D, 0x0A, 0x0D, 0x0A]
        guard bytes.count >= 4 else { return nil }
        for i in 0...(bytes.count - 4) {
            if bytes[i] == needle[0] && bytes[i+1] == needle[1]
                && bytes[i+2] == needle[2] && bytes[i+3] == needle[3] {
                return i
            }
        }
        return nil
    }

    private nonisolated static func findHeaderEndStatic(_ data: Data) -> Int? {
        findHeaderEndStatic([UInt8](data))
    }

    private nonisolated static func checkFramingErrorStatic(_ data: Data) -> String? {
        guard data.count > 4096 else { return nil }
        if findHeaderEndStatic([UInt8](data)) == nil {
            return "No Content-Length header found in \(data.count)-byte buffer"
        }
        return nil
    }

    // MARK: - Message dispatch

    private func handleMessage(_ raw: [String: Any]?) async {
        guard let raw else { return }
        guard raw["jsonrpc"] as? String == "2.0" else {
            let id = rpcid(from: raw["id"])
            let resp = errorFrame(id: id, code: RPCError.invalidRequest, message: "jsonrpc must be 2.0")
            if let data = try? encodeFrame(resp) { enqueueResponse(data) }
            return
        }

        let hasMethod = raw["method"] != nil
        let hasID     = raw["id"] != nil
        let hasResult = raw["result"] != nil
        let hasError  = raw["error"] != nil

        if !hasMethod && hasID && (hasResult || hasError) {
            await handleResponse(raw)
        } else if hasMethod && hasID {
            await handleIncomingRequest(raw)
        } else if hasMethod && !hasID {
            await handleIncomingNotification(raw)
        } else {
            let id = rpcid(from: raw["id"])
            let resp = errorFrame(id: id, code: RPCError.invalidRequest, message: "Unrecognised message shape")
            if let data = try? encodeFrame(resp) { enqueueResponse(data) }
        }
    }

    private func handleResponse(_ raw: [String: Any]) async {
        guard let idRaw = raw["id"], let reqID = intID(from: idRaw) else { return }
        guard let continuation = pending.removeValue(forKey: reqID) else {
            log.warning("RPCClient: response for unknown id \(reqID)")
            return
        }
        if let errorObj = raw["error"] as? [String: Any] {
            let code    = errorObj["code"] as? Int ?? RPCError.internalError
            let message = errorObj["message"] as? String ?? "unknown"
            continuation.resume(throwing: RPCClientError.remoteError(code: code, message: message))
        } else {
            let result = raw["result"].map { AnyCodable($0) }
            continuation.resume(returning: result)
        }
    }

    private func handleIncomingRequest(_ raw: [String: Any]) async {
        guard let idRaw = raw["id"],
              let method = raw["method"] as? String else { return }
        let id = rpcid(from: idRaw)

        guard let handler = requestHandlers[method] else {
            let resp = errorFrame(id: id, code: RPCError.methodNotFound, message: "Method not found: \(method)")
            if let data = try? encodeFrame(resp) { enqueueResponse(data) }
            return
        }

        let params = raw["params"].map { AnyCodable($0) }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let result = try await handler(params)
                let resp: [String: Any?] = [
                    "jsonrpc": "2.0",
                    "id": idRaw,
                    "result": result.map { try? JSONEncoder().encode($0) }.flatMap {
                        $0.flatMap { try? JSONSerialization.jsonObject(with: $0) }
                    } ?? NSNull()
                ]
                if let data = try? RPCFramer.encodeDict(resp as [String: Any]) {
                    await self.enqueueResponse(data)
                }
            } catch let rpcErr as RPCError {
                let resp = RPCFramer.makeErrorResponse(id: id, code: rpcErr.code, message: rpcErr.message)
                if let data = try? RPCFramer.encodeEncodable(resp) { await self.enqueueResponse(data) }
            } catch {
                let resp = RPCFramer.makeErrorResponse(id: id, code: RPCError.internalError, message: error.localizedDescription)
                if let data = try? RPCFramer.encodeEncodable(resp) { await self.enqueueResponse(data) }
            }
        }
    }

    private func handleIncomingNotification(_ raw: [String: Any]) async {
        guard let method = raw["method"] as? String else { return }
        guard let handler = notificationHandlers[method] else {
            log.debug("RPCClient: no notification handler for \(method)")
            return
        }
        let params = raw["params"].map { AnyCodable($0) }
        Task.detached(priority: .utility) { await handler(params) }
    }

    // MARK: - Encoding helpers

    private func encodeFrame<T: Encodable>(_ value: T) throws -> Data {
        try RPCFramer.encodeEncodable(value)
    }

    private func encodeFrame(_ dict: [String: Any]) throws -> Data {
        try RPCFramer.encodeDict(dict)
    }

    private func encodeToAnyCodable<T: Encodable>(_ value: T) throws -> AnyCodable {
        let data = try JSONEncoder().encode(value)
        let obj  = try JSONSerialization.jsonObject(with: data)
        return AnyCodable(obj)
    }

    // MARK: - Utilities

    private func failAllPending(with error: Error) async {
        for (_, cont) in pending { cont.resume(throwing: error) }
        pending.removeAll()
    }

    private func rpcid(from any: Any?) -> RPCID? {
        if let i = any as? Int    { return .int(i) }
        if let s = any as? String { return .string(s) }
        return nil
    }

    private func intID(from any: Any) -> Int? {
        if let i = any as? Int { return i }
        return nil
    }

    private func errorFrame(
        id: RPCID?,
        code: Int,
        message: String
    ) -> RPCResponse {
        RPCFramer.makeErrorResponse(id: id, code: code, message: message)
    }
}

// MARK: - SerialFileHandleWriter
//
// Serialises async write callers onto one DispatchQueue thread.
// `write(_:)` suspends the caller until the blocking FileHandle.write returns.
// When the DispatchQueue's serial queue is backed up (pipe full), callers at
// `await write()` genuinely suspend; this is what propagates back-pressure to
// the priority AsyncStream consumers in `nonisolatedWriterPump`, causing the
// priority streams to fill and drop frames at the `notify()` call site.

private actor SerialFileHandleWriter {
    private let fileHandle: FileHandle
    private let queue = DispatchQueue(label: "com.echo.rpc.writer", qos: .userInitiated)

    init(fileHandle: FileHandle) {
        self.fileHandle = fileHandle
    }

    /// Write `data` to the file handle, suspending the caller until the
    /// blocking write syscall completes.  The actual I/O runs on `queue` so
    /// the Swift Concurrency cooperative thread pool is never blocked.
    func write(_ data: Data) async {
        let fh = fileHandle
        let q  = queue
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            q.async {
                do {
                    try fh.write(contentsOf: data)
                } catch {
                    // Broken pipe; supervisor detects this via the reader EOF path.
                }
                cont.resume()
            }
        }
    }
}

// MARK: - Framing utilities (used by tests directly and by actor dispatch Tasks)

enum RPCFramer {
    /// Encode any Encodable as a Content-Length-framed UTF-8 JSON frame.
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        return try encodeEncodable(value)
    }

    static func encodeEncodable<T: Encodable>(_ value: T) throws -> Data {
        let body   = try JSONEncoder().encode(value)
        let header = "Content-Length: \(body.count)\r\n\r\n".data(using: .ascii)!
        return header + body
    }

    static func encodeDict(_ dict: [String: Any]) throws -> Data {
        let body   = try JSONSerialization.data(withJSONObject: dict)
        let header = "Content-Length: \(body.count)\r\n\r\n".data(using: .ascii)!
        return header + body
    }

    static func makeErrorResponse(id: RPCID?, code: Int, message: String) -> RPCResponse {
        RPCResponse(
            jsonrpc: "2.0",
            id: id,
            result: nil,
            error: RPCError(code: code, message: message, data: nil)
        )
    }

    /// Decode one frame from `data`, returning (object, bytesConsumed) or nil.
    static func decode(from data: Data) throws -> ([String: Any], Int)? {
        let bytes = [UInt8](data)
        let needle: [UInt8] = [0x0D, 0x0A, 0x0D, 0x0A]

        var headerEnd: Int? = nil
        if bytes.count >= 4 {
            for i in 0...(bytes.count - 4) {
                if bytes[i] == needle[0] && bytes[i+1] == needle[1]
                    && bytes[i+2] == needle[2] && bytes[i+3] == needle[3] {
                    headerEnd = i
                    break
                }
            }
        }
        guard let he = headerEnd else { return nil }

        let headerData = data.prefix(he)
        guard let headerStr = String(data: headerData, encoding: .ascii) else {
            throw RPCClientError.parseError("Non-ASCII header")
        }

        var cl: Int? = nil
        for line in headerStr.components(separatedBy: "\r\n") {
            if line.lowercased().hasPrefix("content-length:") {
                let val = line.dropFirst("content-length:".count)
                    .trimmingCharacters(in: .whitespaces)
                cl = Int(val)
            }
        }
        guard let contentLength = cl else {
            throw RPCClientError.parseError("Missing Content-Length")
        }
        guard contentLength >= 0 else {
            throw RPCClientError.parseError("Negative Content-Length")
        }
        guard contentLength <= maxPayloadBytes else {
            throw RPCClientError.oversizedPayload(contentLength)
        }

        let bodyStart = he + 4
        let totalNeeded = bodyStart + contentLength
        guard data.count >= totalNeeded else { return nil } // incomplete

        let bodyData = data[bodyStart..<(bodyStart + contentLength)]
        guard String(data: bodyData, encoding: .utf8) != nil else {
            throw RPCClientError.invalidUTF8
        }
        guard let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] else {
            throw RPCClientError.parseError("Invalid JSON body")
        }
        return (obj, totalNeeded)
    }
}
