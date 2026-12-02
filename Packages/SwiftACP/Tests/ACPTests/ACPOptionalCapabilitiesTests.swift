import ACP
import Foundation
import XCTest

final class ACPOptionalCapabilitiesTests: XCTestCase, @unchecked Sendable {
    func testMixedConfigurationAndBooleanSetterPreserveJSONTypes() throws {
        let select: JSONRecord = [
            "id": "model", "name": "Model", "type": "select", "currentValue": "a",
            "options": [["value": "a", "name": "A"]],
        ]
        var flag: JSONRecord = ["id": "fast", "name": "Fast", "type": "boolean", "currentValue": false]
        let list = try XCTUnwrap(ACPSessionConfigOption.parseList([flag, select]))
        XCTAssertEqual(list.map(\.id), ["fast", "model"])
        guard case .boolean(let option) = list[0] else { return XCTFail("Expected Boolean option") }
        XCTAssertFalse(option.currentValue)
        XCTAssertEqual(ACPConfigOption.parseList([flag, select])?.map(\.id), ["model"])
        flag["currentValue"] = 0
        XCTAssertEqual(ACPSessionConfigOption.parseList([flag, select])?.map(\.id), ["model"])
        flag["currentValue"] = "false"
        XCTAssertEqual(ACPSessionConfigOption.parseList([flag]), [])
        let call = ACPCall.setConfigOption(sessionID: "root", configID: "fast", value: false)
        XCTAssertEqual(call.params?["type"] as? String, "boolean")
        XCTAssertEqual(call.params?["value"] as? Bool, false)
    }

    func testSetupNegotiationRejectsUnadvertisedAndMalformedFieldsBeforeWriting() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }

        let handshake = Task { try await client.initialize(info: .init(name: "test", version: "1")) }
        let wire = try transport.nextWrite()
        XCTAssertTrue(((wire["params"] as? JSONRecord)?["clientCapabilities"] as? JSONRecord)?.isEmpty == true)
        let capabilities: JSONRecord = [
            "loadSession": true,
            "sessionCapabilities": [
                "systemPrompt": ["mode": ["override": NSNull(), "_custom": JSONRecord()]],
                "additionalDirectories": JSONRecord(), "resume": JSONRecord(),
            ],
        ]
        try transport.result(for: wire, ["protocolVersion": 1, "agentCapabilities": capabilities])
        let negotiated = try await handshake.value
        XCTAssertEqual(negotiated.agentCapabilities.systemPromptModes, ["append", "_custom"])
        XCTAssertThrowsError(try client.start(.newSession(cwd: "relative")))
        XCTAssertThrowsError(
            try client.start(.newSession(cwd: "/workspace", options: .init(additionalDirectories: ["relative"]))))
        XCTAssertThrowsError(
            try client.start(.newSession(cwd: "/workspace", options: .init(systemPrompt: .init(textBlocks: [])))))
        XCTAssertThrowsError(
            try client.start(
                .newSession(cwd: "/workspace", options: .init(systemPrompt: .init(mode: "override", textBlocks: ["x"])))
            )
        ) {
            XCTAssertEqual($0 as? ACPClientError, .capabilityUnavailable("systemPrompt.override"))
        }

        let options = ACPSessionSetupOptions(
            additionalDirectories: ["/extra", "/other"], systemPrompt: .init(mode: "_custom", textBlocks: ["x", "y"]))
        for call in [
            ACPCall.newSession(cwd: "/workspace", options: options),
            .loadSession(id: "root", cwd: "/workspace", options: options),
            .resumeSession(id: "root", cwd: "/workspace", options: options),
        ] {
            let id = try client.start(call)
            let frame = try transport.nextWrite()
            XCTAssertEqual(frame["method"] as? String, call.method)
            let params = try XCTUnwrap(frame["params"] as? JSONRecord)
            XCTAssertEqual(params["additionalDirectories"] as? [String], ["/extra", "/other"])
            XCTAssertEqual((params["systemPrompt"] as? JSONRecord)?["mode"] as? String, "_custom")
            let blocks = (params["systemPrompt"] as? JSONRecord)?["content"] as? [[String: String]]
            XCTAssertEqual(blocks, [["type": "text", "text": "x"], ["type": "text", "text": "y"]])
            try transport.result(for: frame, call.method == ACPProtocol.Method.sessionNew ? ["sessionId": "root"] : [:])
            _ = try await client.rpc.awaitResponse(id: id)
        }
    }

    func testRawSystemPromptRequiresCapabilityAndMatchesAdvertisedModeBytes() async throws {
        let composed = "_caf\u{e9}"
        let decomposed = "_cafe\u{301}"
        for (advertisement, supportedModes) in [
            ("null", []),
            (#"{"mode":{"_caf\u00e9":{}}}"#, [composed]),
            (#"{"mode":{"_caf\u00e9":{},"_cafe\u0301":{}}}"#, [composed, decomposed]),
        ] {
            let transport = TestTransport()
            let client = ACPClient(transport: transport)
            defer { client.close() }
            let handshake = Task { try await client.initialize(info: .init(name: "test", version: "1")) }
            let initializeID = try XCTUnwrap(transport.nextWrite()["id"] as? Int)
            let result = """
                {"jsonrpc":"2.0","id":\(initializeID),"result":{"protocolVersion":1,"agentCapabilities":{
                    "loadSession":true,"sessionCapabilities":{"resume":{},"systemPrompt":\(advertisement)}
                }}}
                """
            transport.emitRaw([Data(result.utf8)])
            let capabilities = try await handshake.value.agentCapabilities
            let acceptsPrompt = !supportedModes.isEmpty
            for mode in [composed, decomposed] {
                XCTAssertEqual(
                    capabilities.supportsSystemPromptMode(mode),
                    supportedModes.contains { $0.utf8.elementsEqual(mode.utf8) })
            }

            for method in [
                ACPProtocol.Method.sessionNew, ACPProtocol.Method.sessionLoad, ACPProtocol.Method.sessionResume,
            ] {
                var params: JSONRecord = ["cwd": "/workspace", "mcpServers": [] as [JSONRecord]]
                if method != ACPProtocol.Method.sessionNew { params["sessionId"] = "root" }
                let omittedID = try client.start(.init(method: method, params: params))
                let omitted = try transport.nextWrite()
                XCTAssertNil((omitted["params"] as? JSONRecord)?["systemPrompt"])
                try transport.result(
                    for: omitted, method == ACPProtocol.Method.sessionNew ? ["sessionId": "omitted"] : [:])
                _ = try await client.rpc.awaitResponse(id: omittedID)

                params["systemPrompt"] = NSNull()
                let nullCall = ACPCall(method: method, params: params)
                if !acceptsPrompt {
                    XCTAssertThrowsError(try client.start(nullCall)) {
                        XCTAssertEqual($0 as? ACPClientError, .capabilityUnavailable("systemPrompt"))
                    }
                    XCTAssertFalse(transport.hasQueuedWrites)
                } else {
                    let id = try client.start(nullCall)
                    let frame = try transport.nextWrite()
                    XCTAssertTrue((frame["params"] as? JSONRecord)?["systemPrompt"] is NSNull)
                    try transport.result(
                        for: frame, method == ACPProtocol.Method.sessionNew ? ["sessionId": "null"] : [:])
                    _ = try await client.rpc.awaitResponse(id: id)
                }

                for mode in [composed, decomposed] {
                    params["systemPrompt"] = ["mode": mode, "content": [["type": "text", "text": "Example"]]]
                    let call = ACPCall(method: method, params: params)
                    if supportedModes.contains(where: { $0.utf8.elementsEqual(mode.utf8) }) {
                        let id = try client.start(call)
                        let frame = try transport.nextWrite()
                        let prompt = (frame["params"] as? JSONRecord)?["systemPrompt"] as? JSONRecord
                        let sentMode = try XCTUnwrap(prompt?["mode"] as? String)
                        XCTAssertEqual(Data(sentMode.utf8), Data(mode.utf8))
                        try transport.result(
                            for: frame, method == ACPProtocol.Method.sessionNew ? ["sessionId": mode] : [:])
                        _ = try await client.rpc.awaitResponse(id: id)
                    } else {
                        let capability = acceptsPrompt ? "systemPrompt." + mode : "systemPrompt"
                        XCTAssertThrowsError(try client.start(call)) {
                            XCTAssertEqual($0 as? ACPClientError, .capabilityUnavailable(capability))
                        }
                        XCTAssertFalse(transport.hasQueuedWrites)
                    }
                }
            }
        }
    }

    func testPlanNoticeAndCompactionPatchSemantics() throws {
        XCTAssertEqual(ACPPlanUpdate(["sessionUpdate": "plan_removed", "planId": "p"]), .removed(id: "p"))
        XCTAssertEqual(
            ACPPlanUpdate([
                "sessionUpdate": "plan_update",
                "plan": ["planId": "p", "type": "markdown", "content": "# Plan", "path": "relative"],
            ]),
            .markdown(id: "p", content: "# Plan", path: nil))
        XCTAssertEqual(
            ACPNotice(["severity": "_future", "title": "Notice", "description": NSNull()])?.severity, "_future")
        XCTAssertNil(ACPNotice(["severity": "error", "title": ""]))
        let notice = try XCTUnwrap(ACPNotice(["severity": "info", "title": "Keep", "description": 17, "_meta": true]))
        XCTAssertEqual(notice.title, "Keep")
        XCTAssertNil(notice.description)
        XCTAssertNil(notice.metadata)
        let described = try XCTUnwrap(
            ACPNotice(["severity": "info", "title": "Keep", "description": "Useful", "_meta": NSNull()]))
        XCTAssertEqual(described.description, "Useful")
        XCTAssertNil(described.metadata)
        XCTAssertNil(ACPNotice(["severity": 7, "title": "Keep"]))

        var plans = ACPIdentifiedPlans()
        plans.apply(.items(id: "first", entries: []))
        plans.apply(.items(id: "second", entries: []))
        plans.apply(.markdown(id: "first", content: "replacement", path: nil))
        plans.apply(.removed(id: "unknown"))
        XCTAssertEqual(plans.plans.map(\.id), ["first", "second"])
        XCTAssertEqual(plans.plans.first, .markdown(id: "first", content: "replacement", path: nil))
        plans.apply(.removed(id: "first"))
        XCTAssertEqual(plans.plans.map(\.id), ["second"])

        var compaction = ACPCompaction()
        let text = { (value: String) in ["type": "text", "text": value] }
        func apply(_ record: JSONRecord) throws {
            var record = record
            record["compactionId"] = "c"
            if record["sessionUpdate"] == nil { record["sessionUpdate"] = "compaction_update" }
            compaction.apply(try XCTUnwrap(ACPCompactionUpdate(record)))
        }
        func summary() -> [String]? { compaction.summary?.compactMap { $0.record["text"] as? String } }

        try apply(["sessionUpdate": "compaction_summary_chunk", "content": text("A")])
        XCTAssertEqual(compaction.status, "in_progress")
        try apply(["status": "_future", "error": "original"])
        XCTAssertEqual(summary(), ["A"])
        try apply(["status": "completed", "summary": [text("replacement")], "error": NSNull()])
        XCTAssertEqual(summary(), ["replacement"])
        XCTAssertNil(compaction.error)
        try apply(["sessionUpdate": "compaction_summary_chunk", "content": text("B")])
        XCTAssertEqual(summary(), ["replacement", "B"])
        try apply(["status": "cancelled", "summary": [] as [JSONRecord]])
        XCTAssertNil(compaction.summary)
    }

    func testPlanEntriesAndUpdateDiscriminatorsFollowStableSchema() throws {
        let valid: JSONRecord = [
            "content": "", "priority": "medium", "status": "completed", "_meta": ["example/a": "b"],
        ]
        let entries: [Any] = [
            NSNull(), ["content": "missing priority", "status": "pending"],
            ["content": "missing status", "priority": "high"],
            ["content": "unknown status", "priority": "high", "status": "failed"], valid,
        ]
        let parsed = try XCTUnwrap(ACPPlanEntry.parseList(entries))
        XCTAssertEqual(parsed.map(\.content), [""])
        XCTAssertEqual(parsed.map(\.priority), ["medium"])
        XCTAssertEqual(parsed[0].metadata?.record["example/a"] as? String, "b")
        XCTAssertNil(ACPPlanEntry.parseList(NSNull()))
        let plan: JSONRecord = ["planId": "", "type": "items", "entries": entries]
        XCTAssertEqual(ACPPlanUpdate(["sessionUpdate": "plan_update", "plan": plan]), .items(id: "", entries: parsed))
        XCTAssertNil(ACPPlanUpdate(["sessionUpdate": "other", "plan": plan]))
        XCTAssertNil(ACPPlanUpdate(["plan": plan]))
        XCTAssertNil(ACPCompactionUpdate(["sessionUpdate": "other", "compactionId": "c", "status": "completed"]))
        XCTAssertNil(ACPSessionMessageUpdate(["sessionUpdate": "other", "messageId": "m", "content": []]))
    }

    func testMessageAndCompactionPartialContentPatches() throws {
        let block = ["type": "text", "text": "keep"]
        let mixed: [Any] = [false, ["type": "text"], block]
        var message = ACPSessionMessage()
        message.apply(
            try XCTUnwrap(
                ACPSessionMessageUpdate([
                    "sessionUpdate": "session_message", "messageId": "", "senderSessionId": "", "content": mixed,
                ])))
        XCTAssertEqual(message.sender, "")
        XCTAssertEqual(message.content?.map { $0.record["text"] as? String }, ["keep"])
        message.apply(
            try XCTUnwrap(
                ACPSessionMessageUpdate([
                    "sessionUpdate": "session_message", "messageId": "", "senderSessionId": NSNull(), "content": false,
                ])))
        XCTAssertNil(message.sender)
        XCTAssertEqual(message.content?.count, 1)

        let update: JSONRecord = ["sessionUpdate": "compaction_update", "compactionId": "", "status": "completed"]
        var compaction = ACPCompaction()
        compaction.apply(try XCTUnwrap(ACPCompactionUpdate(update.merging(["summary": mixed]) { _, next in next })))
        XCTAssertEqual(compaction.summary?.map { $0.record["text"] as? String }, ["keep"])
        compaction.apply(try XCTUnwrap(ACPCompactionUpdate(update.merging(["summary": [:]]) { _, next in next })))
        XCTAssertEqual(compaction.summary?.count, 1)
    }

    func testSubagentRestrictionsAndRecoveryState() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let hello = Task {
            try await client.initialize(
                info: .init(name: "test", version: "1"),
                capabilities: ACPClientSessionCapabilities(
                    booleanConfiguration: true, plan: true, compaction: true, notices: true, subagents: true
                ).adding(to: ["terminal": true]))
        }
        let initialize = try transport.nextWrite()
        let params = try XCTUnwrap(initialize["params"] as? JSONRecord)
        let caps = try XCTUnwrap(params["clientCapabilities"] as? JSONRecord)
        let session = try XCTUnwrap(caps["session"] as? JSONRecord)
        XCTAssertNotNil((session["configOptions"] as? JSONRecord)?["boolean"] as? JSONRecord)
        XCTAssertNotNil(session["compaction"] as? JSONRecord)
        XCTAssertNotNil(session["notices"] as? JSONRecord)
        XCTAssertNotNil(caps["plan"] as? JSONRecord)
        XCTAssertNotNil(caps["subagents"] as? JSONRecord)
        XCTAssertEqual(caps["terminal"] as? Bool, true)
        try transport.result(for: initialize, ["protocolVersion": 1])
        _ = try await hello.value
        XCTAssertTrue(client.bindRootSession("root"))
        XCTAssertTrue(client.bindRootSession("other"))
        let child = try XCTUnwrap(ACPSubagentUpdate(["sessionId": "child", "capabilities": ["cancel": JSONRecord()]]))
        XCTAssertNotNil(client.observeSubagent(parentID: "root", update: child))
        XCTAssertNil(client.observeSubagent(parentID: "other", update: child))
        XCTAssertFalse(client.bindRootSession("child"))
        let grandchild = try XCTUnwrap(ACPSubagentUpdate(["sessionId": "grandchild"]))
        XCTAssertNotNil(client.observeSubagent(parentID: "child", update: grandchild))
        let cycle = try XCTUnwrap(ACPSubagentUpdate(["sessionId": "root"]))
        XCTAssertNil(client.observeSubagent(parentID: "grandchild", update: cycle))
        for method in ["session/prompt", "session/load", "session/close", "session/delete", "_future"] {
            XCTAssertThrowsError(try client.start(.init(method: method, params: ["sessionId": "child"]))) {
                XCTAssertEqual($0 as? ACPClientError, .restrictedChildSession("child"))
            }
        }
        try client.cancelPrompt(sessionID: "child")
        let cancel = try transport.nextWrite()
        XCTAssertEqual(cancel["method"] as? String, "session/cancel")
        XCTAssertNil(cancel["id"])

        XCTAssertTrue(client.beginSessionRecovery("root"))
        client.observeSubagent(parentID: "root", update: child, historical: true)
        client.finishSessionRecovery("root", succeeded: true)
        XCTAssertThrowsError(try client.cancelPrompt(sessionID: "child"))
        client.observeSubagent(parentID: "root", update: child)
        let revoke = try XCTUnwrap(ACPSubagentUpdate(["sessionId": "child", "capabilities": JSONRecord()]))
        client.observeSubagent(parentID: "root", update: revoke)
        XCTAssertThrowsError(try client.cancelPrompt(sessionID: "child"))
    }

    func testSubagentAnnouncementToleratesMalformedOptionalPatches() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let hello = Task {
            try await client.initialize(
                info: .init(name: "test", version: "1"),
                capabilities: ACPClientSessionCapabilities(subagents: true).adding())
        }
        try transport.result(for: transport.nextWrite(), ["protocolVersion": 1])
        _ = try await hello.value
        XCTAssertTrue(client.bindRootSession("root"))
        let first: JSONRecord = [
            "sessionUpdate": "subagent_update", "sessionId": "child", "title": "Worker",
            "description": "Working", "state": ["state": "running"], "capabilities": ["cancel": JSONRecord()],
            "cwd": "/work", "additionalDirectories": ["/old"], "_meta": false,
        ]
        try transport.emit([
            ["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": "root", "update": first]]
        ])
        var stream = client.rpc.inboundStream().makeAsyncIterator()
        guard case .notification(let announcement)? = await stream.next() else {
            return XCTFail("Expected child announcement")
        }
        let child = try XCTUnwrap(client.observeReceivedSubagent(announcement))
        XCTAssertEqual(child.parentID, "root")
        XCTAssertEqual(child.cwd, "/work")
        XCTAssertEqual(child.additionalDirectories, ["/old"])
        XCTAssertTrue(child.canCancel)
        XCTAssertNil(child.metadata)

        let annotated = try XCTUnwrap(ACPSubagentUpdate(["sessionId": "child", "_meta": ["keep": true]]))
        XCTAssertNotNil(client.observeSubagent(parentID: "root", update: annotated))
        let malformed = try XCTUnwrap(
            ACPSubagentUpdate([
                "sessionId": "child", "title": 5, "description": false, "state": ["state": 7],
                "capabilities": true, "_meta": [], "cwd": "/work/child", "additionalDirectories": [],
            ]))
        let projected = try XCTUnwrap(client.observeSubagent(parentID: "root", update: malformed))
        XCTAssertEqual(projected.title, "Worker")
        XCTAssertEqual(projected.description, "Working")
        XCTAssertEqual(projected.state?.record["state"] as? String, "running")
        XCTAssertEqual(projected.metadata?.record["keep"] as? Bool, true)
        XCTAssertTrue(projected.canCancel)
        XCTAssertEqual(projected.cwd, "/work/child")
        XCTAssertEqual(projected.additionalDirectories, [])

        let null = NSNull()
        let clear = try XCTUnwrap(
            ACPSubagentUpdate([
                "sessionId": "child", "title": null, "description": null, "state": null,
                "capabilities": null, "_meta": null, "cwd": null, "additionalDirectories": null,
            ]))
        let cleared = try XCTUnwrap(client.observeSubagent(parentID: "root", update: clear))
        XCTAssertNil(cleared.title)
        XCTAssertNil(cleared.description)
        XCTAssertNil(cleared.state)
        XCTAssertNil(cleared.metadata)
        XCTAssertFalse(cleared.canCancel)
        XCTAssertNil(cleared.cwd)
        XCTAssertNil(cleared.additionalDirectories)

        XCTAssertNil(ACPSubagentUpdate(["title": "Missing ID"]))
        XCTAssertNil(ACPSubagentUpdate(["sessionId": "child", "cwd": "relative", "_meta": null]))
        XCTAssertNil(ACPSubagentUpdate(["sessionId": "child", "additionalDirectories": ["/work", false]]))
        XCTAssertNil(ACPSubagentUpdate(["sessionId": "child", "additionalDirectories": ["/work", "relative"]]))
    }

    func testReceiveSeparatesHistoricalLoadCapabilitiesFromLiveResumeCapabilities() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let handshake = Task {
            try await client.initialize(
                info: .init(name: "test", version: "1"),
                capabilities: ACPClientSessionCapabilities(subagents: true).adding())
        }
        let initialize = try transport.nextWrite()
        try transport.result(
            for: initialize,
            [
                "protocolVersion": 1,
                "agentCapabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]],
            ])
        _ = try await handshake.value
        let opened = try client.start(.newSession(cwd: "/work"))
        try transport.result(for: transport.nextWrite(), ["sessionId": "root"])
        _ = try await client.rpc.awaitResponse(id: opened)
        let historical = expectation(description: "Historical announcement")
        let current = expectation(description: "Current announcement")
        let preResume = expectation(description: "Announcement while resuming")
        let consumer = Task {
            try await client.receive { notification in
                let record = notification.params["update"] as? JSONRecord
                switch record?["title"] as? String {
                case "historical":
                    XCTAssertEqual(client.subagent("child", belongingTo: "root")?.canCancel, false)
                    historical.fulfill()
                case "current":
                    XCTAssertEqual(client.subagent("child", belongingTo: "root")?.canCancel, true)
                    current.fulfill()
                case "resuming":
                    XCTAssertEqual(client.subagent("child", belongingTo: "root")?.canCancel, false)
                    preResume.fulfill()
                default: break
                }
            }
        }
        defer { consumer.cancel() }
        func announcement(_ title: String) -> JSONRecord {
            [
                "jsonrpc": "2.0", "method": "session/update",
                "params": [
                    "sessionId": "root",
                    "update": [
                        "sessionUpdate": "subagent_update", "sessionId": "child",
                        "capabilities": ["cancel": JSONRecord()], "title": title,
                    ],
                ],
            ]
        }

        XCTAssertTrue(client.beginSessionRecovery("root"))
        let boundary = JSONRPCResponseBoundary()
        let load = try client.start(.loadSession(id: "root", cwd: "/work"), responseBoundary: boundary)
        let loadFrame = try transport.nextWrite()
        try transport.emit([announcement("historical")])
        await fulfillment(of: [historical], timeout: 2)
        try transport.result(for: loadFrame, [:])
        _ = try await client.rpc.awaitResponse(id: load)
        XCTAssertNotNil(boundary.observedResponse)
        client.finishSessionRecovery("root", succeeded: true)
        XCTAssertEqual(client.subagent("child", belongingTo: "root")?.canCancel, false)
        try transport.emit([announcement("current")])
        await fulfillment(of: [current], timeout: 2)

        let resume = Task { try await client.call(.resumeSession(id: "root", cwd: "/work")) }
        let resumeFrame = try transport.nextWrite()
        try transport.emit([announcement("resuming")])
        await fulfillment(of: [preResume], timeout: 2)
        try transport.result(for: resumeFrame, [:])
        _ = try await resume.value
        XCTAssertEqual(client.subagent("child", belongingTo: "root")?.canCancel, true)
    }

    func testCustomRecoveryDoesNotProjectBufferedHistoricalChildStateAsLive() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initializeSubagentClient(client, transport: transport)
        let opened = try client.start(.newSession(cwd: "/work"))
        try transport.result(for: transport.nextWrite(), ["sessionId": "root"])
        _ = try await client.rpc.awaitResponse(id: opened)
        XCTAssertTrue(client.beginSessionRecovery("root"))
        let load = try client.start(
            .loadSession(id: "root", cwd: "/work"), responseBoundary: JSONRPCResponseBoundary())
        let frame = try transport.nextWrite()
        try transport.emit([
            childAnnouncement("child", parent: "root", state: ["state": "running"]),
            childAnnouncement("nested", parent: "child", state: ["state": "running"]),
            ["jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"]), "result": [:]],
        ])
        _ = try await client.rpc.awaitResponse(id: load)
        for message in client.rpc.drainInbound().messages {
            guard case .notification(let notification) = message else { return XCTFail("Expected a notification") }
            XCTAssertEqual(client.observeReceivedSubagent(notification)?.canCancel, false)
        }
        client.finishSessionRecovery("root", succeeded: true)
        for id in ["child", "nested"] {
            XCTAssertEqual(client.subagent(id, belongingTo: "root")?.canCancel, false)
            XCTAssertNil(client.subagent(id, belongingTo: "root")?.state)
            XCTAssertThrowsError(try client.cancelPrompt(sessionID: id))
        }
    }

    func testFailedRecoveryLeavesActiveRootAbleToAcceptFreshAnnouncements() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initializeSubagentClient(client, transport: transport)
        let opened = try client.start(.newSession(cwd: "/work"))
        try transport.result(for: transport.nextWrite(), ["sessionId": "root"])
        _ = try await client.rpc.awaitResponse(id: opened)
        let recovery = try client.start(.resumeSession(id: "root", cwd: "/work"))
        let request = try transport.nextWrite()
        try transport.emit([
            childAnnouncement("during-recovery", parent: "root"),
            ["jsonrpc": "2.0", "id": try XCTUnwrap(request["id"]), "error": ["code": -32603, "message": "Rejected"]],
            childAnnouncement("fresh", parent: "root"),
        ])
        _ = try await client.rpc.awaitResponse(id: recovery)
        let fresh = expectation(description: "Fresh child reached the receive loop")
        let consumer = Task {
            try await client.receive { notification in
                let update = notification.params["update"] as? JSONRecord
                if update?["sessionId"] as? String == "fresh" { fresh.fulfill() }
            }
        }
        defer { consumer.cancel() }
        await fulfillment(of: [fresh], timeout: 2)
        XCTAssertNil(client.subagent("during-recovery", belongingTo: "root"))
        XCTAssertEqual(client.subagent("fresh", belongingTo: "root")?.canCancel, true)

        let metadata: JSONRecord = ["com.example/child": true]
        for (fields, expected) in [
            (["_meta": metadata] as JSONRecord, ACPWireObject(metadata)), ([:], ACPWireObject(metadata)),
            (["_meta": NSNull()], nil),
        ] {
            var update = fields
            update["sessionId"] = "fresh"
            let announcement = try XCTUnwrap(ACPSubagentUpdate(update))
            XCTAssertEqual(client.observeSubagent(parentID: "root", update: announcement)?.metadata, expected)
        }
    }

    func testNewSessionRegistersAnnouncementsEvenWhenRawConsumerRunsFirst() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initializeSubagentClient(client, transport: transport)
        let announced = expectation(description: "Raw consumer saw both announcements")
        announced.expectedFulfillmentCount = 2
        let consumer = Task { try await client.receive { _ in announced.fulfill() } }
        defer { consumer.cancel() }

        let opening = Task { try await client.call(.newSession(cwd: "/work")) }
        let frame = try transport.nextWrite()
        try transport.emit([childAnnouncement("child", parent: "root"), childAnnouncement("nested", parent: "child")])
        await fulfillment(of: [announced], timeout: 2)
        XCTAssertNil(client.subagent("child", belongingTo: "root"))
        try transport.result(for: frame, ["sessionId": "root"])
        _ = try await opening.value
        XCTAssertEqual(client.subagent("child", belongingTo: "root")?.canCancel, true)
        XCTAssertEqual(client.subagent("nested", belongingTo: "root")?.parentID, "child")
    }

    func testCloseRemovesDescendantControlBeforeResponseReturns() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initializeSubagentClient(client, transport: transport)
        XCTAssertTrue(client.bindRootSession("root"))
        let child = try XCTUnwrap(ACPSubagentUpdate(["sessionId": "child", "capabilities": ["cancel": JSONRecord()]]))
        let nested = try XCTUnwrap(
            ACPSubagentUpdate(["sessionId": "nested", "capabilities": ["cancel": JSONRecord()]]))
        XCTAssertEqual(client.observeSubagent(parentID: "root", update: child)?.canCancel, true)
        XCTAssertEqual(client.observeSubagent(parentID: "child", update: nested)?.canCancel, true)

        let closing = Task.detached { try client.request(.closeSession(id: "root"), timeout: 2) }
        let frame = try transport.nextWrite()
        XCTAssertThrowsError(try client.cancelPrompt(sessionID: "nested"))
        try transport.result(for: frame, [:])
        _ = try await closing.value
        XCTAssertNil(client.subagent("child", belongingTo: "root"))
        XCTAssertNil(client.subagent("nested", belongingTo: "root"))
        XCTAssertThrowsError(try client.cancelPrompt(sessionID: "nested"))
    }

    func testLateCloseRetiresSubagentsAndDoesNotSuspendARecoveredGeneration() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initializeSubagentClient(client, transport: transport)
        let opened = try client.start(.newSession(cwd: "/work"))
        try transport.result(for: transport.nextWrite(), ["sessionId": "root"])
        _ = try await client.rpc.awaitResponse(id: opened)
        let child = try XCTUnwrap(ACPSubagentUpdate(["sessionId": "child", "capabilities": ["cancel": JSONRecord()]]))
        XCTAssertEqual(client.observeSubagent(parentID: "root", update: child)?.canCancel, true)
        let close = Task { try await client.closeSession(id: "root") }
        let frame = try transport.nextWrite()
        let requestID = try XCTUnwrap(JSONRPCID(jsonValue: frame["id"]))
        XCTAssertTrue(client.rpc.cancelPendingRequest(requestID))
        do {
            _ = try await close.value
            XCTFail("Expected the local close waiter to be cancelled")
        } catch is CancellationError {}
        try transport.emit([
            ["jsonrpc": "2.0", "id": requestID.jsonValue, "result": JSONRecord()],
            ["jsonrpc": "2.0", "method": "_example/barrier"],
        ])
        XCTAssertEqual(client.rpc.waitInbound(timeout: 2).messages.count, 1)
        XCTAssertNil(client.subagent("child", belongingTo: "root"))

        let resume = try client.start(.resumeSession(id: "root", cwd: "/work"))
        let recovery = try transport.nextWrite()
        try transport.emit([
            childAnnouncement("child", parent: "root"),
            ["jsonrpc": "2.0", "id": try XCTUnwrap(recovery["id"]), "result": JSONRecord()],
        ])
        _ = try await client.rpc.awaitResponse(id: resume)
        XCTAssertEqual(client.subagent("child", belongingTo: "root")?.canCancel, true)
    }

    func testCloseRejectedBeforeFirstBytePreservesLiveChildControl() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initializeSubagentClient(client, transport: transport)
        XCTAssertTrue(client.bindRootSession("root"))
        let child = try XCTUnwrap(ACPSubagentUpdate(["sessionId": "child", "capabilities": ["cancel": JSONRecord()]]))
        XCTAssertEqual(client.observeSubagent(parentID: "root", update: child)?.canCancel, true)
        transport.rejectNextFirstByte()
        do {
            _ = try await client.call(.closeSession(id: "root"))
            XCTFail("Expected a local write rejection")
        } catch {
            XCTAssertEqual(String(describing: error), "Test transport rejected before the first byte")
        }
        try client.cancelPrompt(sessionID: "child")
        XCTAssertEqual(try transport.nextWrite()["method"] as? String, "session/cancel")
    }

    func testUnreadResumeAnnouncementsCannotAuthorizeNextGeneration() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport, maximumQueueCount: 1)
        let client = ACPClient(rpc: rpc)
        defer { client.close() }
        try await initializeSubagentClient(client, transport: transport)

        let first = Task { try await client.call(.resumeSession(id: "root", cwd: "/work")) }
        let firstFrame = try transport.nextWrite()
        try transport.emit([
            childAnnouncement("child", parent: "root"),
            ["jsonrpc": "2.0", "id": try XCTUnwrap(firstFrame["id"]), "result": [:]],
            ["jsonrpc": "2.0", "method": "session/update", "params": [:]],
            childAnnouncement("late", parent: "root"),
        ])
        _ = try await first.value
        XCTAssertEqual(client.subagent("child", belongingTo: "root")?.canCancel, true)

        let second = Task { try await client.call(.resumeSession(id: "root", cwd: "/work")) }
        let secondFrame = try transport.nextWrite()
        let announced = expectation(description: "Consumer drained the previous batch")
        announced.expectedFulfillmentCount = 3
        let consumer = Task { try await client.receive { _ in announced.fulfill() } }
        defer { consumer.cancel() }
        await fulfillment(of: [announced], timeout: 2)
        try transport.result(for: secondFrame, [:])
        _ = try await second.value
        XCTAssertNil(client.subagent("child", belongingTo: "root"))
        XCTAssertNil(client.subagent("late", belongingTo: "root"))
        XCTAssertThrowsError(try client.cancelPrompt(sessionID: "child"))
    }

    func testTerminalTransportPathsInvalidateChildSnapshotsAndWrites() async throws {
        for end in ["client close", "RPC close", "EOF", "invalid frame"] {
            let transport = TestTransport()
            let client = ACPClient(transport: transport)
            defer { client.close() }
            try await initializeSubagentClient(client, transport: transport)
            XCTAssertTrue(client.bindRootSession("root"))
            let live = try XCTUnwrap(
                ACPSubagentUpdate([
                    "sessionId": "child", "state": ["state": "running"], "capabilities": ["cancel": JSONRecord()],
                ]))
            XCTAssertEqual(client.observeSubagent(parentID: "root", update: live)?.canCancel, true, end)
            switch end {
            case "client close": client.close()
            case "RPC close": client.rpc.close()
            case "EOF":
                transport.close()
                try await client.receive { _ in }
            default:
                transport.emitRaw([Data(#"{"jsonrpc":"2.0","id":1,"result":{},"error":{}}"#.utf8)])
                do {
                    try await client.receive { _ in }
                    XCTFail("Expected the protocol stream to fail")
                } catch {}
            }
            XCTAssertNil(client.subagent("child", belongingTo: "root"), end)
            XCTAssertNil(client.observeSubagent(parentID: "root", update: live), end)
            XCTAssertThrowsError(try client.cancelPrompt(sessionID: "child"), end)
            XCTAssertFalse(client.bindRootSession("other"), end)
        }
    }

    func testAlreadyReceivedChildOutcomeCanBeProjectedAfterEOF() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initializeSubagentClient(client, transport: transport)
        XCTAssertTrue(client.bindRootSession("root"))
        try transport.emit([
            childAnnouncement("child", parent: "root"),
            [
                "jsonrpc": "2.0", "method": "session/update",
                "params": [
                    "sessionId": "root",
                    "update": [
                        "sessionUpdate": "subagent_update", "sessionId": "child",
                        "state": ["state": "idle", "stopReason": "completed"],
                    ],
                ],
            ],
        ])
        transport.close()
        let deadline = ContinuousClock.now + .seconds(2)
        while !client.rpc.isTransportEnding, .now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(client.rpc.isTransportEnding)
        let buffered = client.rpc.drainInbound().messages
        XCTAssertEqual(buffered.count, 2)
        for message in buffered {
            if case .notification(let announcement) = message {
                XCTAssertEqual(client.observeReceivedSubagent(announcement)?.canCancel, false)
            }
        }
        XCTAssertNil(client.subagent("child", belongingTo: "root"))
        XCTAssertThrowsError(try client.cancelPrompt(sessionID: "child"))
        let displayed = try XCTUnwrap(client.subagentForDisplay("child", belongingTo: "root"))
        XCTAssertEqual(displayed.state?.record["stopReason"] as? String, "completed")
    }

    private func initializeSubagentClient(_ client: ACPClient, transport: TestTransport) async throws {
        let handshake = Task {
            try await client.initialize(
                info: .init(name: "test", version: "1"),
                capabilities: ACPClientSessionCapabilities(subagents: true).adding())
        }
        try transport.result(
            for: transport.nextWrite(),
            [
                "protocolVersion": 1,
                "agentCapabilities": ["loadSession": true, "sessionCapabilities": ["close": [:], "resume": [:]]],
            ])
        _ = try await handshake.value
    }

    private func childAnnouncement(_ child: String, parent: String, state: JSONRecord? = nil) -> JSONRecord {
        var update: JSONRecord = [
            "sessionUpdate": "subagent_update", "sessionId": child, "capabilities": ["cancel": JSONRecord()],
        ]
        update["state"] = state
        return [
            "jsonrpc": "2.0", "method": "session/update",
            "params": ["sessionId": parent, "update": update],
        ]
    }

    func testResponseBoundaryAlsoOrdersReverseRequests() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport)
        defer { rpc.close() }
        let boundary = JSONRPCResponseBoundary()
        let id = try rpc.sendRequest(method: "session/load", responseBoundary: boundary)
        _ = try transport.nextWrite()
        try transport.emit([
            ["jsonrpc": "2.0", "method": "session/update", "params": [:]],
            ["jsonrpc": "2.0", "id": id.jsonValue, "result": [:]],
            ["jsonrpc": "2.0", "id": 99, "method": "_test/reverseRequest", "params": [:]],
        ])
        _ = try await rpc.awaitResponse(id: id, timeout: 2)
        let order = try XCTUnwrap(boundary.observedResponse?.receiveOrder)
        var inbound = rpc.waitInbound(timeout: 2).messages
        if inbound.count == 1 { inbound += rpc.waitInbound(timeout: 2).messages }
        XCTAssertEqual(inbound.count, 2)
        XCTAssertLessThan(try XCTUnwrap(inbound.first?.receiveOrder), order)
        XCTAssertGreaterThan(try XCTUnwrap(inbound.last?.receiveOrder), order)
    }
}
