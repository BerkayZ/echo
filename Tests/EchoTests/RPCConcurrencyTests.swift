/// Tests/EchoTests/RPCConcurrencyTests.swift
/// Bidirectional concurrency: 100 concurrent requests, no deadlock,
/// correct response-id correlation.
///
/// Design: uses a pure in-memory MockPeer that implements the same framing
/// logic as the real RPCClient but through AsyncStream channels, avoiding the
/// need for OS-level Pipe file handles (which block on availableData).

import XCTest
@testable import Echo

// MARK: - MockPeer
//
// An in-memory bidirectional JSON-RPC peer.  Two MockPeers are connected by
// crossing their (reader, writer) AsyncStream pairs.  All communication is
// pure in-memory; no OS pipes, no blocking reads.

actor MockPeer {

    private let log = EchoLogger.brain

    // --- ID sequencing ---
    private var nextID: Int = 1
    private var pending: [Int: CheckedContinuation<AnyCodable?, Error>] = [:]

    // --- Handlers ---
    private var requestHandlers:      [String: RPCRequestHandler]      = [:]
    private var notificationHandlers: [String: RPCNotificationHandler] = [:]

    // --- Transport (set by connect) ---
    private var outbox: AsyncStream<Data>.Continuation?

    // Connect this peer's outbox to the remote peer's inbox.
    func connect(outbox: AsyncStream<Data>.Continuation) {
        self.outbox = outbox
    }

    // Register handlers
    func onRequest(_ method: String, handler: @escaping RPCRequestHandler) {
        requestHandlers[method] = handler
    }
    func onNotification(_ method: String, handler: @escaping RPCNotificationHandler) {
        notificationHandlers[method] = handler
    }

    // Send a request, await response.
    func call(_ method: String, params: AnyCodable? = nil) async throws -> AnyCodable? {
        let reqID = nextID
        nextID += 1

        let msg = RPCRequest(id: .int(reqID), method: method, params: params)
        guard let data = try? RPCFramer.encodeEncodable(msg) else {
            throw RPCClientError.parseError("encode failed")
        }

        return try await withCheckedThrowingContinuation { cont in
            pending[reqID] = cont
            outbox?.yield(data)
        }
    }

    // Send a notification (fire-and-forget). async to satisfy actor isolation.
    func notify(_ method: String, params: AnyCodable? = nil) async {
        let n = RPCNotification(method: method, params: params)
        guard let data = try? RPCFramer.encodeEncodable(n) else { return }
        outbox?.yield(data)
    }

    // Feed an incoming frame (called by the inbox pump).
    func receiveFrame(_ data: Data) async {
        guard let (obj, _) = try? RPCFramer.decode(from: data) else { return }

        let hasMethod = obj["method"] != nil
        let hasID     = obj["id"] != nil
        let hasResult = obj["result"] != nil
        let hasError  = obj["error"] != nil

        if !hasMethod && hasID && (hasResult || hasError) {
            await handleResponse(obj)
        } else if hasMethod && hasID {
            await handleRequest(obj)
        } else if hasMethod && !hasID {
            await handleNotification(obj)
        }
    }

    private func handleResponse(_ obj: [String: Any]) async {
        guard let idRaw = obj["id"] as? Int else { return }
        guard let cont = pending.removeValue(forKey: idRaw) else { return }
        if let errorObj = obj["error"] as? [String: Any] {
            let code = errorObj["code"] as? Int ?? RPCError.internalError
            let msg  = errorObj["message"] as? String ?? "error"
            cont.resume(throwing: RPCClientError.remoteError(code: code, message: msg))
        } else {
            let result = obj["result"].map { AnyCodable($0) }
            cont.resume(returning: result)
        }
    }

    private func handleRequest(_ obj: [String: Any]) async {
        guard let idRaw = obj["id"],
              let method = obj["method"] as? String else { return }

        guard let handler = requestHandlers[method] else {
            let resp = RPCFramer.makeErrorResponse(id: nil, code: RPCError.methodNotFound,
                                                    message: "Method not found: \(method)")
            if let data = try? RPCFramer.encodeEncodable(resp) { outbox?.yield(data) }
            return
        }

        let params = obj["params"].map { AnyCodable($0) }

        // Dispatch to a Task so bidirectional calls don't deadlock
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await handler(params)
                let idKey: Any = (idRaw as? Int) ?? (idRaw as? String) ?? NSNull()
                let resultJSON: Any = result.map { $0.jsonCompatible } ?? NSNull()
                let respMsg: [String: Any] = [
                    "jsonrpc": "2.0",
                    "id": idKey,
                    "result": resultJSON
                ]
                if let data = try? RPCFramer.encodeDict(respMsg) {
                    await self.yieldToOutbox(data)
                }
            } catch {
                let resp = RPCFramer.makeErrorResponse(id: nil, code: RPCError.internalError,
                                                       message: error.localizedDescription)
                if let data = try? RPCFramer.encodeEncodable(resp) {
                    await self.yieldToOutbox(data)
                }
            }
        }
    }

    private func handleNotification(_ obj: [String: Any]) async {
        guard let method = obj["method"] as? String else { return }
        guard let handler = notificationHandlers[method] else { return }
        let params = obj["params"].map { AnyCodable($0) }
        Task { await handler(params) }
    }

    func yieldToOutbox(_ data: Data) {
        outbox?.yield(data)
    }
}

// MARK: - ConnectedPeerPair

/// Creates two MockPeers with crossed streams and starts inbox pumps.
struct ConnectedPeerPair {
    let a: MockPeer
    let b: MockPeer
    let pumps: [Task<Void, Never>]

    static func make() async -> ConnectedPeerPair {
        let peerA = MockPeer()
        let peerB = MockPeer()

        var contA: AsyncStream<Data>.Continuation!
        var contB: AsyncStream<Data>.Continuation!
        let streamA = AsyncStream<Data> { contA = $0 }  // A writes here
        let streamB = AsyncStream<Data> { contB = $0 }  // B writes here

        // Wire the continuations before starting pump tasks
        await peerA.connect(outbox: contA)
        await peerB.connect(outbox: contB)

        // Cross-connect: A's outbox → B reads it; B's outbox → A reads it
        let pumpAtoB = Task.detached(priority: .userInitiated) {
            for await frame in streamA {
                await peerB.receiveFrame(frame)
            }
        }
        let pumpBtoA = Task.detached(priority: .userInitiated) {
            for await frame in streamB {
                await peerA.receiveFrame(frame)
            }
        }

        return ConnectedPeerPair(a: peerA, b: peerB, pumps: [pumpAtoB, pumpBtoA])
    }

    func tearDown() {
        for p in pumps { p.cancel() }
    }
}

// MARK: - Tests

final class RPCConcurrencyTests: XCTestCase {

    // MARK: - 100 concurrent requests

    func testHundredConcurrentRequests() async throws {
        let pair = await ConnectedPeerPair.make()
        defer { pair.tearDown() }

        // Give Task connections time to settle
        // Register echo handler on B
        await pair.b.onRequest("ping") { _ in
            AnyCodable(["pong": AnyCodable(true)] as [String: AnyCodable])
        }

        // Fire 100 concurrent pings from A to B
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<100 {
                group.addTask {
                    let result = try await pair.a.call("ping")
                    let pong = (result?.dictionaryValue?["pong"])?.boolValue ?? false
                    return pong
                }
            }
            var count = 0
            for try await pong in group {
                XCTAssertTrue(pong, "Expected pong=true")
                count += 1
            }
            XCTAssertEqual(count, 100, "Expected 100 responses, got \(count)")
        }
    }

    // MARK: - Bidirectional: A calls B; B calls A while handling A's request

    func testBidirectionalConcurrency() async throws {
        let pair = await ConnectedPeerPair.make()
        defer { pair.tearDown() }

        let callbackCount = ActorCounter()

        // A handles "callback" requests from B
        await pair.a.onRequest("callback") { _ in
            await callbackCount.increment()
            return AnyCodable(["ack": AnyCodable(true)] as [String: AnyCodable])
        }

        // B handles "ping" by calling back into A
        let peerB = pair.b
        await pair.b.onRequest("ping") { _ in
            let ack = try await peerB.call("callback")
            let ackVal = (ack?.dictionaryValue?["ack"])?.boolValue ?? false
            return AnyCodable(["pong": AnyCodable(ackVal)] as [String: AnyCodable])
        }

        // A calls B's ping
        let result = try await pair.a.call("ping")
        XCTAssertEqual((result?.dictionaryValue?["pong"])?.boolValue, true)

        let count = await callbackCount.value
        XCTAssertEqual(count, 1)
    }

    // MARK: - No deadlock under concurrent request+notification mix

    func testNoConcurrentDeadlock() async throws {
        let pair = await ConnectedPeerPair.make()
        defer { pair.tearDown() }

        await pair.b.onRequest("ping") { _ in
            AnyCodable(["pong": AnyCodable(true)] as [String: AnyCodable])
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<100 {
                group.addTask {
                    let result = try await pair.a.call("ping")
                    XCTAssertNotNil(result)
                    if i % 5 == 0 {
                        await pair.a.notify("event.app_focused", params: AnyCodable(
                            ["bundle_id": AnyCodable("com.test"),
                             "app_name": AnyCodable("Test")] as [String: AnyCodable]
                        ))
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    // MARK: - Response correlates to correct request id

    func testResponseIDCorrelation() async throws {
        let pair = await ConnectedPeerPair.make()
        defer { pair.tearDown() }

        // Echo handler on B
        await pair.b.onRequest("echo") { params in
            return params  // echo back the params
        }

        let payloads: [AnyCodable] = (0..<50).map { i in
            AnyCodable(["seq": AnyCodable(i)] as [String: AnyCodable])
        }

        try await withThrowingTaskGroup(of: Int?.self) { group in
            for payload in payloads {
                group.addTask {
                    let result = try await pair.a.call("echo", params: payload)
                    return (result?.dictionaryValue?["seq"])?.intValue
                }
            }
            var seqsSeen: Set<Int> = []
            for try await seq in group {
                if let s = seq { seqsSeen.insert(s) }
            }
            // Every sequence 0..<50 must have been seen
            XCTAssertEqual(seqsSeen.count, 50)
            for i in 0..<50 {
                XCTAssertTrue(seqsSeen.contains(i), "Missing seq \(i)")
            }
        }
    }

    // MARK: - Notification does not block pending responses

    func testNotificationDoesNotBlockResponse() async throws {
        let pair = await ConnectedPeerPair.make()
        defer { pair.tearDown() }

        await pair.b.onRequest("ping") { _ in
            AnyCodable(["pong": AnyCodable(true)] as [String: AnyCodable])
        }

        // Fire notifications and requests concurrently
        let notifTask = Task {
            for _ in 0..<50 {
                await pair.a.notify("event.user_idle", params: AnyCodable(
                    ["idle_for_ms": AnyCodable(1000)] as [String: AnyCodable]
                ))
            }
        }
        let result = try await pair.a.call("ping")
        await notifTask.value
        XCTAssertEqual((result?.dictionaryValue?["pong"])?.boolValue, true)
    }
}

// MARK: - Actor counter helper

private actor ActorCounter {
    private(set) var value: Int = 0
    func increment() { value += 1 }
}
