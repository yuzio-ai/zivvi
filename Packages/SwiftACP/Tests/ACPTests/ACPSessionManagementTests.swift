import ACP
import Foundation
import XCTest

final class ACPSessionManagementTests: XCTestCase, @unchecked Sendable {
    func testInvalidSessionCreationIsARequestFailureForEveryResponseWaiter() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: [:])

        let asynchronous = Task { try await client.call(.newSession(cwd: "/work")) }
        try transport.result(for: transport.nextWrite(), ["sessionId": 123])
        do {
            _ = try await asynchronous.value
            XCTFail("Expected the malformed creation to fail")
        } catch { XCTAssertEqual(error as? ACPClientError, .invalidSessionCreationResult) }

        let synchronous = Task.detached { try client.request(.newSession(cwd: "/work")) }
        try transport.result(for: transport.nextWrite(), [:])
        do {
            _ = try await synchronous.value
            XCTFail("Expected the missing ID to fail")
        } catch { XCTAssertEqual(error as? ACPClientError, .invalidSessionCreationResult) }

        let boundary = JSONRPCResponseBoundary()
        let buffered = try client.start(.newSession(cwd: "/work"), responseBoundary: boundary)
        try transport.result(for: transport.nextWrite(), ["sessionId": ["unexpected": "object"]])
        try transport.emit([["jsonrpc": "2.0", "method": "_example/barrier"]])
        XCTAssertEqual(client.rpc.waitInbound(timeout: 2).messages.count, 1)
        XCTAssertNil(boundary.observedResponse)
        XCTAssertThrowsError(try client.rpc.waitResponse(id: buffered)) {
            XCTAssertEqual($0 as? ACPClientError, .invalidSessionCreationResult)
        }

        let callback = try client.start(.newSession(cwd: "/work"))
        let delivered = expectation(description: "Invalid creation reaches the registered callback")
        client.rpc.onResponse(id: callback) { result in
            do {
                _ = try result.get()
                XCTFail("Expected a null session ID to fail")
            } catch { XCTAssertEqual(error as? ACPClientError, .invalidSessionCreationResult) }
            delivered.fulfill()
        }
        try transport.result(for: transport.nextWrite(), ["sessionId": NSNull()])
        await fulfillment(of: [delivered], timeout: 2)

        let agentError = try client.start(.newSession(cwd: "/work"))
        try reply(to: transport.nextWrite(), transport: transport, error: ACPProtocol.ErrorCode.authRequired)
        let response = try await client.rpc.awaitResponse(id: agentError)
        XCTAssertEqual(response.error?.code, ACPProtocol.ErrorCode.authRequired)
        XCTAssertFalse(client.rpc.isTransportEnding)
    }

    func testEmptySessionIdentitySurvivesSetupControlCloseAndRecovery() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        _ = try await initialize(
            client, transport: transport,
            capabilities: [
                "sessionCapabilities": ["resume": JSONRecord(), "close": JSONRecord()]
            ], subagents: true)

        let opened = try client.start(.newSession(cwd: "/work"))
        let config: JSONRecord = [
            "type": "select", "id": "", "name": "Flag", "currentValue": "",
            "options": [
                ["value": "", "name": "Default"]
            ],
        ]
        try transport.result(for: transport.nextWrite(), ["sessionId": "", "configOptions": [config]])
        let created = try await client.rpc.awaitResponse(id: opened)
        XCTAssertEqual(created.resultRecord?["sessionId"] as? String, "")

        let setter = try client.start(.setConfigOption(sessionID: "", configID: "", value: ""))
        let setRequest = try transport.nextWrite()
        let setParams = try XCTUnwrap(setRequest["params"] as? JSONRecord)
        XCTAssertEqual(setParams["sessionId"] as? String, "")
        XCTAssertEqual(setParams["configId"] as? String, "")
        try transport.result(for: setRequest, ["configOptions": [config]])
        _ = try await client.rpc.awaitResponse(id: setter)

        let closed = try client.start(.closeSession(id: ""))
        try transport.result(for: transport.nextWrite(), ["extensionField": true])
        let receipt = try await client.rpc.awaitResponse(id: closed)
        XCTAssertEqual(try ACPSessionMutationReceipt.decode(receipt), .confirmed(metadata: nil))

        let resumed = try client.start(.resumeSession(id: "", cwd: "/work"))
        let resumeRequest = try transport.nextWrite()
        let resumeParams = try XCTUnwrap(resumeRequest["params"] as? JSONRecord)
        XCTAssertEqual(resumeParams["sessionId"] as? String, "")
        try transport.result(for: resumeRequest, [:])
        _ = try await client.rpc.awaitResponse(id: resumed)

        let turn = try client.start(.prompt(sessionID: "", contentBlocks: [.text("prompt")]))
        let promptRequest = try transport.nextWrite()
        let promptParams = try XCTUnwrap(promptRequest["params"] as? JSONRecord)
        XCTAssertEqual(promptParams["sessionId"] as? String, "")
        try transport.result(for: promptRequest, ["stopReason": "end_turn"])
        _ = try await client.rpc.awaitResponse(id: turn)
    }

    func testConcurrentSessionCreationsAcceptOnlyTheFirstWireReceiptForAnID() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(
            client, transport: transport,
            capabilities: ["sessionCapabilities": ["close": [:], "resume": [:]]])
        let first = try client.start(.newSession(cwd: "/one"))
        let firstFrame = try transport.nextWrite()
        let second = try client.start(.newSession(cwd: "/two"))
        let secondFrame = try transport.nextWrite()
        func setup(_ value: String) -> JSONRecord {
            [
                "sessionId": "root",
                "configOptions": [
                    [
                        "id": "model", "name": "Model", "type": "select", "currentValue": value,
                        "options": [["value": value, "name": value]],
                    ]
                ],
            ]
        }
        try transport.result(for: secondFrame, setup("winner"))
        try transport.result(for: firstFrame, setup("duplicate"))
        do {
            _ = try await client.rpc.awaitResponse(id: first)
            XCTFail("Expected the second wire receipt to be rejected")
        } catch { XCTAssertEqual(error as? ACPClientError, .reusedSessionID) }
        let winner = try await client.rpc.awaitResponse(id: second)
        XCTAssertEqual(winner.resultRecord?["sessionId"] as? String, "root")
        XCTAssertThrowsError(
            try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "duplicate"))
        ) {
            XCTAssertEqual($0 as? ACPClientError, .invalidParameters("value"))
        }
        let setter = try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "winner"))
        try transport.result(for: transport.nextWrite(), setup("winner"))
        _ = try await client.rpc.awaitResponse(id: setter)

        let closed = try client.start(.closeSession(id: "root"))
        try transport.result(for: transport.nextWrite(), [:])
        _ = try await client.rpc.awaitResponse(id: closed)
        let reused = try client.start(.newSession(cwd: "/three"))
        try transport.result(for: transport.nextWrite(), setup("duplicate"))
        XCTAssertThrowsError(try client.rpc.waitResponse(id: reused)) {
            XCTAssertEqual($0 as? ACPClientError, .reusedSessionID)
        }
        let restored = try client.start(.resumeSession(id: "root", cwd: "/two"))
        try transport.result(for: transport.nextWrite(), [:])
        _ = try await client.rpc.awaitResponse(id: restored)
        _ = try client.start(.prompt(sessionID: "root", contentBlocks: [.text("restored")]))
        XCTAssertEqual(try transport.nextWrite()["method"] as? String, ACPProtocol.Method.sessionPrompt)
    }

    func testLateCreationReservesTheReturnedIDWithoutActivatingTheAbandonedSession() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: [:])
        let abandoned = try client.start(.newSession(cwd: "/one"))
        let firstFrame = try transport.nextWrite()
        XCTAssertTrue(client.rpc.cancelPendingRequest(abandoned))
        let next = try client.start(.newSession(cwd: "/two"))
        let secondFrame = try transport.nextWrite()
        try transport.result(for: firstFrame, ["sessionId": "late"])
        try transport.result(for: secondFrame, ["sessionId": "late"])
        XCTAssertThrowsError(try client.rpc.waitResponse(id: next)) {
            XCTAssertEqual($0 as? ACPClientError, .reusedSessionID)
        }
        XCTAssertThrowsError(try client.start(.prompt(sessionID: "late", contentBlocks: [.text("hello")]))) {
            XCTAssertEqual($0 as? ACPClientError, .invalidParameters("sessionId: session setup is incomplete"))
        }
        XCTAssertFalse(transport.hasQueuedWrites)
    }

    func testNewSessionCannotClaimAnAnnouncedChildThroughAManualResponseBoundary() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: [:], subagents: true)
        func announcement(_ child: String, parent: String) -> JSONRecord {
            [
                "jsonrpc": "2.0", "method": ACPProtocol.Method.sessionUpdate,
                "params": ["sessionId": parent, "update": ["sessionUpdate": "subagent_update", "sessionId": child]],
            ]
        }
        let opened = try client.start(.newSession(cwd: "/work"), responseBoundary: JSONRPCResponseBoundary())
        let opening = try transport.nextWrite()
        try transport.emit([
            announcement("child", parent: "root"),
            ["jsonrpc": "2.0", "id": try XCTUnwrap(opening["id"]), "result": ["sessionId": "root"]],
        ])
        _ = try await client.rpc.awaitResponse(id: opened)
        XCTAssertNil(client.subagent("child", belongingTo: "root"))

        let boundary = JSONRPCResponseBoundary()
        let new = try client.start(.newSession(cwd: "/other"), responseBoundary: boundary)
        let newFrame = try transport.nextWrite()
        try transport.emit([
            announcement("nested", parent: "child"),
            ["jsonrpc": "2.0", "id": try XCTUnwrap(newFrame["id"]), "result": ["sessionId": "nested"]],
        ])
        XCTAssertThrowsError(try client.rpc.waitResponse(id: new)) {
            XCTAssertEqual($0 as? ACPClientError, .reusedSessionID)
        }
        XCTAssertNil(boundary.observedResponse)
        let messages = client.rpc.drainInbound().messages
        XCTAssertEqual(messages.count, 2)
        for message in messages {
            guard case .notification(let notification) = message else { return XCTFail("Expected an announcement") }
            XCTAssertNotNil(client.observeReceivedSubagent(notification))
        }
        XCTAssertEqual(client.subagent("child", belongingTo: "root")?.parentID, "root")
        XCTAssertEqual(client.subagent("nested", belongingTo: "root")?.parentID, "child")
    }

    func testConcurrentCreationCannotClaimAnEarlyChildBeforeItsParentIsConfirmed() async throws {
        for manual in [false, true] {
            let transport = TestTransport()
            let client = ACPClient(transport: transport)
            defer { client.close() }
            try await initialize(client, transport: transport, capabilities: [:], subagents: true)
            let parent = try client.start(
                .newSession(cwd: "/parent"), responseBoundary: manual ? JSONRPCResponseBoundary() : nil)
            let parentFrame = try transport.nextWrite()
            let boundary = JSONRPCResponseBoundary()
            let contender = try client.start(
                .newSession(cwd: "/other"), responseBoundary: manual ? boundary : nil)
            let contenderFrame = try transport.nextWrite()

            try transport.emit([
                childCapability("collision", parent: "owner", canCancel: true),
                ["jsonrpc": "2.0", "id": try XCTUnwrap(contenderFrame["id"]), "result": ["sessionId": "collision"]],
                ["jsonrpc": "2.0", "id": try XCTUnwrap(parentFrame["id"]), "result": ["sessionId": "owner"]],
            ])
            XCTAssertThrowsError(try client.rpc.waitResponse(id: contender)) {
                XCTAssertEqual($0 as? ACPClientError, .reusedSessionID)
            }
            XCTAssertNil(boundary.observedResponse)
            let accepted = try await client.rpc.awaitResponse(id: parent)
            XCTAssertEqual(accepted.resultRecord?["sessionId"] as? String, "owner")
            if manual {
                let frames = client.rpc.drainInbound().messages
                guard frames.count == 1, case .notification(let announcement)? = frames.first else {
                    return XCTFail("Expected the early child announcement")
                }
                XCTAssertEqual(client.observeReceivedSubagent(announcement)?.parentID, "owner")
            }
            XCTAssertEqual(client.subagent("collision", belongingTo: "owner")?.canCancel, true)
        }
    }

    func testNewSessionCannotReuseAnExplicitlyBoundRootDuringRecovery() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        XCTAssertTrue(client.bindRootSession("existing"))
        try await initialize(client, transport: transport, capabilities: ["sessionCapabilities": ["resume": [:]]])
        let restoring = try client.start(.resumeSession(id: "existing", cwd: "/old"))
        let restoreFrame = try transport.nextWrite()
        let boundary = JSONRPCResponseBoundary()
        let creation = try client.start(.newSession(cwd: "/other"), responseBoundary: boundary)
        let createFrame = try transport.nextWrite()
        try transport.result(for: createFrame, ["sessionId": "existing"])
        XCTAssertThrowsError(try client.rpc.waitResponse(id: creation)) {
            XCTAssertEqual($0 as? ACPClientError, .reusedSessionID)
        }
        XCTAssertNil(boundary.observedResponse)
        try transport.result(for: restoreFrame, [:])
        _ = try await client.rpc.awaitResponse(id: restoring)
        _ = try client.start(.prompt(sessionID: "existing", contentBlocks: [.text("restored")]))
        XCTAssertEqual(try transport.nextWrite()["method"] as? String, ACPProtocol.Method.sessionPrompt)
    }

    func testExplicitBindingAndCreationDoNotBothClaimAnUnpublishedID() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: [:], subagents: true)
        for index in 0..<64 {
            let session = "contested-\(index)"
            let boundary = JSONRPCResponseBoundary()
            let creation = try client.start(.newSession(cwd: "/work"), responseBoundary: boundary)
            let frame = try transport.nextWrite()
            let binding = Task.detached {
                client.bindRootSession(session) && boundary.observedResponse == nil
            }
            try transport.result(for: frame, ["sessionId": session])
            let boundBeforePublication = await binding.value
            do {
                let response = try await client.rpc.awaitResponse(id: creation)
                XCTAssertFalse(boundBeforePublication)
                XCTAssertEqual(response.resultRecord?["sessionId"] as? String, session)
                XCTAssertTrue(client.bindRootSession(session))
            } catch {
                XCTAssertEqual(error as? ACPClientError, .reusedSessionID)
                XCTAssertTrue(boundBeforePublication)
                XCTAssertNil(boundary.observedResponse)
            }
        }
    }

    func testLateResumeKeepsItsSessionIDReservedAgainstCreation() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: ["sessionCapabilities": ["resume": [:]]])
        let resume = try client.start(.resumeSession(id: "restored", cwd: "/work"))
        let resumeFrame = try transport.nextWrite()
        XCTAssertTrue(client.rpc.cancelPendingRequest(resume))
        let creation = try client.start(.newSession(cwd: "/other"))
        let creationFrame = try transport.nextWrite()
        try transport.result(for: resumeFrame, [:])
        try transport.result(for: creationFrame, ["sessionId": "restored"])
        do {
            _ = try await client.rpc.awaitResponse(id: creation)
            XCTFail("Expected the historical ID to be rejected")
        } catch { XCTAssertEqual(error as? ACPClientError, .reusedSessionID) }
    }

    func testMixedCreationKeepsAutomaticAndManualSubagentProjectionInWireOrder() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: [:], subagents: true)
        let automatic = try client.start(.newSession(cwd: "/auto"))
        let autoFrame = try transport.nextWrite()
        let manual = try client.start(.newSession(cwd: "/manual"), responseBoundary: JSONRPCResponseBoundary())
        let manualFrame = try transport.nextWrite()
        try transport.emit([
            childCapability("auto-child", parent: "auto", canCancel: true),
            childCapability("manual-child", parent: "manual", canCancel: true),
            ["jsonrpc": "2.0", "id": try XCTUnwrap(autoFrame["id"]), "result": ["sessionId": "auto"]],
            childCapability("auto-child", parent: "auto", canCancel: false),
            ["jsonrpc": "2.0", "id": try XCTUnwrap(manualFrame["id"]), "result": ["sessionId": "manual"]],
        ])
        _ = try await client.rpc.awaitResponse(id: automatic)
        _ = try await client.rpc.awaitResponse(id: manual)
        XCTAssertEqual(client.subagent("auto-child", belongingTo: "auto")?.canCancel, false)
        XCTAssertNil(client.subagent("manual-child", belongingTo: "manual"))

        let messages = client.rpc.drainInbound().messages
        XCTAssertEqual(messages.count, 3)
        for message in messages {
            guard case .notification(let notification) = message else { return XCTFail("Expected an announcement") }
            XCTAssertNotNil(client.observeReceivedSubagent(notification))
            XCTAssertEqual(client.subagent("auto-child", belongingTo: "auto")?.canCancel, false)
        }
        XCTAssertEqual(client.subagent("manual-child", belongingTo: "manual")?.canCancel, true)
    }

    func testRecoveryReceiptTrackingStaysBoundedAfterExplicitDetach() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: ["sessionCapabilities": ["resume": [:]]])
        var earliest: JSONRecord = [:]
        for index in 0..<64 {
            let session = "session-\(index)"
            let id = try client.start(.resumeSession(id: session, cwd: "/work"))
            let frame = try transport.nextWrite()
            if index == 0 { earliest = frame }
            XCTAssertTrue(client.rpc.cancelPendingRequest(id))
            client.detachRootSession(session)
        }
        XCTAssertThrowsError(try client.start(.resumeSession(id: "next", cwd: "/work"))) {
            XCTAssertEqual(String(describing: $0), "Too many unconfirmed session recoveries")
        }
        try transport.result(for: earliest, [:])
        try transport.emit([["jsonrpc": "2.0", "method": "_example/barrier"]])
        XCTAssertEqual(client.rpc.waitInbound(timeout: 2).messages.count, 1)
        _ = try client.start(.resumeSession(id: "next", cwd: "/work"))
        XCTAssertEqual(try transport.nextWrite()["method"] as? String, ACPProtocol.Method.sessionResume)
    }

    func testCloseRequiresACompletedRecoveryOnTheSameSession() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(
            client, transport: transport,
            capabilities: ["sessionCapabilities": ["close": [:], "resume": [:]]])
        let resuming = try client.start(.resumeSession(id: "root", cwd: "/work"))
        let frame = try transport.nextWrite()
        for waitStillPending in [true, false] {
            if !waitStillPending { XCTAssertTrue(client.rpc.cancelPendingRequest(resuming)) }
            XCTAssertThrowsError(try client.start(.closeSession(id: "root"))) {
                XCTAssertEqual($0 as? ACPClientError, .invalidParameters("sessionId: recovery already pending"))
            }
        }
        XCTAssertFalse(transport.hasQueuedWrites)
        try transport.emit([
            ["jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"]), "result": JSONRecord()],
            ["jsonrpc": "2.0", "method": "_example/barrier"],
        ])
        XCTAssertEqual(client.rpc.waitInbound(timeout: 2).messages.count, 1)
        let close = try client.start(.closeSession(id: "root"))
        try transport.result(for: transport.nextWrite(), [:])
        _ = try await client.rpc.awaitResponse(id: close)
    }

    func testLateCloseReceiptRetiresAStandardClientSessionAfterLocalWaitCancellation() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(
            client, transport: transport,
            capabilities: ["loadSession": true, "sessionCapabilities": ["close": [:], "resume": [:]]])
        for session in ["closed", "rejected"] {
            let opened = try client.start(.newSession(cwd: "/work"))
            try transport.result(for: transport.nextWrite(), ["sessionId": session])
            _ = try await client.rpc.awaitResponse(id: opened)
            let close = try client.start(.closeSession(id: session))
            let request = try transport.nextWrite()
            XCTAssertTrue(client.rpc.cancelPendingRequest(close))
            for recovery in [ACPCall.loadSession(id: session, cwd: "/work"), .resumeSession(id: session, cwd: "/work")]
            {
                XCTAssertThrowsError(try client.start(recovery)) {
                    XCTAssertEqual($0 as? ACPClientError, .invalidParameters("sessionId: close is awaiting a response"))
                }
            }
            XCTAssertFalse(transport.hasQueuedWrites)
            var receipt: JSONRecord = ["jsonrpc": "2.0", "id": try XCTUnwrap(request["id"])]
            if session == "closed" {
                receipt["result"] = JSONRecord()
            } else {
                receipt["error"] = ["code": -32603, "message": "Rejected"]
            }
            try transport.emit([receipt, ["jsonrpc": "2.0", "method": "_example/barrier"]])
            XCTAssertEqual(client.rpc.waitInbound(timeout: 2).messages.count, 1)
            let prompt = ACPCall.prompt(sessionID: session, contentBlocks: [.text("Hello")])
            if session == "closed" {
                XCTAssertThrowsError(try client.start(prompt)) {
                    XCTAssertEqual($0 as? ACPClientError, .invalidParameters("sessionId: session setup is incomplete"))
                }
            } else {
                _ = try client.start(prompt)
                XCTAssertEqual(try transport.nextWrite()["method"] as? String, ACPProtocol.Method.sessionPrompt)
            }
            let resumed = try client.start(.resumeSession(id: session, cwd: "/work"))
            try transport.result(for: transport.nextWrite(), [:])
            _ = try await client.rpc.awaitResponse(id: resumed)
            _ = try client.start(prompt)
            XCTAssertEqual(try transport.nextWrite()["method"] as? String, ACPProtocol.Method.sessionPrompt)
        }
    }

    func testWindowsAgentPathsRoundTripOnInjectedTransport() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(
            client, transport: transport,
            capabilities: ["sessionCapabilities": ["list": [:], "additionalDirectories": [:]]])
        let cwd = #"C:\workspace"#
        let shared = #"\\files\team\project"#
        let command = #"D:\tools\server.exe"#
        let opened = try client.start(
            .newSession(
                cwd: cwd, mcpServerConfigurations: [.stdio(name: "tools", command: command)],
                options: .init(additionalDirectories: [shared])))
        let frame = try transport.nextWrite()
        let params = try XCTUnwrap(frame["params"] as? JSONRecord)
        XCTAssertEqual(params["cwd"] as? String, cwd)
        XCTAssertEqual(params["additionalDirectories"] as? [String], [shared])
        XCTAssertEqual((params["mcpServers"] as? [JSONRecord])?.first?["command"] as? String, command)
        try transport.result(for: frame, ["sessionId": "remote"])
        _ = try await client.rpc.awaitResponse(id: opened)

        let listing = Task { try await client.listSessions(cwd: cwd) }
        try transport.result(
            for: transport.nextWrite(),
            [
                "sessions": [["sessionId": "remote", "cwd": cwd, "additionalDirectories": [shared]]]
            ])
        let page = try await listing.value
        XCTAssertEqual(page.sessions.first?.cwd, cwd)
        XCTAssertEqual(page.sessions.first?.additionalDirectories, [shared])
        for path in [#"C:relative"#, #"\windows"#, #"\\host"#] {
            XCTAssertThrowsError(try client.start(.newSession(cwd: path))) {
                XCTAssertEqual($0 as? ACPClientError, .invalidParameters("cwd"))
            }
        }
        XCTAssertFalse(ACPSessionSetupOptions.isAbsolutePath(cwd))
        XCTAssertFalse(transport.hasQueuedWrites)
    }

    func testListPaginationAndReportedRoots() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let capabilities = try await initialize(
            client, transport: transport,
            capabilities: ["sessionCapabilities": ["list": [:], "additionalDirectories": [:]]])

        let firstRequest = Task { try await client.listSessions() }
        let firstFrame = try transport.nextWrite()
        XCTAssertEqual(firstFrame["method"] as? String, "session/list")
        XCTAssertEqual((firstFrame["params"] as? JSONRecord)?.count, 0)
        let cursor = " /opaque+=🔹 "
        let page: JSONRecord = [
            "sessions": [
                [
                    "sessionId": "A", "cwd": "/work", "title": "Title", "updatedAt": "2026-01-02T10:00:00.123Z",
                    "additionalDirectories": ["/second", "/first"], "_meta": ["tag": "value"],
                ],
                ["sessionId": "B", "cwd": "/work", "additionalDirectories": [] as [String]],
                ["sessionId": "C", "cwd": "/work"],
                [
                    "sessionId": "D", "cwd": "/work",
                    "additionalDirectories": ["/safe", 17, "relative", NSNull(), "/also-safe"],
                ],
                ["sessionId": "F", "cwd": "/work", "additionalDirectories": false],
                ["sessionId": "", "cwd": "/work"],
                ["sessionId": "E", "cwd": "relative"],
            ] as [JSONRecord],
            "nextCursor": cursor,
            "_meta": ["count": 3],
        ]
        try transport.result(for: firstFrame, page)
        let first = try await firstRequest.value
        XCTAssertEqual(first.sessions.map(\.sessionID), ["A", "B", "C", "D", "F", ""])
        XCTAssertEqual(
            first.sessions.map(\.additionalDirectories),
            [["/second", "/first"], [], [], ["/safe", "/also-safe"], [], []])
        XCTAssertEqual(first.sessions[0].title, "Title")
        XCTAssertEqual(first.sessions[0].updatedAt, "2026-01-02T10:00:00.123Z")
        XCTAssertEqual(first.sessions[0].metadata?.record["tag"] as? String, "value")
        XCTAssertEqual(first.metadata?.record["count"] as? Int, 3)
        XCTAssertEqual(first.nextCursor, cursor)

        let secondRequest = Task { try await client.listSessions(cursor: first.nextCursor) }
        let secondFrame = try transport.nextWrite()
        let secondParams = try XCTUnwrap(secondFrame["params"] as? JSONRecord)
        XCTAssertNil(secondParams["cwd"])
        XCTAssertEqual(secondParams["cursor"] as? String, cursor)
        try transport.result(for: secondFrame, ["sessions": [], "nextCursor": NSNull()])
        let second = try await secondRequest.value
        XCTAssertTrue(second.sessions.isEmpty)
        XCTAssertNil(second.nextCursor)

        let filtered = try client.start(.listSessions(cwd: "/work"))
        let filteredFrame = try transport.nextWrite()
        XCTAssertEqual((filteredFrame["params"] as? JSONRecord)?["cwd"] as? String, "/work")
        try transport.result(for: filteredFrame, ["sessions": try XCTUnwrap(page["sessions"])])
        let response = try await client.rpc.awaitResponse(id: filtered)
        let unadvertised = try ACPSessionListPage.decode(response, capabilities: .init(sessions: ["list"]))
        XCTAssertEqual(unadvertised.sessions.map(\.sessionID), ["A", "B", "C", "D", "F", ""])
        XCTAssertTrue(unadvertised.sessions.allSatisfy { $0.additionalDirectories.isEmpty })
        XCTAssertNil(unadvertised.nextCursor)
        XCTAssertEqual(try ACPSessionListPage.decode(response, capabilities: capabilities).sessions, first.sessions)
    }

    func testListRejectsRelativeFilterBeforeWritingAndMissingSessionsAfterResponse() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        _ = try await initialize(client, transport: transport, capabilities: ["sessionCapabilities": ["list": [:]]])
        XCTAssertThrowsError(try client.start(.listSessions(cwd: "relative"))) {
            XCTAssertEqual($0 as? ACPClientError, .invalidParameters("cwd"))
        }
        try assertNoWrites(client, transport: transport)
        let request = try client.start(.listSessions())
        try transport.result(for: transport.nextWrite(), ["nextCursor": "orphan"])
        let response = try await client.rpc.awaitResponse(id: request)
        XCTAssertThrowsError(try ACPSessionListPage.decode(response, capabilities: .init())) {
            XCTAssertEqual($0 as? ACPClientError, .invalidSessionListResult)
        }
    }

    func testListDefaultsMalformedFieldsAndPreservesValidRows() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        _ = try await initialize(client, transport: transport, capabilities: ["sessionCapabilities": ["list": [:]]])

        let request = Task { try await client.listSessions() }
        try transport.result(
            for: transport.nextWrite(),
            [
                "sessions": [7, ["sessionId": "bad cwd", "cwd": 17], ["sessionId": "valid", "cwd": "/work"]],
                "nextCursor": 17,
            ])
        let page = try await request.value
        XCTAssertEqual(page.sessions.map(\.sessionID), ["valid"])
        XCTAssertNil(page.nextCursor)

        for invalid: Any in ["invalid", NSNull()] {
            let request = Task { try await client.listSessions() }
            try transport.result(for: transport.nextWrite(), ["sessions": invalid, "nextCursor": "continue"])
            let page = try await request.value
            XCTAssertTrue(page.sessions.isEmpty)
            XCTAssertEqual(page.nextCursor, "continue")
        }
    }

    func testSessionInfoUpdatePreservesPatchesAndNotificationOrder() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let updates: [JSONRecord] = [
            ["title": "New", "updatedAt": "2026-01-02T10:00:00Z", "_meta": ["tag": "value"], "sessionId": "ignored"],
            ["updatedAt": NSNull()],
            ["title": NSNull(), "_meta": NSNull()],
            ["title": 7, "updatedAt": "2026-01-03T10:00:00Z", "_meta": false],
            ["title": "Renamed", "updatedAt": [4], "_meta": "bad"],
        ]
        try transport.emit(
            updates.map { patch in
                var update = patch
                update["sessionUpdate"] = "session_info_update"
                return [
                    "jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": "root", "update": update],
                ]
            })
        var stream = client.rpc.inboundStream().makeAsyncIterator()
        var previousOrder = 0
        var parsed: [ACPSessionInfoUpdate?] = []
        for _ in updates {
            guard case .notification(let notification)? = await stream.next() else {
                return XCTFail("Expected session/update")
            }
            XCTAssertGreaterThan(notification.receiveOrder, previousOrder)
            previousOrder = notification.receiveOrder
            parsed.append(ACPSessionInfoUpdate(notification))
        }
        XCTAssertEqual(parsed[0]?.sessionID, "root")
        XCTAssertEqual(parsed[0]?.title, .replace("New"))
        XCTAssertEqual(parsed[0]?.updatedAt, .replace("2026-01-02T10:00:00Z"))
        XCTAssertEqual(parsed[0]?.metadata?.record["tag"] as? String, "value")
        XCTAssertEqual(parsed[1]?.title, .unchanged)
        XCTAssertEqual(parsed[1]?.updatedAt, .clear)
        XCTAssertEqual(parsed[2]?.title, .clear)
        XCTAssertEqual(parsed[2]?.updatedAt, .unchanged)
        XCTAssertNil(parsed[2]?.metadata)
        XCTAssertEqual(parsed[3]?.title, .unchanged)
        XCTAssertEqual(parsed[3]?.updatedAt, .replace("2026-01-03T10:00:00Z"))
        XCTAssertNil(parsed[3]?.metadata)
        XCTAssertEqual(parsed[4]?.title, .replace("Renamed"))
        XCTAssertEqual(parsed[4]?.updatedAt, .unchanged)
        XCTAssertNil(parsed[4]?.metadata)
    }

    func testSessionMutationReceiptsAndRawErrors() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        _ = try await initialize(
            client, transport: transport, capabilities: ["sessionCapabilities": ["delete": [:], "close": [:]]])
        let deletion = Task { try await client.deleteSession(id: "root") }
        let deleteFrame = try transport.nextWrite()
        XCTAssertEqual(deleteFrame["method"] as? String, "session/delete")
        try transport.result(for: deleteFrame, ["_meta": ["tag": "value"]])
        guard case .confirmed(let metadata) = try await deletion.value else { return XCTFail("Expected confirmation") }
        XCTAssertEqual(metadata?.record["tag"] as? String, "value")

        let closing = Task { try await client.closeSession(id: "root") }
        let closeFrame = try transport.nextWrite()
        XCTAssertEqual(closeFrame["method"] as? String, "session/close")
        try reply(to: closeFrame, transport: transport, error: -32002)
        let closed = try await closing.value
        XCTAssertEqual(closed, .alreadyAbsent)

        let raw = try client.start(.deleteSession(id: "root"))
        try reply(to: transport.nextWrite(), transport: transport, error: -32002)
        let rawResponse = try await client.rpc.awaitResponse(id: raw)
        XCTAssertEqual(rawResponse.error?.code, -32002)
        XCTAssertEqual(try ACPSessionMutationReceipt.decode(rawResponse), .alreadyAbsent)

        let rejected = Task { try await client.deleteSession(id: "root") }
        try reply(to: transport.nextWrite(), transport: transport, error: -32601)
        do {
            _ = try await rejected.value
            XCTFail("Expected error")
        } catch {
            XCTAssertEqual((error as? JSONRPCError)?.code, -32601)
        }
        for result: Any in [NSNull(), []] {
            let id = try client.start(.closeSession(id: "root"))
            let frame = try transport.nextWrite()
            try transport.emit([["jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"]), "result": result]])
            let response = try await client.rpc.awaitResponse(id: id)
            XCTAssertThrowsError(try ACPSessionMutationReceipt.decode(response)) {
                XCTAssertEqual($0 as? ACPClientError, .invalidSessionMutationResult)
            }
        }
        let extra: JSONRecord = ["_meta": ["example/a": "b"], "unknownField": true]
        for result: JSONRecord in [["_meta": false], extra] {
            let id = try client.start(.deleteSession(id: "root"))
            try transport.result(for: transport.nextWrite(), result)
            let response = try await client.rpc.awaitResponse(id: id)
            let metadata = (result["_meta"] as? JSONRecord).flatMap(ACPWireObject.init)
            XCTAssertEqual(try ACPSessionMutationReceipt.decode(response), .confirmed(metadata: metadata))
        }
    }

    func testAlreadyAbsentCloseDetachesDescendantsWithoutAffectingPeer() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        _ = try await initialize(
            client, transport: transport, capabilities: ["sessionCapabilities": ["close": [:]]], subagents: true)
        for root in ["A", "B"] {
            XCTAssertTrue(client.bindRootSession(root))
            let child = try XCTUnwrap(
                ACPSubagentUpdate(["sessionId": root + "-child", "capabilities": ["cancel": JSONRecord()]]))
            XCTAssertNotNil(client.observeSubagent(parentID: root, update: child))
        }
        let closing = Task { try await client.closeSession(id: "A") }
        try reply(to: transport.nextWrite(), transport: transport, error: -32002)
        let receipt = try await closing.value
        XCTAssertEqual(receipt, .alreadyAbsent)
        XCTAssertNil(client.subagent("A-child", belongingTo: "A"))
        XCTAssertEqual(client.subagent("B-child", belongingTo: "B")?.canCancel, true)
    }

    func testRejectedCloseRestoresCurrentDescendantCancelCapabilities() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport, managesIncomingRequests: true)
        defer { client.close() }
        try await openParentWithDescendants(client, transport: transport)

        let closing = Task { try await client.closeSession(id: "root") }
        let close = try transport.nextWrite()
        XCTAssertEqual(client.subagent("nested", belongingTo: "root")?.canCancel, false)
        XCTAssertThrowsError(try client.cancelPrompt(sessionID: "nested"))
        try transport.emit([childCapability("child", parent: "root", canCancel: false)])
        try reply(to: close, transport: transport, error: -32601)
        do {
            _ = try await closing.value
            XCTFail("Expected close rejection")
        } catch { XCTAssertEqual((error as? JSONRPCError)?.code, -32601) }

        XCTAssertEqual(client.subagent("child", belongingTo: "root")?.canCancel, false)
        XCTAssertThrowsError(try client.cancelPrompt(sessionID: "child"))
        try client.cancelPrompt(sessionID: "nested")
        XCTAssertEqual((try transport.nextWrite()["params"] as? JSONRecord)?["sessionId"] as? String, "nested")

        _ = client.rpc.drainInbound()
        try transport.emit([childCapability("child", parent: "root", canCancel: true)])
        XCTAssertFalse(client.rpc.waitInbound(timeout: 2).messages.isEmpty)
        try client.cancelPrompt(sessionID: "child")
        let cancel = try transport.nextWrite()
        XCTAssertEqual(cancel["method"] as? String, "session/cancel")
        XCTAssertEqual((cancel["params"] as? JSONRecord)?["sessionId"] as? String, "child")
    }

    func testCloseTimeoutAndRejectedRetryKeepDescendantCancellationSuspended() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport, managesIncomingRequests: true)
        defer { client.close() }
        try await openParentWithDescendants(client, transport: transport)

        let closing = Task { try await client.closeSession(id: "root", timeout: 0.05) }
        let originalClose = try transport.nextWrite()
        XCTAssertEqual(originalClose["method"] as? String, "session/close")
        do {
            _ = try await closing.value
            XCTFail("Expected unknown close outcome")
        } catch { XCTAssertTrue(String(describing: error).contains("outcome unknown")) }

        let retrying = Task { try await client.closeSession(id: "root") }
        try reply(to: transport.nextWrite(), transport: transport, error: -32601)
        do {
            _ = try await retrying.value
            XCTFail("Expected retry rejection")
        } catch { XCTAssertEqual((error as? JSONRPCError)?.code, -32601) }
        try transport.emit([childCapability("child", parent: "root", canCancel: true)])
        XCTAssertFalse(client.rpc.waitInbound(timeout: 2).messages.isEmpty)
        XCTAssertThrowsError(try client.cancelPrompt(sessionID: "child"))
        XCTAssertThrowsError(try client.cancelPrompt(sessionID: "nested"))

        let confirming = Task { try await client.closeSession(id: "root") }
        try reply(to: transport.nextWrite(), transport: transport, error: -32002)
        let receipt = try await confirming.value
        XCTAssertEqual(receipt, .alreadyAbsent)
        XCTAssertNil(client.subagent("child", belongingTo: "root"))
        XCTAssertNil(client.subagent("nested", belongingTo: "root"))

        XCTAssertThrowsError(try client.start(.resumeSession(id: "root", cwd: "/work"))) {
            XCTAssertEqual($0 as? ACPClientError, .invalidParameters("sessionId: lifecycle request already pending"))
        }
        try transport.emit([
            ["jsonrpc": "2.0", "id": try XCTUnwrap(originalClose["id"]), "result": JSONRecord()],
            ["jsonrpc": "2.0", "method": "_example/barrier"],
        ])
        XCTAssertEqual(client.rpc.waitInbound(timeout: 2).messages.count, 1)
        let resume = try client.start(.resumeSession(id: "root", cwd: "/work"))
        try transport.result(for: transport.nextWrite(), [:])
        _ = try await client.rpc.awaitResponse(id: resume)
        _ = try client.start(.prompt(sessionID: "root", contentBlocks: [.text("after close")]))
        XCTAssertEqual(try transport.nextWrite()["method"] as? String, ACPProtocol.Method.sessionPrompt)
    }

    private func openParentWithDescendants(_ client: ACPClient, transport: TestTransport) async throws {
        _ = try await initialize(
            client, transport: transport,
            capabilities: ["sessionCapabilities": ["close": [:], "resume": [:]]], subagents: true)
        let opening = Task { try await client.call(.newSession(cwd: "/work")) }
        let frame = try transport.nextWrite()
        try transport.emit([
            childCapability("child", parent: "root", canCancel: true),
            childCapability("nested", parent: "child", canCancel: true),
            ["jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"]), "result": ["sessionId": "root"]],
        ])
        _ = try await opening.value
        _ = client.rpc.drainInbound()
        XCTAssertEqual(client.subagent("nested", belongingTo: "root")?.canCancel, true)
    }

    private func childCapability(_ id: String, parent: String, canCancel: Bool) -> JSONRecord {
        let capabilities: JSONRecord = canCancel ? ["cancel": JSONRecord()] : [:]
        let update: JSONRecord = ["sessionUpdate": "subagent_update", "sessionId": id, "capabilities": capabilities]
        return [
            "jsonrpc": "2.0", "method": "session/update",
            "params": ["sessionId": parent, "update": update] as JSONRecord,
        ]
    }

    func testResumeRequiresMCPServersArrayAndBuildersSendEmptyArray() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        _ = try await initialize(client, transport: transport, capabilities: ["sessionCapabilities": ["resume": [:]]])

        do {
            _ = try await client.call(
                .init(method: "session/resume", params: ["sessionId": "root", "cwd": "/work"]), timeout: 1)
            XCTFail("Expected a missing mcpServers error")
        } catch {
            XCTAssertEqual(error as? ACPClientError, .invalidParameters("mcpServers"))
        }
        try assertNoWrites(client, transport: transport)

        for call in [
            ACPCall.resumeSession(id: "root", cwd: "/work"),
            .resumeSession(id: "root", cwd: "/work", mcpServerConfigurations: []),
        ] {
            let id = try client.start(call)
            let frame = try transport.nextWrite()
            XCTAssertEqual(frame["method"] as? String, "session/resume")
            XCTAssertEqual(((frame["params"] as? JSONRecord)?["mcpServers"] as? [JSONRecord])?.count, 0)
            try transport.result(for: frame, [:])
            _ = try await client.rpc.awaitResponse(id: id)
        }
    }

    func testMCPSetupEncodesAllTransportsAndKeepsRawExtensions() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        _ = try await initialize(
            client, transport: transport,
            capabilities: [
                "loadSession": true, "sessionCapabilities": ["resume": [:]],
                "mcpCapabilities": ["http": true, "sse": true],
            ])
        let servers: [ACPMCPServer] = [
            .stdio(
                name: "local", command: "/tools/mcp", args: ["--stdio"], env: [.init(name: "FIRST", value: "fixture")]),
            .http(
                name: "remote", url: "https://example.test/mcp%20path",
                headers: [.init(name: "X-Test", value: "fixture")]),
            .sse(name: "stream", url: "http://localhost:8000/events"),
        ]
        for call in [
            ACPCall.newSession(cwd: "/work", mcpServerConfigurations: servers),
            .loadSession(id: "root", cwd: "/work", mcpServerConfigurations: servers),
            .resumeSession(id: "root", cwd: "/work", mcpServerConfigurations: servers),
        ] {
            let id = try client.start(call)
            let frame = try transport.nextWrite()
            XCTAssertEqual(frame["method"] as? String, call.method)
            let records = try XCTUnwrap((frame["params"] as? JSONRecord)?["mcpServers"] as? [JSONRecord])
            XCTAssertEqual(records.map { $0["name"] as? String }, ["local", "remote", "stream"])
            XCTAssertEqual(records.map { $0["type"] as? String }, [nil, "http", "sse"])
            XCTAssertEqual(records[0]["command"] as? String, "/tools/mcp")
            XCTAssertEqual(records[0]["args"] as? [String], ["--stdio"])
            XCTAssertEqual(records[0]["env"] as? [[String: String]], [["name": "FIRST", "value": "fixture"]])
            XCTAssertEqual(records[1]["url"] as? String, "https://example.test/mcp%20path")
            XCTAssertEqual(records[1]["headers"] as? [[String: String]], [["name": "X-Test", "value": "fixture"]])
            XCTAssertEqual(records[2]["headers"] as? [[String: String]], [])
            try transport.result(for: frame, call.method == ACPProtocol.Method.sessionNew ? ["sessionId": "root"] : [:])
            _ = try await client.rpc.awaitResponse(id: id)
        }

        let rawServer: JSONRecord = [
            "name": "local", "command": "/tools/mcp", "args": [], "env": [], "_meta": ["fixture": true],
        ]
        let id = try client.start(.newSession(cwd: "/work", mcpServers: [rawServer]))
        let frame = try transport.nextWrite()
        let records = try XCTUnwrap((frame["params"] as? JSONRecord)?["mcpServers"] as? [JSONRecord])
        XCTAssertEqual((records.first?["_meta"] as? JSONRecord)?["fixture"] as? Bool, true)
        try transport.result(for: frame, ["sessionId": "raw-server-session"])
        _ = try await client.rpc.awaitResponse(id: id)
    }

    func testMCPSetupRejectsUnavailableOrInvalidTransportsWithoutWriting() async throws {
        for (transportType, mcpCapabilities) in [
            ("http", nil), ("sse", nil), ("http", ["http": false, "sse": true]), ("sse", ["http": true, "sse": false]),
        ] as [(String, JSONRecord?)] {
            let transport = TestTransport()
            let client = ACPClient(transport: transport)
            defer { client.close() }
            var capabilities: JSONRecord = ["loadSession": true, "sessionCapabilities": ["resume": [:]]]
            capabilities["mcpCapabilities"] = mcpCapabilities
            _ = try await initialize(client, transport: transport, capabilities: capabilities)

            let stdio: JSONRecord = ["name": "local", "command": "/tools/mcp", "args": [], "env": []]
            let remote: JSONRecord = [
                "name": "remote", "type": transportType, "url": "https://example.test/mcp", "headers": [],
            ]
            for method in ["session/new", "session/load", "session/resume"] {
                let params: JSONRecord = ["cwd": "/work", "sessionId": "root", "mcpServers": [stdio, remote]]
                XCTAssertThrowsError(try client.start(.init(method: method, params: params))) {
                    XCTAssertEqual($0 as? ACPClientError, .capabilityUnavailable("mcpCapabilities." + transportType))
                }
                let invalid: JSONRecord = ["name": "bad", "type": "other"]
                XCTAssertThrowsError(
                    try client.request(
                        .init(
                            method: method,
                            params: [
                                "cwd": "/work", "sessionId": "root", "mcpServers": [stdio, invalid],
                            ]), timeout: 1)
                ) {
                    XCTAssertEqual($0 as? ACPClientError, .invalidParameters("mcpServers[1].type"))
                }
            }

            do {
                let server: ACPMCPServer =
                    transportType == "http"
                    ? .http(name: "remote", url: "https://example.test/mcp")
                    : .sse(name: "remote", url: "https://example.test/events")
                _ = try await client.call(.newSession(cwd: "/work", mcpServerConfigurations: [server]), timeout: 1)
                XCTFail("Expected missing transport capability")
            } catch {
                XCTAssertEqual(error as? ACPClientError, .capabilityUnavailable("mcpCapabilities." + transportType))
            }
            XCTAssertThrowsError(
                try client.start(
                    .newSession(cwd: "/work", mcpServerConfigurations: [.stdio(name: "bad", command: "relative")]))
            ) {
                XCTAssertEqual($0 as? ACPClientError, .invalidParameters("mcpServers[0].command"))
            }
            XCTAssertThrowsError(
                try client.start(
                    .newSession(
                        cwd: "/work",
                        mcpServers: [
                            [
                                "name": "local", "command": "/tools/mcp", "args": [],
                                "env": [["name": "INVALID", "value": 7]],
                            ]
                        ]))
            ) {
                XCTAssertEqual($0 as? ACPClientError, .invalidParameters("mcpServers[0].env"))
            }
            try assertNoWrites(client, transport: transport)
        }
    }

    func testMCPSetupRejectsMalformedRemoteURLsEvenWhenTransportsAreSupported() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        _ = try await initialize(
            client, transport: transport, capabilities: ["mcpCapabilities": ["http": true, "sse": true]])
        for invalidURL in ["https://example.test/a b", "https://example.test/%GG", "https://example.test/new\nline"] {
            for server: ACPMCPServer in [.http(name: "remote", url: invalidURL), .sse(name: "stream", url: invalidURL)]
            {
                XCTAssertThrowsError(try client.start(.newSession(cwd: "/work", mcpServerConfigurations: [server]))) {
                    XCTAssertEqual($0 as? ACPClientError, .invalidParameters("mcpServers[0].url"))
                }
            }
            for type in ["http", "sse"] {
                let raw: JSONRecord = ["type": type, "name": "remote", "url": invalidURL, "headers": []]
                XCTAssertThrowsError(try client.start(.newSession(cwd: "/work", mcpServers: [raw]))) {
                    XCTAssertEqual($0 as? ACPClientError, .invalidParameters("mcpServers[0].url"))
                }
            }
        }
        try assertNoWrites(client, transport: transport)
    }

    @discardableResult
    private func initialize(
        _ client: ACPClient, transport: TestTransport, capabilities: JSONRecord, subagents: Bool = false
    ) async throws -> ACPAgentCapabilities {
        let opening = Task {
            try await client.initialize(
                info: .init(name: "test", version: "1"), capabilities: subagents ? ["subagents": JSONRecord()] : [:])
        }
        try transport.result(for: transport.nextWrite(), ["protocolVersion": 1, "agentCapabilities": capabilities])
        return try await opening.value.agentCapabilities
    }

    private func reply(to frame: JSONRecord, transport: TestTransport, error: Int) throws {
        try transport.emit([
            ["jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"]), "error": ["code": error, "message": "Fixture error"]]
        ])
    }

    private func assertNoWrites(_ client: ACPClient, transport: TestTransport) throws {
        try client.rpc.sendNotification(method: "_test/marker")
        XCTAssertEqual(try transport.nextWrite()["method"] as? String, "_test/marker")
    }
}
