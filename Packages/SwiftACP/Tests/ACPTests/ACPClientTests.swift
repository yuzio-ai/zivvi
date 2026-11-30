import ACP
import Foundation
import XCTest

final class ACPClientTests: XCTestCase, @unchecked Sendable {
    func testInitializeOnceAndOpenTwoSessionsOnOneTransport() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        XCTAssertThrowsError(try client.start(.newSession(cwd: "/one"))) {
            XCTAssertEqual($0 as? ACPClientError, .initializationRequired)
        }

        let handshake = Task { try await client.initialize(info: .init(name: "test", version: "1")) }
        let initialize = try transport.nextWrite()
        XCTAssertEqual(initialize["method"] as? String, "initialize")
        XCTAssertEqual((initialize["params"] as? JSONRecord)?["protocolVersion"] as? Int, 1)
        try transport.result(for: initialize, ["protocolVersion": 1, "agentCapabilities": ["sessionCapabilities": ["close": [:]]]])
        let result = try await handshake.value
        XCTAssertTrue(result.agentCapabilities.sessions.contains("close"))
        XCTAssertThrowsError(try client.initializeResponse(info: .init(name: "test"), capabilities: [:])) {
            XCTAssertEqual($0 as? ACPClientError, .initializeAlreadyAttempted)
        }
        XCTAssertThrowsError(try client.start(.listSessions(cwd: "/one"))) {
            XCTAssertEqual($0 as? ACPClientError, .capabilityUnavailable("list"))
        }
        XCTAssertThrowsError(try client.start(.init(method: "session/delete"))) {
            XCTAssertEqual($0 as? ACPClientError, .capabilityUnavailable("delete"))
        }

        let a = try client.start(.newSession(cwd: "/one"))
        let b = try client.start(.newSession(cwd: "/two"))
        let newA = try transport.nextWrite()
        let newB = try transport.nextWrite()
        XCTAssertEqual((newA["params"] as? JSONRecord)?["cwd"] as? String, "/one")
        XCTAssertEqual((newB["params"] as? JSONRecord)?["cwd"] as? String, "/two")
        try transport.result(for: newB, ["sessionId": "B"])
        try transport.result(for: newA, ["sessionId": "A"])
        let responseA = try await client.rpc.awaitResponse(id: a)
        let responseB = try await client.rpc.awaitResponse(id: b)
        XCTAssertEqual(responseA.resultRecord?["sessionId"] as? String, "A")
        XCTAssertEqual(responseB.resultRecord?["sessionId"] as? String, "B")

        let prompt = try await client.startPrompt(sessionID: "B", content: [["type": "text", "text": "input"]])
        let promptFrame = try transport.nextWrite()
        let close = try client.start(.closeSession(id: "A"))
        let closeFrame = try transport.nextWrite()
        XCTAssertEqual(closeFrame["method"] as? String, "session/close")
        XCTAssertEqual((closeFrame["params"] as? JSONRecord)?["sessionId"] as? String, "A")
        try transport.result(for: closeFrame, [:])
        _ = try await client.rpc.awaitResponse(id: close)
        XCTAssertTrue(client.rpc.hasPendingRequest(prompt.requestID))
        try client.cancelPrompt(sessionID: "B")
        let cancel = try transport.nextWrite()
        XCTAssertEqual(cancel["method"] as? String, "session/cancel")
        XCTAssertNil(cancel["id"])
        try transport.result(for: promptFrame, ["stopReason": "cancelled"])
        let promptResult = try await prompt.result()
        XCTAssertEqual(promptResult.stopReason, .cancelled)
    }

    func testVersionMismatchDoesNotUnlockSessionRequests() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let handshake = Task { try await client.initialize(info: .init(name: "test", version: "1")) }
        try transport.result(for: transport.nextWrite(), ["protocolVersion": 2])
        do {
            _ = try await handshake.value
            XCTFail("Expected unsupported version")
        } catch {
            XCTAssertEqual(error as? ACPClientError, .unsupportedVersion(2))
        }
        XCTAssertThrowsError(try client.start(.newSession(cwd: "/one"))) {
            XCTAssertEqual($0 as? ACPClientError, .initializationRequired)
        }
    }

    func testAsyncConsumerPullsBoundedQueueInOrderAndResponsesStaySeparate() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport, maximumQueueCount: 2)
        defer { rpc.close() }
        let id = try rpc.sendRequest(method: "session/prompt")
        _ = try transport.nextWrite()
        try transport.emit([
            ["jsonrpc": "2.0", "method": "session/update", "params": ["seq": 1]],
            ["jsonrpc": "2.0", "method": "session/update", "params": ["seq": 2]],
            ["jsonrpc": "2.0", "id": id.jsonValue, "result": [:]],
            ["jsonrpc": "2.0", "method": "session/update", "params": ["seq": 3]]
        ])
        let response = try await rpc.awaitResponse(id: id, timeout: 2)
        XCTAssertEqual(rpc.bufferStatus.inbound, 2)
        var inbound = rpc.inboundStream().makeAsyncIterator()
        for expected in 1...3 {
            guard case .notification(let update) = await inbound.next() else {
                return XCTFail("Expected session update")
            }
            XCTAssertEqual(update.params["seq"] as? Int, expected)
            XCTAssertEqual(update.receiveOrder < response.receiveOrder, expected < 3)
        }
        transport.close()
        let end = await inbound.next()
        XCTAssertNil(end)
    }

    func testCancelledInboundWaitLeavesTheNextFrameForAnotherConsumer() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let first = Task {
            var messages = rpc.inboundStream().makeAsyncIterator()
            return await messages.next()
        }
        first.cancel()
        let abandoned = await first.value
        XCTAssertNil(abandoned)

        try transport.emit([["jsonrpc": "2.0", "method": "session/update", "params": ["seq": 1]]])
        var messages = rpc.inboundStream().makeAsyncIterator()
        guard case .notification(let update)? = await messages.next() else {
            return XCTFail("Expected the next inbound frame")
        }
        XCTAssertEqual(update.params["seq"] as? Int, 1)
        rpc.close()
        let ended = await messages.next()
        XCTAssertNil(ended)
    }

    func testAsyncCancellationIgnoresLateResponseAndEOFFailsOtherWaiters() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let cancelledID = try rpc.sendRequest(method: "session/list")
        let cancelledFrame = try transport.nextWrite()
        let pendingID = try rpc.sendRequest(method: "session/new")
        _ = try transport.nextWrite()
        let cancelled = Task { try await rpc.awaitResponse(id: cancelledID, notifyPeerOnCancel: true) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Expected cancellation")
        } catch is CancellationError { }
        let notification = try transport.nextWrite()
        XCTAssertEqual(notification["method"] as? String, "$/cancel_request")
        XCTAssertEqual(JSONRPCID(jsonValue: (notification["params"] as? JSONRecord)?["requestId"]), cancelledID)
        try transport.result(for: cancelledFrame, [:])
        transport.close()
        do {
            _ = try await rpc.awaitResponse(id: pendingID)
            XCTFail("Expected EOF")
        } catch {
            XCTAssertEqual(String(describing: error), "Protocol EOF before expected response")
        }
        XCTAssertEqual(rpc.bufferStatus.pendingRequests, 0)
    }

    func testTaskCancellationReturnsBeforeBackpressuredPeerNotification() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer {
            transport.pauseWrites(false)
            rpc.close()
        }
        let id = try rpc.sendRequest(method: "session/list")
        _ = try transport.nextWrite()
        transport.pauseWrites(true)

        let waiterFinished = XCTestExpectation(description: "Canceled response waiter finished")
        let waiter = Task {
            defer { waiterFinished.fulfill() }
            do {
                _ = try await rpc.awaitResponse(id: id, notifyPeerOnCancel: true)
                XCTFail("Expected local cancellation")
            } catch is CancellationError {} catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
        let cancelReturned = XCTestExpectation(description: "Task.cancel returned")
        DispatchQueue.global().async {
            waiter.cancel()
            cancelReturned.fulfill()
        }
        await fulfillment(of: [cancelReturned, waiterFinished], timeout: 2)
        XCTAssertTrue(transport.waitForPausedWrite())
        transport.pauseWrites(false)
        let notification = try transport.nextWrite()
        XCTAssertEqual(notification["method"] as? String, "$/cancel_request")
        XCTAssertEqual(JSONRPCID(jsonValue: (notification["params"] as? JSONRecord)?["requestId"]), id)
        await waiter.value
    }

    func testCancelledAsyncSubmissionDoesNotWriteItsFirstByte() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let handshake = Task { try await client.initialize(info: .init(name: "test", version: "1")) }
        try transport.result(for: transport.nextWrite(), ["protocolVersion": 1])
        _ = try await handshake.value

        transport.pauseWrites(true)
        let cancelled = Task { try await client.call(.newSession(cwd: "/cancelled")) }
        XCTAssertTrue(transport.waitForPausedWrite())
        cancelled.cancel()
        transport.pauseWrites(false)
        do {
            _ = try await cancelled.value
            XCTFail("Expected cancellation at write admission")
        } catch is CancellationError { }
        XCTAssertEqual(client.rpc.bufferStatus.pendingRequests, 0)

        let next = Task { try await client.call(.newSession(cwd: "/next")) }
        let sent = try transport.nextWrite()
        XCTAssertEqual((sent["params"] as? JSONRecord)?["cwd"] as? String, "/next")
        try transport.result(for: sent, ["sessionId": "next"])
        let response = try await next.value
        XCTAssertEqual(response.resultRecord?["sessionId"] as? String, "next")
    }

    func testExplicitPendingIDDoesNotCollideAndFirstResponseWins() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let explicit = try rpc.sendRequest(id: .int(1), method: "session/new")
        let automatic = try rpc.sendRequest(method: "session/new")
        XCTAssertNotEqual(explicit, automatic)
        _ = try transport.nextWrite()
        _ = try transport.nextWrite()
        try transport.emit([
            ["jsonrpc": "2.0", "id": explicit.jsonValue, "result": ["sessionId": "original"]],
            ["jsonrpc": "2.0", "id": explicit.jsonValue, "result": ["sessionId": "duplicate"]],
            ["jsonrpc": "2.0", "id": automatic.jsonValue, "result": ["sessionId": "other"]]
        ])
        let other = try await rpc.awaitResponse(id: automatic)
        let first = try await rpc.awaitResponse(id: explicit)
        XCTAssertEqual(other.resultRecord?["sessionId"] as? String, "other")
        XCTAssertEqual(first.resultRecord?["sessionId"] as? String, "original")
    }

    func testRejectedResponseWaitersLeaveTheOriginalWaitInstalled() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let id = try rpc.sendRequest(method: "session/prompt")
        let frame = try transport.nextWrite()
        let received = XCTestExpectation(description: "Original response waiter")
        rpc.onResponse(id: id) { result in
            XCTAssertEqual(try? result.get().resultRecord?["stopReason"] as? String, "end_turn")
            received.fulfill()
        }

        XCTAssertThrowsError(try rpc.waitResponse(id: id, timeout: 0)) { error in
            XCTAssertEqual(String(describing: error), "A response waiter is already registered")
        }
        let duplicate = Task { try await rpc.awaitResponse(id: id, timeout: 0, notifyPeerOnCancel: true) }
        duplicate.cancel()
        do {
            _ = try await duplicate.value
            XCTFail("Expected duplicate waiter rejection")
        } catch {
            XCTAssertEqual(String(describing: error), "A response waiter is already registered")
        }
        XCTAssertTrue(rpc.hasPendingRequest(id))
        try transport.result(for: frame, ["stopReason": "end_turn"])
        await fulfillment(of: [received], timeout: 2)
    }

    func testRejectedWriteCompletesTheCallbackRegisteredBeforeSubmission() async {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }

        let completed = XCTestExpectation(description: "Response waiter sees the admission error")
        let rejected = JSONRPCConnectionError.failure("Test write rejected")
        XCTAssertThrowsError(try rpc.sendRequest(method: "session/prompt", writeGate: { _ in throw rejected }) { id in
            rpc.onResponse(id: id) { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(String(describing: error), String(describing: rejected))
                } else {
                    XCTFail("Expected the write admission error")
                }
                completed.fulfill()
            }
        }) { error in
            XCTAssertEqual(String(describing: error), String(describing: rejected))
        }
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(rpc.bufferStatus.pendingRequests, 0)
    }

    func testSynchronousWaitChecksItsDeadlineHookBeforeTakingABufferedResponse() throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let first = try rpc.sendRequest(method: "initialize")
        let firstFrame = try transport.nextWrite()
        let barrier = try rpc.sendRequest(method: "session/new")
        let barrierFrame = try transport.nextWrite()
        try transport.result(for: firstFrame, [:])
        try transport.result(for: barrierFrame, [:])
        _ = try rpc.waitResponse(id: barrier)

        var checked = false
        _ = try rpc.waitResponse(id: first, extendingDeadline: {
            checked = true
            return nil
        })
        XCTAssertTrue(checked)
    }

    func testCancelledExplicitIDCannotBeUsedByTheNextRequest() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let abandoned = try rpc.sendRequest(id: .int(1), method: "session/new")
        let abandonedFrame = try transport.nextWrite()
        XCTAssertTrue(rpc.cancelPendingRequest(abandoned))
        let newID = try rpc.sendRequest(method: "session/new")
        let newFrame = try transport.nextWrite()
        XCTAssertNotEqual(abandoned, newID)
        XCTAssertThrowsError(try rpc.sendRequest(id: abandoned, method: "session/new"))
        try transport.result(for: abandonedFrame, ["sessionId": "abandoned"])
        try transport.result(for: newFrame, ["sessionId": "new"])
        let response = try await rpc.awaitResponse(id: newID)
        XCTAssertEqual(response.resultRecord?["sessionId"] as? String, "new")
    }

    func testInjectedTransportCannotBypassFrameLimit() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport, maximumRecordBytes: 64)
        defer { rpc.close() }
        let id = try rpc.sendRequest(method: "session/new")
        try transport.result(for: transport.nextWrite(), ["oversized": String(repeating: "x", count: 64)])
        do {
            _ = try await rpc.awaitResponse(id: id)
            XCTFail("Expected a frame size error")
        } catch {
            XCTAssertEqual(String(describing: error), "Protocol frame batch exceeds size limit")
        }
    }

    func testUnhandledRequestsDenySensitiveOperationsAndEchoIDs() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let consumer = Task { try await client.receive(onNotification: { _ in }) }
        try transport.emit([
            ["jsonrpc": "2.0", "id": "1", "method": "session/request_permission"],
            ["jsonrpc": "2.0", "id": 1, "method": "terminal/create"],
            ["jsonrpc": "2.0", "id": 2, "method": "elicitation/create"]
        ])
        let denied = try transport.nextWrite()
        let terminal = try transport.nextWrite()
        let elicitation = try transport.nextWrite()
        XCTAssertEqual(JSONRPCID(jsonValue: denied["id"]), .string("1"))
        XCTAssertEqual((denied["result"] as? [String: [String: String]])?["outcome"]?["outcome"], "cancelled")
        XCTAssertEqual(JSONRPCID(jsonValue: terminal["id"]), .int(1))
        XCTAssertEqual((terminal["error"] as? JSONRecord)?["code"] as? Int, -32601)
        XCTAssertEqual((elicitation["result"] as? [String: String])?["action"], "decline")
        transport.close()
        try await consumer.value
    }
}

private final class TestTransport: ACPTransport, @unchecked Sendable {
    private let condition = NSCondition()
    private var incoming: [[Data]] = []
    private var outgoing: [Data] = []
    private var closed = false

    private var writesPaused = false
    private var waitingToWrite = false

    func pauseWrites(_ paused: Bool) {
        condition.withLock {
            writesPaused = paused
            condition.broadcast()
        }
    }

    func waitForPausedWrite() -> Bool {
        condition.withLock {
            let deadline = Date().addingTimeInterval(2)
            while !waitingToWrite && Date() < deadline { condition.wait(until: deadline) }
            return waitingToWrite
        }
    }

    func readFrames(deliver: ([Data]) throws -> Void) throws {
        while let batch = takeBatch() { try deliver(batch) }
    }

    private func takeBatch() -> [Data]? {
        condition.withLock {
            while incoming.isEmpty && !closed { condition.wait() }
            return incoming.isEmpty ? nil : incoming.removeFirst()
        }
    }

    func write(_ frame: Data, admitting gate: ACPWriteGate?, isEnding: () -> Bool) throws {
        try condition.withLock {
            if writesPaused {
                waitingToWrite = true
                condition.broadcast()
                while writesPaused && !closed { condition.wait() }
                waitingToWrite = false
            }
            guard !closed, !isEnding() else {
                throw JSONRPCConnectionError.failure("Connection is closing")
            }
            let send = {
                self.outgoing.append(frame)
                self.condition.broadcast()
            }
            if let gate { try gate(send) }
            else { send() }
        }
    }

    func emit(_ frames: [JSONRecord]) throws {
        let frames = try frames.map { try JSONSerialization.data(withJSONObject: $0) }
        condition.withLock {
            incoming.append(frames)
            condition.broadcast()
        }
    }

    func result(for request: JSONRecord, _ value: JSONRecord) throws {
        try emit([["jsonrpc": "2.0", "id": try XCTUnwrap(request["id"]), "result": value]])
    }

    func nextWrite() throws -> JSONRecord {
        let data = condition.withLock {
            let deadline = Date().addingTimeInterval(2)
            while outgoing.isEmpty, !closed, Date() < deadline { condition.wait(until: deadline) }
            return outgoing.isEmpty ? nil : outgoing.removeFirst()
        }
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? JSONRecord)
    }

    func close() {
        condition.withLock {
            closed = true
            condition.broadcast()
        }
    }
}
