import ACP
import Foundation
import XCTest

final class ACPClientTests: XCTestCase, @unchecked Sendable {
    func testConfigurationSnapshotsSkipUnsupportedMalformedAndDuplicateEntries() throws {
        let option: JSONRecord = ["value": "model-a", "name": "Model A"]
        let select: JSONRecord = [
            "id": "model", "name": "Model", "type": "select", "currentValue": "model-a", "options": [option],
        ]
        let unsupported: JSONRecord = [
            "id": "other", "name": "Other", "type": "future", "currentValue": "model-a", "options": [option],
        ]
        XCTAssertEqual(ACPConfigOption.parseList([unsupported, select])?.map(\.id), ["model"])
        XCTAssertEqual(ACPConfigOption.parseList([unsupported]), [])
        XCTAssertEqual(ACPConfigOption.parseList([] as [JSONRecord]), [])

        var missingType = select
        missingType.removeValue(forKey: "type")
        var missingOptions = select
        missingOptions.removeValue(forKey: "options")
        XCTAssertEqual(ACPConfigOption.parseList([select, missingType, missingOptions, select])?.map(\.id), ["model"])
        var duplicateUnsupported = unsupported
        duplicateUnsupported["id"] = "model"
        XCTAssertEqual(ACPConfigOption.parseList([duplicateUnsupported, select])?.map(\.id), ["model"])

        var grouped = select
        let group: JSONRecord = ["group": "recommended", "name": "Recommended", "options": [option]]
        grouped["options"] = [group]
        let parsed = try XCTUnwrap(ACPConfigOption.parse(grouped)?.options.first)
        XCTAssertEqual(parsed.groupID, "recommended")
        XCTAssertEqual(parsed.groupName, "Recommended")

        grouped["options"] = [group, option]
        XCTAssertNil(ACPConfigOption.parse(grouped))
    }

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
        try transport.result(
            for: initialize, ["protocolVersion": 1, "agentCapabilities": ["sessionCapabilities": ["close": [:]]]])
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

    func testSynchronousVersionMismatchClosesTransportAndReturnsRawResponse() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let handshake = Task.detached {
            try client.initializeResponse(info: .init(name: "test", version: "1"), capabilities: [:])
        }
        try transport.result(for: transport.nextWrite(), ["protocolVersion": 2])
        let response = try await handshake.value
        XCTAssertEqual(response.resultRecord?["protocolVersion"] as? Int, 2)
        XCTAssertNil(client.initialization)
        XCTAssertTrue(transport.isClosed)
        XCTAssertThrowsError(try client.rpc.sendRequest(method: "_example/check"))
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
            ["jsonrpc": "2.0", "method": "session/update", "params": ["seq": 3]],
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
        } catch is CancellationError {}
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
        } catch is CancellationError {}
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
            ["jsonrpc": "2.0", "id": automatic.jsonValue, "result": ["sessionId": "other"]],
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
        XCTAssertThrowsError(
            try rpc.sendRequest(method: "session/prompt", writeGate: { _ in throw rejected }) { id in
                rpc.onResponse(id: id) { result in
                    if case .failure(let error) = result {
                        XCTAssertEqual(String(describing: error), String(describing: rejected))
                    } else {
                        XCTFail("Expected the write admission error")
                    }
                    completed.fulfill()
                }
            }
        ) { error in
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
        _ = try rpc.waitResponse(
            id: first,
            extendingDeadline: {
                checked = true
                return nil
            })
        XCTAssertTrue(checked)
    }

    func testSynchronousWaitResamplesAnExtensionAdmittedBeforeItsCutoff() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let id = try rpc.sendRequest(method: "session/new")
        let frame = try transport.nextWrite()
        let resampled = XCTestExpectation(description: "Resampled the deadline after the original cutoff")
        let waiting = Task.detached {
            var extensionDeadline: Date?
            var reportedResample = false
            return try rpc.waitResponse(id: id, timeout: 0.2) {
                if let extensionDeadline {
                    if !reportedResample {
                        reportedResample = true
                        resampled.fulfill()
                    }
                    return extensionDeadline
                }
                // Take the initial nil snapshot, grant the extension before the cutoff,
                // then hold the stale read until the original deadline has passed.
                extensionDeadline = Date().addingTimeInterval(3)
                Thread.sleep(forTimeInterval: 0.3)
                return nil
            }
        }
        await fulfillment(of: [resampled], timeout: 2)
        try transport.result(for: frame, ["sessionId": "extended"])
        let response = try await waiting.value
        XCTAssertEqual(response.resultRecord?["sessionId"] as? String, "extended")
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

    func testNullIDReverseRequestsEchoNullAndLeaveOtherRequestsPending() throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport, managesIncomingRequests: true)
        defer { client.close() }
        let pending = try client.rpc.sendRequest(method: "_example/forward")
        let original = try transport.nextWrite()

        let method = "_example/reverse"
        try transport.emit([["jsonrpc": "2.0", "method": method]])
        guard case .notification(let notice) = client.rpc.waitInbound(timeout: 2).messages.first else {
            return XCTFail("Expected an omitted ID to identify a notification")
        }
        XCTAssertEqual(notice.method, method)
        XCTAssertFalse(transport.hasQueuedWrites)

        for success in [true, false] {
            try transport.emit([["jsonrpc": "2.0", "id": NSNull(), "method": method]])
            guard case .request(let request) = client.rpc.waitInbound(timeout: 2).messages.first else {
                return XCTFail("Expected an explicit null ID to identify a request")
            }
            XCTAssertEqual(request.id, .null)
            if success {
                try client.respond(to: request, result: "ok")
            } else {
                try client.rejectUnhandled(request)
            }
            let reply = try transport.nextWrite()
            XCTAssertTrue(reply["id"] is NSNull)
            if success {
                XCTAssertEqual(reply["result"] as? String, "ok")
            } else {
                XCTAssertEqual((reply["error"] as? JSONRecord)?["code"] as? Int, -32601)
            }
            XCTAssertTrue(client.rpc.hasPendingRequest(pending))
        }
        try transport.result(for: original, ["ok": true])
        XCTAssertEqual(try client.rpc.waitResponse(id: pending).resultRecord?["ok"] as? Bool, true)
    }

    func testErrorWithNullIDMatchesAnExplicitlySentNullID() throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let id = try rpc.sendRequest(id: .null, method: "_example/request")
        XCTAssertTrue(try transport.nextWrite()["id"] is NSNull)
        try transport.emit([["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32601, "message": "Unavailable"]]])
        let response = try rpc.waitResponse(id: id)
        XCTAssertEqual(response.id, .null)
        XCTAssertEqual(response.error?.code, -32601)
        XCTAssertFalse(rpc.isTransportEnding)

        let unrelated = try rpc.sendRequest(method: "_example/unrelated")
        try transport.emit([["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]]])
        XCTAssertThrowsError(try rpc.waitResponse(id: unrelated)) {
            XCTAssertEqual(String(describing: $0), "JSON-RPC error -32700: Parse error")
        }
    }

    func testUncorrelatedNullIDErrorStillFailsPendingRequests() throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let id = try rpc.sendRequest(method: "_example/request")
        try transport.emit([["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]]])
        XCTAssertThrowsError(try rpc.waitResponse(id: id)) {
            XCTAssertEqual(String(describing: $0), "JSON-RPC error -32700: Parse error")
        }
    }

    func testInvalidRequestsReceiveErrorsWithoutDiscardingLaterFrames() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let pending = try rpc.sendRequest(method: "_example/pending")
        _ = try transport.nextWrite()
        let frames = [
            "{bad-json}", "[]", "true", #"{"jsonrpc":"2.0","method":0,"id":9}"#,
            #"{"jsonrpc":"2.0","method":"_example","params":true,"id":"bad"}"#,
            #"{"jsonrpc":"2.0","method":"_example","params":true}"#,
            #"{"jsonrpc":"2.0","id":\#(pending),"result":true}"#,
        ]
        transport.emitRaw(frames.map { Data($0.utf8) })
        for (code, id) in [
            (-32700, JSONRPCID.null), (-32600, .null), (-32600, .null), (-32600, .null), (-32602, .string("bad")),
        ] {
            let reply = try transport.nextWrite()
            XCTAssertEqual((reply["error"] as? JSONRecord)?["code"] as? Int, code)
            XCTAssertEqual(JSONRPCID(jsonValue: reply["id"]), id)
        }
        let response = try await rpc.awaitResponse(id: pending)
        XCTAssertEqual(response.receiveOrder, frames.count)
        XCTAssertEqual(response.result as? Bool, true)
        XCTAssertFalse(transport.hasQueuedWrites)
    }

    func testBadFrameAtEndOfReadBatchPreservesEarlierReplies() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let buffered = try rpc.sendRequest(method: "_example/buffered")
        let observed = try rpc.sendRequest(method: "_example/callback")
        let pending = try rpc.sendRequest(method: "_example/pending")
        let completed = expectation(description: "Valid response delivered to the registered callback")
        rpc.onResponse(id: observed) { result in
            XCTAssertEqual(try? result.get().receiveOrder, 2)
            completed.fulfill()
        }

        let replies = try [buffered, observed].map {
            try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": $0.jsonValue, "result": true])
        }
        transport.emitRaw(replies + [Data()])
        XCTAssertThrowsError(try rpc.waitResponse(id: pending)) {
            XCTAssertEqual(String(describing: $0), "Protocol frame batch exceeds size limit")
        }
        XCTAssertEqual(try rpc.waitResponse(id: buffered).receiveOrder, 1)
        await fulfillment(of: [completed], timeout: 2)
    }

    func testPeerCancellationRequiresARequestOnTheWire() throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let id = try rpc.sendRequest(
            method: "_example/graceful",
            register: { reserved in
                XCTAssertFalse(try rpc.requestCancellation(id: reserved))
                XCTAssertFalse(transport.hasQueuedWrites)
            })
        let original = try transport.nextWrite()
        XCTAssertEqual(original["method"] as? String, "_example/graceful")
        XCTAssertTrue(try rpc.requestCancellation(id: id))
        let cancellation = try transport.nextWrite()
        XCTAssertEqual(cancellation["method"] as? String, ACPProtocol.Method.cancelRequest)
        XCTAssertEqual(JSONRPCID(jsonValue: (cancellation["params"] as? JSONRecord)?["requestId"]), id)
        try transport.result(for: original, [:])
        _ = try rpc.waitResponse(id: id)

        XCTAssertThrowsError(
            try rpc.sendRequest(
                method: "_example/abandoned",
                register: { reserved in
                    XCTAssertTrue(rpc.cancelPendingRequest(reserved, notifyPeer: true))
                })
        ) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(transport.hasQueuedWrites)
    }

    func testExtensionsSendPositionalParametersAndPreserveNamedParameters() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let handshake = Task { try await client.initialize(info: .init(name: "test", version: "1")) }
        try transport.result(for: transport.nextWrite(), ["protocolVersion": 1])
        _ = try await handshake.value

        let running = Task {
            try await client.call(.init(method: "_example/lookup", positionalParams: ["one", 2, NSNull()]))
        }
        let frame = try transport.nextWrite()
        let values = try XCTUnwrap(frame["params"] as? [Any])
        XCTAssertEqual(values.count, 3)
        XCTAssertEqual(values.first as? String, "one")
        XCTAssertEqual(values.dropFirst().first as? Int, 2)
        XCTAssertTrue(values.last is NSNull)
        try transport.result(for: frame, ["ok": true])
        let result = try await running.value
        XCTAssertEqual(result.resultRecord?["ok"] as? Bool, true)

        let empty = try client.start(.init(method: "_example/empty", positionalParams: []))
        let emptyFrame = try transport.nextWrite()
        XCTAssertEqual((emptyFrame["params"] as? [Any])?.count, 0)
        try transport.result(for: emptyFrame, [:])
        _ = try client.rpc.waitResponse(id: empty)
        try client.rpc.sendNotification(method: "_example/notice", positionalParams: ["a", "b"])
        let notice = try transport.nextWrite()
        XCTAssertEqual(notice["params"] as? [String], ["a", "b"])
        XCTAssertNil(notice["id"])
        try client.rpc.sendNotification(method: "_example/named", params: ["key": "value"])
        XCTAssertEqual(try transport.nextWrite()["params"] as? [String: String], ["key": "value"])
    }

    func testUnhandledRequestsDenySensitiveOperationsAndEchoIDs() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let notified = expectation(description: "Extension notification delivered to the caller")
        let consumer = Task {
            try await client.receive(onNotification: { notification in
                XCTAssertEqual(notification.method, "_com.example/changed")
                XCTAssertEqual(notification.params["version"] as? Int, 2)
                notified.fulfill()
            })
        }
        try transport.emit([
            ["jsonrpc": "2.0", "id": "1", "method": "session/request_permission"],
            ["jsonrpc": "2.0", "id": 1, "method": "terminal/create"],
            ["jsonrpc": "2.0", "id": 2, "method": "elicitation/create"],
            ["jsonrpc": "2.0", "method": "_com.example/changed", "params": ["version": 2]],
            ["jsonrpc": "2.0", "id": "extension", "method": "_com.example/unknown"],
        ])
        // Capability errors can be sent before the consumer handles queued requests.
        let replies = try (0..<4).map { _ in try transport.nextWrite() }
        let denied = try XCTUnwrap(replies.first { JSONRPCID(jsonValue: $0["id"]) == .string("1") })
        let terminal = try XCTUnwrap(replies.first { JSONRPCID(jsonValue: $0["id"]) == .int(1) })
        let elicitation = try XCTUnwrap(replies.first { JSONRPCID(jsonValue: $0["id"]) == .int(2) })
        let unknown = try XCTUnwrap(replies.first { JSONRPCID(jsonValue: $0["id"]) == .string("extension") })
        XCTAssertEqual((denied["result"] as? [String: [String: String]])?["outcome"]?["outcome"], "cancelled")
        XCTAssertEqual((terminal["error"] as? JSONRecord)?["code"] as? Int, -32601)
        XCTAssertEqual((elicitation["error"] as? JSONRecord)?["code"] as? Int, -32602)
        XCTAssertEqual((unknown["error"] as? JSONRecord)?["code"] as? Int, -32601)
        XCTAssertEqual((unknown["error"] as? JSONRecord)?["message"] as? String, "Method not found")
        await fulfillment(of: [notified], timeout: 2)
        transport.close()
        try await consumer.value
    }

    func testCancelledRequestResponsePreservesIDAndUsesStandardError() throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        for id in [JSONRPCID.int(42), .string("42")] {
            try client.sendRequestCancelled(id: id)
            let reply = try transport.nextWrite()
            XCTAssertEqual(JSONRPCID(jsonValue: reply["id"]), id)
            XCTAssertEqual(Set(reply.keys), ["jsonrpc", "id", "error"])
            let error = try XCTUnwrap(reply["error"] as? JSONRecord)
            XCTAssertEqual(Set(error.keys), ["code", "message"])
            XCTAssertEqual(error["code"] as? Int, -32800)
            XCTAssertEqual(error["code"] as? Int, ACPProtocol.ErrorCode.requestCancelled)
            XCTAssertEqual(error["message"] as? String, "Request cancelled")
        }
    }

    func testExtensionExchangePreservesCapabilitiesAndUnknownError() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let capability = "com.example/workspace"
        let handshake = Task {
            try await client.initialize(
                info: .init(name: "test", version: "1"), capabilities: ["_meta": [capability: true]])
        }
        let initialize = try transport.nextWrite()
        let params = try XCTUnwrap(initialize["params"] as? JSONRecord)
        let advertised = try XCTUnwrap(params["clientCapabilities"] as? JSONRecord)
        XCTAssertEqual((advertised["_meta"] as? JSONRecord)?[capability] as? Bool, true)

        let capabilities: JSONRecord = [
            "_meta": [capability: true, "com.example/detail": ["tags": ["a"], "priority": NSNull()]],
            "futureCapability": [true, NSNull(), "value"] as [Any],
            "sessionCapabilities": [
                "_meta": ["com.example/close": true], "future": ["version": 2],
                "systemPrompt": ["mode": ["_meta": ["com.example/modes": true], "override": [:] as JSONRecord]],
            ],
            "promptCapabilities": ["image": true, "_meta": ["com.example/quality": "high"]],
        ]
        try transport.result(for: initialize, ["protocolVersion": 1, "agentCapabilities": capabilities])
        let negotiated = try await handshake.value.agentCapabilities
        XCTAssertEqual(negotiated.metadata?.record[capability] as? Bool, true)
        XCTAssertEqual(negotiated.rawCapabilities, ACPWireObject(capabilities))
        XCTAssertEqual(client.initialization?.agentCapabilities.rawCapabilities, negotiated.rawCapabilities)
        XCTAssertTrue(negotiated.promptCapabilities.image)
        XCTAssertEqual(negotiated.sessions, ["future", "systemPrompt"])
        XCTAssertEqual(negotiated.systemPromptModes, ["append", "override"])
        XCTAssertThrowsError(try client.start(.closeSession(id: "test"))) {
            XCTAssertEqual($0 as? ACPClientError, .capabilityUnavailable("close"))
        }
        let metadataMode = ACPSessionSetupOptions(systemPrompt: .init(mode: "_meta", textBlocks: ["example"]))
        XCTAssertThrowsError(try client.start(.newSession(cwd: "/tmp", options: metadataMode))) {
            XCTAssertEqual($0 as? ACPClientError, .capabilityUnavailable("systemPrompt._meta"))
        }

        let request = Task {
            try await client.call(.init(method: "_com.example/workspace/list", params: ["language": "swift"]))
        }
        let written = try transport.nextWrite()
        XCTAssertEqual(written["method"] as? String, "_com.example/workspace/list")
        XCTAssertEqual((written["params"] as? JSONRecord)?["language"] as? String, "swift")
        try transport.emit([
            [
                "jsonrpc": "2.0", "id": try XCTUnwrap(written["id"]),
                "error": ["code": 4001, "message": "Extension failed", "data": ["reason": "unavailable"]],
            ]
        ])
        let response = try await request.value
        let error = try XCTUnwrap(response.error)
        XCTAssertEqual(error.code, 4001)
        XCTAssertEqual(error.message, "Extension failed")
        XCTAssertEqual(error.dataObject as? [String: String], ["reason": "unavailable"])

        try client.rpc.sendNotification(method: "_com.example/workspace/changed", params: ["version": 3])
        let notification = try transport.nextWrite()
        XCTAssertNil(notification["id"])
        XCTAssertEqual(notification["method"] as? String, "_com.example/workspace/changed")
        XCTAssertEqual((notification["params"] as? JSONRecord)?["version"] as? Int, 3)
    }
}

final class TestTransport: ACPTransport, @unchecked Sendable {
    private let condition = NSCondition()
    private var incoming: [[Data]] = []
    private var outgoing: [Data] = []
    private var closed = false

    private var writesPaused = false
    private var waitingToWrite = false
    private var holdNextWrite = false
    private var heldWrite = false
    private var rejectFirstByte = false
    private var checkEndingDuringWrite = false

    var hasQueuedWrites: Bool { condition.withLock { !outgoing.isEmpty } }
    var isClosed: Bool { condition.withLock { closed } }

    func holdNextObservedWrite() {
        condition.withLock { holdNextWrite = true }
    }

    func waitForHeldWrite() -> Bool {
        condition.withLock {
            let deadline = Date().addingTimeInterval(2)
            while !heldWrite && Date() < deadline { condition.wait(until: deadline) }
            return heldWrite
        }
    }

    func releaseHeldWrite() {
        condition.withLock {
            heldWrite = false
            condition.broadcast()
        }
    }

    func rejectNextFirstByte() {
        condition.withLock { rejectFirstByte = true }
    }

    func checkEndingInsideWrite() {
        condition.withLock { checkEndingDuringWrite = true }
    }

    func write(_ frame: Data, observingFirstByte gate: @escaping ACPFirstByteGate, isEnding: () -> Bool) throws {
        let rejected = condition.withLock {
            if holdNextWrite {
                holdNextWrite = false
                heldWrite = true
                condition.broadcast()
                while heldWrite && !closed { condition.wait() }
            }
            defer { rejectFirstByte = false }
            return rejectFirstByte
        }
        if rejected {
            try gate { _ in false }
            throw JSONRPCConnectionError.failure("Test transport rejected before the first byte")
        }
        try write(
            frame,
            admitting: { write in
                try withoutActuallyEscaping(write) { send in
                    try gate { perform in
                        try perform {
                            try send()
                            return true
                        }
                    }
                }
            },
            isEnding: isEnding)
    }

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
            try withoutActuallyEscaping(isEnding) { checkEnding in
                let send = {
                    if self.checkEndingDuringWrite, checkEnding() {
                        throw JSONRPCConnectionError.failure("Connection is closing")
                    }
                    self.outgoing.append(frame)
                    self.condition.broadcast()
                }
                if let gate { try gate(send) } else { try send() }
            }
        }
    }

    func emit(_ frames: [JSONRecord]) throws {
        try emitRaw(frames.map { try JSONSerialization.data(withJSONObject: $0) })
    }

    func emitRaw(_ frames: [Data]) {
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
