import ACP
import Foundation
import XCTest

final class ACPSessionControlsTests: XCTestCase, @unchecked Sendable {
    func testInjectedFirstByteCanCheckEndingDuringSessionControlWrite() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        var writeBlocked = false
        defer { if !writeBlocked { client.close() } }
        try await initialize(client, transport: transport, capabilities: [:])
        try await openControlledSession(client, transport: transport)

        transport.checkEndingInsideWrite()
        let written = XCTestExpectation(description: "Session control admission completes")
        let request = Task {
            defer { written.fulfill() }
            return try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "active"))
        }
        // close() also needs the connection lock. Let a regressed write time out the test.
        writeBlocked = true
        guard await XCTWaiter.fulfillment(of: [written], timeout: 2) == .completed else {
            return XCTFail("The first-byte write did not return")
        }
        writeBlocked = false
        let id = try await request.value
        let frame = try transport.nextWrite()
        XCTAssertEqual(frame["method"] as? String, ACPProtocol.Method.sessionSetConfigOption)
        try transport.result(for: frame, [:])
        _ = try await client.rpc.awaitResponse(id: id)
    }

    func testSessionModeModelsAndRestrictedSetterFrame() async throws {
        let modes: JSONRecord = [
            "currentModeId": "ask",
            "availableModes": [
                ["id": "ask", "name": "Ask", "description": "Ask first"],
                ["id": "code", "name": "Code"],
            ],
        ]
        let state = try XCTUnwrap(ACPSessionModeState.parseSetupResult(["modes": modes]))
        XCTAssertEqual(state.currentModeID, "ask")
        XCTAssertEqual(state.availableModes.map(\.id), ["ask", "code"])
        XCTAssertEqual(state.availableModes.first?.description, "Ask first")
        XCTAssertNil(ACPSessionModeState.parseSetupResult(["modes": ["availableModes": []]]))
        XCTAssertEqual(
            ACPCurrentModeUpdate(["sessionUpdate": "current_mode_update", "currentModeId": "code"])?.currentModeID,
            "code")

        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: ["subagents": JSONRecord()])
        let opening = Task { try await client.call(.newSession(cwd: "/work")) }
        try transport.result(for: transport.nextWrite(), ["sessionId": "root", "modes": modes])
        _ = try await opening.value
        let child = try XCTUnwrap(ACPSubagentUpdate(["sessionId": "child"]))
        XCTAssertNotNil(client.observeSubagent(parentID: "root", update: child))
        XCTAssertThrowsError(try client.start(.setMode(sessionID: "child", modeID: "code"))) {
            XCTAssertEqual($0 as? ACPClientError, .restrictedChildSession("child"))
        }
        XCTAssertThrowsError(try client.start(.setMode(sessionID: "root", modeID: "unknown"))) {
            XCTAssertEqual($0 as? ACPClientError, .invalidParameters("modeId"))
        }
        let request = Task { try await client.call(.setMode(sessionID: "root", modeID: "code")) }
        let frame = try transport.nextWrite()
        XCTAssertEqual(frame["method"] as? String, "session/set_mode")
        XCTAssertEqual(frame["params"] as? [String: String], ["sessionId": "root", "modeId": "code"])
        try transport.result(for: frame, [:])
        _ = try await request.value
    }

    func testSelectValuesFollowWireSnapshotsAndSessionIsolation() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: [:])
        func options(_ value: String) -> [JSONRecord] {
            [
                [
                    "id": "model", "name": "Model", "type": "select", "currentValue": value,
                    "options": [["group": "group", "name": "Models", "options": [["value": value, "name": value]]]],
                ]
            ]
        }
        for (id, value) in [("one", "alpha"), ("two", "beta"), ("three", "")] {
            let opening = try client.start(.newSession(cwd: "/work"))
            try transport.result(for: transport.nextWrite(), ["sessionId": id, "configOptions": options(value)])
            _ = try await client.rpc.awaitResponse(id: opening)
        }

        let emptySelection = try client.start(.setConfigOption(sessionID: "three", configID: "model", value: ""))
        let emptySelectionFrame = try transport.nextWrite()
        XCTAssertEqual((emptySelectionFrame["params"] as? JSONRecord)?["value"] as? String, "")
        try transport.result(for: emptySelectionFrame, ["configOptions": options("")])
        _ = try await client.rpc.awaitResponse(id: emptySelection)

        XCTAssertThrowsError(try client.start(.setConfigOption(sessionID: "one", configID: "unknown", value: "alpha")))
        {
            XCTAssertEqual($0 as? ACPClientError, .invalidParameters("configId"))
        }
        do {
            _ = try await client.call(.setConfigOption(sessionID: "one", configID: "model", value: "beta"))
            XCTFail("A choice from another session must not reach the wire")
        } catch { XCTAssertEqual(error as? ACPClientError, .invalidParameters("value")) }
        XCTAssertThrowsError(try client.request(.setConfigOption(sessionID: "one", configID: "model", value: true))) {
            XCTAssertEqual($0 as? ACPClientError, .invalidParameters("value"))
        }
        let accepted = try client.start(.setConfigOption(sessionID: "one", configID: "model", value: "alpha"))
        let request = try transport.nextWrite()
        XCTAssertEqual((request["params"] as? JSONRecord)?["value"] as? String, "alpha")
        try transport.result(for: request, ["configOptions": options("gamma")])
        _ = try await client.rpc.awaitResponse(id: accepted)
        XCTAssertThrowsError(try client.start(.setConfigOption(sessionID: "one", configID: "model", value: "alpha")))

        transport.pauseWrites(true)
        defer { transport.pauseWrites(false) }
        let suspended = Task {
            try await client.call(.setConfigOption(sessionID: "one", configID: "model", value: "gamma"))
        }
        XCTAssertTrue(transport.waitForPausedWrite())
        try transport.emit([
            [
                "jsonrpc": "2.0", "method": "session/update",
                "params": [
                    "sessionId": "one",
                    "update": ["sessionUpdate": "config_option_update", "configOptions": [JSONRecord]()],
                ] as JSONRecord,
            ]
        ])
        XCTAssertEqual(client.rpc.waitInbound(timeout: 2).messages.count, 1)
        transport.pauseWrites(false)
        do {
            _ = try await suspended.value
            XCTFail("A queued selection must be revalidated against the latest snapshot")
        } catch { XCTAssertEqual(error as? ACPClientError, .invalidParameters("configId")) }
        XCTAssertThrowsError(try client.start(.setConfigOption(sessionID: "one", configID: "model", value: "gamma")))
        let other = try client.start(.setConfigOption(sessionID: "two", configID: "model", value: "beta"))
        try transport.result(for: transport.nextWrite(), ["configOptions": options("beta")])
        _ = try await client.rpc.awaitResponse(id: other)
    }

    func testAbandonedSetterReceiptsUpdateBothKindsBySessionAndReceiveOrder() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: [:])
        try await openControlledSession(client, transport: transport)
        let other = try client.start(.newSession(cwd: "/work"))
        try transport.result(
            for: transport.nextWrite(), ["sessionId": "other", "configOptions": configOptions("other")])
        _ = try await client.rpc.awaitResponse(id: other)

        let select = ACPCall.setConfigOption(sessionID: "root", configID: "model", value: "active")
        XCTAssertThrowsError(try client.request(select, timeout: 0)) {
            XCTAssertEqual(String(describing: $0), "Deadline exceeded; outcome unknown")
        }
        let selectWrite = try transport.nextWrite()
        let boolean = Task { try await client.call(.setConfigOption(sessionID: "root", configID: "fast", value: true)) }
        let booleanWrite = try transport.nextWrite()
        boolean.cancel()
        do {
            _ = try await boolean.value
            XCTFail("The local waiter should finish with cancellation")
        } catch is CancellationError {}

        let barrier = try client.rpc.sendRequest(method: "_test/barrier")
        _ = try transport.nextWrite()
        try transport.emit([
            configUpdate(configOptions("notified")),
            [
                "jsonrpc": "2.0", "id": try XCTUnwrap(booleanWrite["id"]),
                "result": ["configOptions": configOptions("boolean")],
            ],
            ["jsonrpc": "2.0", "id": barrier.jsonValue, "result": [:]],
        ])
        _ = try await client.rpc.awaitResponse(id: barrier)
        XCTAssertThrowsError(
            try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "notified")))
        let current = try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "boolean"))
        try transport.result(for: transport.nextWrite(), [:])
        _ = try await client.rpc.awaitResponse(id: current)

        let nextBarrier = try client.rpc.sendRequest(method: "_test/barrier")
        _ = try transport.nextWrite()
        try transport.emit([
            [
                "jsonrpc": "2.0", "id": try XCTUnwrap(selectWrite["id"]),
                "result": ["configOptions": configOptions("late", booleanID: "late-fast")],
            ],
            ["jsonrpc": "2.0", "id": nextBarrier.jsonValue, "result": [:]],
        ])
        _ = try await client.rpc.awaitResponse(id: nextBarrier)
        XCTAssertEqual(client.rpc.bufferStatus.bufferedResponses, 0)
        XCTAssertEqual(client.rpc.bufferStatus.pendingRequests, 0)
        XCTAssertThrowsError(try client.start(select))
        XCTAssertThrowsError(try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "boolean")))
        XCTAssertThrowsError(try client.start(.setConfigOption(sessionID: "root", configID: "fast", value: true)))
        XCTAssertThrowsError(try client.start(.setConfigOption(sessionID: "other", configID: "late-fast", value: true)))
        for call in [
            ACPCall.setConfigOption(sessionID: "root", configID: "model", value: "late"),
            .setConfigOption(sessionID: "root", configID: "late-fast", value: true),
            .setConfigOption(sessionID: "other", configID: "model", value: "other"),
        ] {
            let id = try client.start(call)
            try transport.result(for: transport.nextWrite(), [:])
            _ = try await client.rpc.awaitResponse(id: id)
        }

        XCTAssertEqual(client.rpc.drainInbound().messages.count, 1)
        try transport.emit([configUpdate(configOptions("newer"))])
        XCTAssertEqual(client.rpc.waitInbound(timeout: 2).messages.count, 1)
        XCTAssertThrowsError(try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "late")))
    }

    func testAbandonedSetterReceiptsHaveBoundedCapacityAndReleaseOnError() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: [:])
        try await openControlledSession(client, transport: transport)

        let call = ACPCall.setConfigOption(sessionID: "root", configID: "model", value: "active")
        var abandoned: [JSONRPCID] = []
        for _ in 0..<64 {
            let id = try client.start(call)
            _ = try transport.nextWrite()
            XCTAssertTrue(client.rpc.cancelPendingRequest(id))
            abandoned.append(id)
        }
        XCTAssertThrowsError(try client.start(call)) {
            XCTAssertEqual(String(describing: $0), "Too many unsettled session configuration setters")
        }
        XCTAssertFalse(transport.hasQueuedWrites)
        let barrier = try client.rpc.sendRequest(method: "_test/barrier")
        _ = try transport.nextWrite()
        try transport.emit([
            [
                "jsonrpc": "2.0", "id": abandoned[0].jsonValue,
                "error": ["code": -32602, "message": "Rejected"],
            ],
            ["jsonrpc": "2.0", "id": barrier.jsonValue, "result": [:]],
        ])
        _ = try await client.rpc.awaitResponse(id: barrier)
        let accepted = try client.start(call)
        try transport.result(for: transport.nextWrite(), ["configOptions": configOptions("active")])
        _ = try await client.rpc.awaitResponse(id: accepted)
    }

    func testRecoveryExcludesEarlierFramesBlockedByInboundBackpressure() async throws {
        for useResume in [false, true] {
            for includeRecoveryUpdate in [false, true] {
                let transport = TestTransport()
                let rpc = JSONRPCConnection(transport: transport, maximumQueueCount: 1)
                let client = ACPClient(rpc: rpc, managesIncomingRequests: true)
                defer { client.close() }
                try await initialize(
                    client, transport: transport, capabilities: ["subagents": JSONRecord()],
                    agent: ["loadSession": true, "sessionCapabilities": ["resume": [:]]])
                try await openControlledSession(client, transport: transport)
                let marker: JSONRecord = ["jsonrpc": "2.0", "method": "_test/marker"]
                try transport.emit([marker, marker, configUpdate(configOptions("stale"))])
                rpc.waitForInboundActivity(timeout: 2)
                XCTAssertEqual(rpc.bufferStatus.inbound, 1)

                let recovering = Task {
                    try await client.call(
                        useResume
                            ? .resumeSession(id: "root", cwd: "/work") : .loadSession(id: "root", cwd: "/work"))
                }
                let request = try transport.nextWrite()
                if includeRecoveryUpdate { try transport.emit([configUpdate(configOptions("recovered"))]) }
                try transport.result(for: request, [:])
                for _ in 0..<(includeRecoveryUpdate ? 4 : 3) {
                    XCTAssertEqual(rpc.waitInbound(timeout: 2).messages.count, 1)
                }
                let response = try await recovering.value
                XCTAssertFalse(response.isError)
                for value in ["active", "stale"] {
                    XCTAssertThrowsError(
                        try client.start(.setConfigOption(sessionID: "root", configID: "model", value: value)))
                }
                let boolean = ACPCall.setConfigOption(sessionID: "root", configID: "fast", value: true)
                if includeRecoveryUpdate {
                    for choice in [.setConfigOption(sessionID: "root", configID: "model", value: "recovered"), boolean]
                    {
                        let id = try client.start(choice)
                        try transport.result(for: transport.nextWrite(), [:])
                        _ = try await rpc.awaitResponse(id: id)
                    }
                } else {
                    XCTAssertThrowsError(try client.start(boolean))
                }
            }
        }
    }

    func testSelectProtocolIDsUseOriginalUTF8InMixedConfiguration() async throws {
        let composed = "\u{e9}"
        let decomposed = "e\u{301}"
        let first = ["value": composed, "name": "Composed"]
        let second = ["value": decomposed, "name": "Decomposed"]
        let boolean: JSONRecord = ["id": "fast", "name": "Fast", "type": "boolean", "currentValue": true]
        var select = configOptions(composed)[0]
        select["options"] = [first, second]
        XCTAssertEqual(
            ACPConfigOption.parse(select)?.options.map { Data($0.value.utf8) },
            [Data(composed.utf8), Data(decomposed.utf8)])
        select["options"] = [
            ["group": composed, "name": "First", "options": [first]],
            ["group": decomposed, "name": "Second", "options": [second]],
        ]
        let options = [select, boolean]
        let parsed = try XCTUnwrap(ACPSessionConfigOption.parseList(options))
        XCTAssertEqual(parsed.count, 2)
        XCTAssertNotEqual(
            ACPConfigSelectOption(value: composed, name: "Same"),
            ACPConfigSelectOption(value: decomposed, name: "Same"))
        XCTAssertNotEqual(
            ACPConfigSelectOption(value: "same", name: "Same", groupID: composed),
            ACPConfigSelectOption(value: "same", name: "Same", groupID: decomposed))
        var changed = select
        changed["currentValue"] = decomposed
        XCTAssertNotEqual(parsed, try XCTUnwrap(ACPSessionConfigOption.parseList([changed, boolean])))
        var duplicate = select
        duplicate["options"] = [first, first]
        XCTAssertEqual(ACPConfigOption.parse(duplicate)?.options.map(\.value), [composed])
        XCTAssertEqual(ACPSessionConfigOption.parseList([duplicate, boolean])?.count, 2)

        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: [:])
        let opening = try client.start(.newSession(cwd: "/work"))
        try transport.result(for: transport.nextWrite(), ["sessionId": "root", "configOptions": options])
        _ = try await client.rpc.awaitResponse(id: opening)
        for value in [composed, decomposed] {
            let id = try client.start(.setConfigOption(sessionID: "root", configID: "model", value: value))
            let params = try XCTUnwrap(try transport.nextWrite()["params"] as? JSONRecord)
            let wireValue = try XCTUnwrap(params["value"] as? String)
            XCTAssertEqual(Data(wireValue.utf8), Data(value.utf8))
            try transport.emit([["jsonrpc": "2.0", "id": id.jsonValue, "result": ["configOptions": options]]])
            _ = try await client.rpc.awaitResponse(id: id)
        }
        let id = try client.start(.setConfigOption(sessionID: "root", configID: "fast", value: false))
        try transport.result(for: transport.nextWrite(), ["configOptions": options])
        _ = try await client.rpc.awaitResponse(id: id)
    }

    func testLateSelectReplyFromPreviousSessionGenerationCannotReplaceRestoredChoices() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: [:], agent: ["loadSession": true])
        func options(_ value: String) -> [JSONRecord] {
            [
                [
                    "id": "model", "name": "Model", "type": "select", "currentValue": value,
                    "options": [["value": value, "name": value]],
                ]
            ]
        }
        let opened = try client.start(.newSession(cwd: "/work"))
        try transport.result(for: transport.nextWrite(), ["sessionId": "root", "configOptions": options("before")])
        _ = try await client.rpc.awaitResponse(id: opened)
        let oldSet = try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "before"))
        let oldWrite = try transport.nextWrite()
        let abandoned = try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "before"))
        let abandonedWrite = try transport.nextWrite()
        XCTAssertTrue(client.rpc.cancelPendingRequest(abandoned))
        let loading = try client.start(.loadSession(id: "root", cwd: "/work"))
        try transport.result(for: transport.nextWrite(), ["configOptions": options("after")])
        _ = try await client.rpc.awaitResponse(id: loading)
        try transport.result(for: abandonedWrite, ["configOptions": options("before")])
        try transport.result(for: oldWrite, ["configOptions": options("before")])
        let oldReceipt = try await client.rpc.awaitResponse(id: oldSet)
        XCTAssertFalse(oldReceipt.isError)
        XCTAssertThrowsError(try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "before")))
        let newSet = try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "after"))
        try transport.result(for: transport.nextWrite(), ["configOptions": options("after")])
        _ = try await client.rpc.awaitResponse(id: newSet)
    }

    func testDeleteHistoryPreservesActiveModeAndConfiguration() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(
            client, transport: transport, capabilities: [:], agent: ["sessionCapabilities": ["delete": [:]]])
        try await openControlledSession(client, transport: transport)

        let deletion = Task { try await client.deleteSession(id: "root") }
        try transport.result(for: transport.nextWrite(), [:])
        let receipt = try await deletion.value
        XCTAssertEqual(receipt, .confirmed(metadata: nil))
        try await verifyActiveControls(client, transport: transport)
    }

    func testRejectedLoadAndResumeDiscardStagedConfigurationAndPreserveActiveControls() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(
            client, transport: transport, capabilities: ["subagents": JSONRecord()],
            agent: ["loadSession": true, "sessionCapabilities": ["resume": [:]]])
        try await openControlledSession(client, transport: transport)

        for loadsHistory in [true, false] {
            let recovering = Task {
                try await client.call(
                    loadsHistory ? .loadSession(id: "root", cwd: "/work") : .resumeSession(id: "root", cwd: "/work"))
            }
            let frame = try transport.nextWrite()
            XCTAssertEqual(frame["method"] as? String, loadsHistory ? "session/load" : "session/resume")
            XCTAssertThrowsError(
                try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "active")))
            try transport.emit([
                [
                    "jsonrpc": "2.0", "method": "session/update",
                    "params": [
                        "sessionId": "root",
                        "update": ["sessionUpdate": "config_option_update", "configOptions": configOptions("staged")],
                    ] as JSONRecord,
                ],
                [
                    "jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"]),
                    "error": ["code": -32602, "message": "Rejected"],
                ],
            ])
            let response = try await recovering.value
            XCTAssertEqual(response.error?.code, -32602)
            XCTAssertThrowsError(
                try client.start(.setConfigOption(sessionID: "root", configID: "model", value: "staged")))
            try await verifyActiveControls(client, transport: transport)
        }
    }

    private func openControlledSession(_ client: ACPClient, transport: TestTransport) async throws {
        let opening = Task { try await client.call(.newSession(cwd: "/work")) }
        try transport.result(
            for: transport.nextWrite(),
            [
                "sessionId": "root", "configOptions": configOptions("active"),
                "modes": ["currentModeId": "ask", "availableModes": [["id": "ask", "name": "Ask"]]],
            ])
        let response = try await opening.value
        XCTAssertEqual(response.resultRecord?["sessionId"] as? String, "root")
    }

    private func verifyActiveControls(_ client: ACPClient, transport: TestTransport) async throws {
        for call in [
            ACPCall.setMode(sessionID: "root", modeID: "ask"),
            .setConfigOption(sessionID: "root", configID: "model", value: "active"),
            .setConfigOption(sessionID: "root", configID: "fast", value: true),
        ] {
            let id = try client.start(call)
            let frame = try transport.nextWrite()
            XCTAssertEqual(frame["method"] as? String, call.method)
            let result: JSONRecord =
                call.method == "session/set_mode" ? [:] : ["configOptions": configOptions("active")]
            try transport.result(for: frame, result)
            _ = try await client.rpc.awaitResponse(id: id)
        }
    }

    private func configUpdate(_ options: [JSONRecord]) -> JSONRecord {
        [
            "jsonrpc": "2.0", "method": "session/update",
            "params": [
                "sessionId": "root",
                "update": ["sessionUpdate": "config_option_update", "configOptions": options],
            ] as JSONRecord,
        ]
    }

    private func configOptions(_ value: String, booleanID: String = "fast") -> [JSONRecord] {
        [
            [
                "id": "model", "name": "Model", "type": "select", "currentValue": value,
                "options": [["value": value, "name": value]],
            ],
            ["id": booleanID, "name": "Fast", "type": "boolean", "currentValue": false],
        ]
    }

    func testCommandSnapshotSkipsInvalidItemsAndRetainsMetadata() throws {
        let metadata = ["example/a": "b"]
        func update(_ commands: Any) -> ACPAvailableCommandsUpdate? {
            ACPAvailableCommandsUpdate([
                "sessionUpdate": "available_commands_update", "availableCommands": commands, "_meta": metadata,
            ])
        }
        let search: JSONRecord = [
            "name": "search", "description": "Find text", "input": ["hint": "query", "_meta": metadata],
            "_meta": metadata,
        ]
        let items: [Any] = [
            search, ["name": "workspace/build", "description": "Build"], NSNull(), search,
            ["name": "missing description"],
            ["name": "test", "description": "Run tests", "input": false],
        ]
        let commands = try XCTUnwrap(
            update(items))
        XCTAssertEqual(commands.availableCommands.map(\.name), ["search", "workspace/build", "test"])
        XCTAssertEqual(commands.availableCommands.map(\.inputHint), ["query", nil, nil])
        let wireMetadata = ACPWireObject(metadata)
        XCTAssertEqual(commands.metadata, wireMetadata)
        XCTAssertEqual(commands.availableCommands[0].metadata, wireMetadata)
        XCTAssertEqual(commands.availableCommands[0].inputMetadata, wireMetadata)
        XCTAssertEqual(update([] as [JSONRecord])?.availableCommands, [])
        XCTAssertEqual(update([["name": "missing description"]])?.availableCommands, [])
        XCTAssertNil(update(["name": "bad snapshot"]))
    }

    func testGroupedConfigAndModeSnapshotsRetainStableMetadata() throws {
        let metadata = ["example/a": "b"]
        let wireMetadata = ACPWireObject(metadata)
        let value: JSONRecord = ["value": "", "name": "First", "_meta": metadata]
        let group: JSONRecord = [
            "group": "", "name": "Primary", "options": [false, value, value] as [Any], "_meta": metadata,
        ]
        let empty: JSONRecord = ["group": "empty", "name": "Empty", "options": []]
        let select: JSONRecord = [
            "id": "", "name": "Model", "type": "select", "currentValue": "",
            "options": [false, group, group, empty] as [Any], "_meta": metadata,
        ]
        let flag: JSONRecord = [
            "id": "flag", "name": "Flag", "type": "boolean", "currentValue": true, "_meta": metadata,
        ]
        let records: [Any] = [["id": "", "type": "future"], select, select, false, flag]
        let options = try XCTUnwrap(ACPSessionConfigOption.parseList(records))
        XCTAssertEqual(options.map(\.id), ["", "flag"])
        guard case .select(let model) = options[0], case .boolean(let boolean) = options[1] else {
            return XCTFail("Expected select and Boolean")
        }
        XCTAssertEqual(model.options.map(\.value), [""])
        XCTAssertEqual(model.optionGroups?.map(\.id), ["", "empty"])
        XCTAssertEqual(model.optionGroups?.last?.options, [])
        XCTAssertEqual(model.optionGroups?.first?.metadata, wireMetadata)
        XCTAssertEqual(model.options.first?.metadata, wireMetadata)
        XCTAssertEqual(model.metadata, wireMetadata)
        XCTAssertEqual(boolean.metadata, wireMetadata)
        XCTAssertNil(ACPSessionConfigOption.parseList(["options": records]))

        let mode: JSONRecord = ["id": "", "name": "Default", "_meta": metadata]
        let state = try XCTUnwrap(
            ACPSessionModeState([
                "currentModeId": "", "availableModes": [false, mode, mode] as [Any], "_meta": metadata,
            ]))
        XCTAssertEqual(state.currentModeID, "")
        XCTAssertEqual(state.availableModes.map(\.id), [""])
        XCTAssertEqual(state.availableModes.first?.metadata, wireMetadata)
        XCTAssertEqual(state.metadata, wireMetadata)
        XCTAssertEqual(
            ACPCurrentModeUpdate([
                "sessionUpdate": "current_mode_update", "currentModeId": "", "_meta": metadata,
            ])?.metadata, wireMetadata)
    }

    func testToolPatchFiltersInvalidPathsAndPreservesValidFields() throws {
        let prior: JSONRecord = [
            "toolCallId": "", "title": "Existing title", "locations": [["path": "/prior.txt"]],
        ]
        let patch = try XCTUnwrap(
            ACPToolCallUpdate([
                "toolCallId": "", "title": false,
                "locations": [false, ["path": "relative.txt"], ["path": "C:\\new.txt"]] as [Any],
                "content": [
                    ["type": "diff", "path": "relative.txt", "newText": "A"],
                    ["type": "diff", "path": "/new.txt", "newText": "B"],
                ],
            ]))
        let updated = try XCTUnwrap(ACPToolCall(patch.applying(to: prior)))
        XCTAssertEqual(updated.id, "")
        XCTAssertEqual(updated.title, "Existing title")
        XCTAssertEqual(updated.fields.locations?.map(\.path), ["C:\\new.txt"])
        XCTAssertEqual(
            updated.fields.content?.map(\.value), [.diff(.init(path: "/new.txt", oldText: nil, newText: "B"))])
        let malformed = try XCTUnwrap(ACPToolCallUpdate(["toolCallId": "", "locations": 42]))
        XCTAssertEqual(ACPToolCall(malformed.applying(to: prior))?.fields.locations?.map(\.path), ["/prior.txt"])
        let cleared = try XCTUnwrap(ACPToolCallUpdate(["toolCallId": "", "locations": [] as [Any]]))
        XCTAssertEqual(ACPToolCall(cleared.applying(to: prior))?.fields.locations, [])
    }

    func testElicitationChecksEveryAdvertisedModeBeforeDispatch() async throws {
        for (form, url) in [(false, false), (true, false), (false, true), (true, true)] {
            let transport = TestTransport()
            let client = ACPClient(transport: transport)
            defer { client.close() }
            try await initialize(
                client, transport: transport,
                capabilities: [
                    "elicitation": ["form": form ? JSONRecord() : NSNull(), "url": url ? JSONRecord() : NSNull()]
                        as JSONRecord
                ])
            let consumer = Task {
                try await client.receive(
                    onNotification: { _ in },
                    onRequest: { request in
                        // A valid request reaches the host, which chooses the default decline.
                        XCTAssertTrue(["form", "url"].contains(request.params["mode"] as? String ?? ""))
                        try? client.rejectUnhandled(request)
                    })
            }
            let schema: JSONRecord = ["type": "object", "properties": ["value": ["type": "boolean"]]]
            let formParams: JSONRecord = [
                "sessionId": "root", "mode": "form", "message": "Test", "requestedSchema": schema,
            ]
            let urlParams: JSONRecord = [
                "requestId": "parent", "mode": "url", "message": "Test",
                "url": "https://example.test", "elicitationId": "opaque",
            ]
            let malformed: [JSONRecord] = [
                ["sessionId": "root", "message": "Test", "requestedSchema": schema],
                ["sessionId": "root", "mode": "future", "message": "Test"],
                formParams.merging(["requestId": 1]) { _, new in new },
                formParams.merging([
                    "requestedSchema": ["type": "object", "properties": ["nested": ["type": "object"]]]
                ]) { _, new in new },
                urlParams.merging(["url": "relative"]) { _, new in new },
            ]
            for (index, params) in ([formParams, urlParams] + malformed).enumerated() {
                let id = "case-\(index)"
                try transport.emit([["jsonrpc": "2.0", "id": id, "method": "elicitation/create", "params": params]])
                let reply = try transport.nextWrite()
                XCTAssertEqual(reply["id"] as? String, id)
                if (index == 0 && form) || (index == 1 && url) {
                    XCTAssertEqual((reply["result"] as? JSONRecord)?["action"] as? String, "decline")
                } else {
                    XCTAssertEqual((reply["error"] as? JSONRecord)?["code"] as? Int, -32602)
                }
            }
            transport.close()
            try await consumer.value
        }
    }

    func testFormDefaultsNullableEnumsAndOpaqueExtensions() throws {
        func form(_ schema: JSONRecord) -> ACPElicitationPayload? {
            ACPElicitationPayload(["mode": "form", "requestedSchema": schema])
        }
        guard case .form(let empty, let required)? = form([:]) else {
            return XCTFail("The omitted type and properties have protocol defaults")
        }
        XCTAssertTrue(empty.isEmpty)
        XCTAssertTrue(required.isEmpty)
        let choice: JSONRecord = [
            "type": "string", "enum": NSNull(), "oneOf": [["const": "x", "title": "X"]],
        ]
        let custom: JSONRecord = ["type": "_test", "data": [1, 2, 3]]
        guard case .form(let fields, _)? = form(["properties": ["select": choice, "custom": custom]]) else {
            return XCTFail("Expected a nullable enum and an opaque extension")
        }
        XCTAssertEqual(fields.first { $0.name == "custom" }?.record["data"] as? [Int], [1, 2, 3])
        XCTAssertNil(form(["properties": ["text": ["type": "string", "minLength": "3"]]]))
        XCTAssertNil(form(["properties": ["number": ["type": "number", "minimum": true]]]))
        XCTAssertNil(form(["properties": ["text": ["type": "string", "minLength": 1e30]]]))
        XCTAssertNil(form(["required": [1], "properties": ["flag": ["type": "boolean"]]]))
        XCTAssertNil(form(["properties": NSNull()]))
        XCTAssertNil(form(["properties": ["text": ["title": 1]]]))
        XCTAssertNil(form(["properties": ["text": ["type": "string", "pattern": false]]]))
        XCTAssertNil(form(["properties": ["array": ["type": "array", "items": ["anyOf": []]]]]))
        XCTAssertNil(form(["properties": ["array": ["type": "array", "items": ["type": "string", "enum": [1]]]]]))
        XCTAssertNil(
            form([
                "properties": [
                    "array": [
                        "type": "array",
                        "items": [
                            "type": "",
                            "anyOf": [
                                ["const": "x", "title": "X"]
                            ],
                        ],
                    ]
                ]
            ]))
    }

    func testFormNormalizesOnlyAnnotatedFieldsAndKeepsOriginalRecords() throws {
        let fields: [String: JSONRecord] = [
            "text": [
                "type": "string", "title": 23, "description": "Text help", "default": true, "_meta": 3,
                "oneOf": [["const": "x", "title": "X", "description": 1, "_meta": ["marker": "keep"]]],
            ],
            "number": ["type": "number", "minimum": 0.5, "default": false, "description": []],
            "integer": ["type": "integer", "default": 1.5, "description": NSNull()],
            "boolean": ["type": "boolean", "title": "Confirmation", "default": 1],
            "nullable": ["type": "string", "default": NSNull(), "_meta": NSNull()],
            "multi": [
                "type": "array", "default": ["b", false, "a", NSNull(), 7] as [Any],
                "items": ["anyOf": [["const": "a", "title": "A"], ["const": "b", "title": "B"]], "_meta": true],
            ],
            "badArray": ["type": "array", "default": "a", "items": ["type": "string", "enum": ["a"]]],
            "opaque": ["type": "_custom", "title": false, "default": ["custom": 4]],
        ]
        let schema: JSONRecord = ["type": "number", "properties": fields, "required": ["text", "multi"]]
        guard
            case .form(let properties, let required)? =
                ACPElicitationPayload(["mode": "form", "requestedSchema": schema])
        else { return XCTFail("Expected known form schema") }
        let byName = Dictionary(uniqueKeysWithValues: properties.map { ($0.name, $0) })
        XCTAssertEqual(required, [Data("text".utf8), Data("multi".utf8)])
        let text = try XCTUnwrap(byName["text"])
        XCTAssertEqual(text.record["title"] as? Int, 23)
        XCTAssertNil(text.normalizedRecord["title"])
        XCTAssertNil(text.normalizedRecord["default"])
        XCTAssertNil(text.normalizedRecord["_meta"])
        XCTAssertEqual(text.normalizedRecord["description"] as? String, "Text help")
        let option = try XCTUnwrap((text.normalizedRecord["oneOf"] as? [JSONRecord])?.first)
        XCTAssertEqual(option["const"] as? String, "x")
        XCTAssertEqual(option["title"] as? String, "X")
        XCTAssertNil(option["description"])
        XCTAssertEqual((option["_meta"] as? JSONRecord)?["marker"] as? String, "keep")
        XCTAssertEqual(byName["number"]?.normalizedRecord["minimum"] as? Double, 0.5)
        for field in ["number", "integer", "boolean", "badArray"] {
            XCTAssertNil(byName[field]?.normalizedRecord["default"])
        }
        XCTAssertTrue(byName["integer"]?.normalizedRecord["description"] is NSNull)
        XCTAssertTrue(byName["nullable"]?.normalizedRecord["default"] is NSNull)
        XCTAssertTrue(byName["nullable"]?.normalizedRecord["_meta"] is NSNull)
        let array = try XCTUnwrap(byName["multi"])
        XCTAssertEqual((array.record["default"] as? [Any])?.count, 5)
        XCTAssertEqual(array.normalizedRecord["default"] as? [String], ["b", "a"])
        XCTAssertNil((array.normalizedRecord["items"] as? JSONRecord)?["_meta"])
        XCTAssertEqual(byName["opaque"]?.normalizedRecord["title"] as? Bool, false)
    }

    func testElicitationDispatchPreservesExtensionMultiSelectItems() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: ["elicitation": ["form": JSONRecord()]])

        let fields: [String: JSONRecord] = [
            "flag": ["type": "boolean", "default": false],
            "plain": ["type": "array", "items": ["type": "string", "enum": ["x"]]],
            "titled": ["type": "array", "items": ["anyOf": [["const": "x", "title": "X"]]]],
            "custom": ["type": "array", "items": ["type": "_custom", "enum": [1, 2], "_meta": ["revision": 2]]],
            "future": ["type": "array", "items": ["type": "future", "values": [["id": "y"]]]],
        ]
        let expectedFields = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
        let consumer = Task {
            try await client.receive(
                onNotification: { _ in },
                onRequest: { request in
                    if case .form(let properties, let required)? = ACPElicitationPayload(request.params) {
                        XCTAssertEqual(
                            try? JSONSerialization.data(
                                withJSONObject: Dictionary(
                                    uniqueKeysWithValues: properties.map { ($0.name, $0.record) }),
                                options: .sortedKeys),
                            expectedFields)
                        XCTAssertEqual(required, [Data("flag".utf8), Data("custom".utf8)])
                    } else {
                        XCTFail("Expected all form fields to reach the host")
                    }
                    try? client.rejectUnhandled(request)
                })
        }
        let params: JSONRecord = [
            "sessionId": "root", "mode": "form", "message": "Test",
            "requestedSchema": ["properties": fields, "required": ["flag", "custom"]],
        ]
        try transport.emit([["jsonrpc": "2.0", "id": "form", "method": "elicitation/create", "params": params]])
        let reply = try transport.nextWrite()
        XCTAssertEqual((reply["result"] as? JSONRecord)?["action"] as? String, "decline")
        transport.close()
        try await consumer.value
    }

    func testElicitationDispatchAndResponseKeepDistinctFieldKeyBytes() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        try await initialize(client, transport: transport, capabilities: ["elicitation": ["form": JSONRecord()]])

        let composed = "caf\u{e9}"
        let decomposed = "cafe\u{301}"
        let composedID = Data(composed.utf8)
        let decomposedID = Data(decomposed.utf8)
        let consumer = Task {
            try await client.receive(
                onNotification: { _ in },
                onRequest: { request in
                    guard case .form(let fields, let required)? = ACPElicitationPayload(request.params) else {
                        XCTFail("Expected both wire fields")
                        try? client.rejectUnhandled(request)
                        return
                    }
                    XCTAssertEqual(fields.count, 2)
                    XCTAssertEqual(required, [composedID, decomposedID])
                    XCTAssertEqual(fields.first { $0.id == composedID }?.record["type"] as? String, "integer")
                    XCTAssertEqual(fields.first { $0.id == composedID }?.record["title"] as? Int, 27)
                    XCTAssertNil(fields.first { $0.id == composedID }?.normalizedRecord["title"])
                    XCTAssertEqual(fields.first { $0.id == decomposedID }?.record["type"] as? String, "string")
                    XCTAssertEqual(fields.first { $0.id == decomposedID }?.normalizedRecord["title"] as? String, "Text")
                    XCTAssertNil(ACPElicitationPayload(request.params, maximumFormFields: 1))

                    let content = NSMutableDictionary()
                    content.setObject(7, forKey: composed as NSString)
                    content.setObject("text", forKey: decomposed as NSString)
                    do {
                        try client.respond(to: request, result: ["action": "accept", "content": content])
                    } catch {
                        XCTFail("Could not send reply: \(error)")
                    }
                })
        }
        let request = #"""
            {
              "jsonrpc":"2.0","id":"form","method":"elicitation/create",
              "params":{"sessionId":"root","mode":"form","message":"Test","requestedSchema":{
                "type":false,
                "properties":{"caf\u00e9":{"type":"integer","title":27},"cafe\u0301":{"type":"string","title":"Text"}},
                "required":["caf\u00e9","cafe\u0301"]
              }}
            }
            """#
        transport.emitRaw([Data(request.utf8)])
        let reply = try transport.nextWrite()
        let result = try XCTUnwrap(reply["result"] as? JSONRecord)
        let content = try XCTUnwrap(result["content"] as? NSDictionary)
        XCTAssertEqual(result["action"] as? String, "accept")
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content.object(forKey: composed as NSString) as? Int, 7)
        XCTAssertEqual(content.object(forKey: decomposed as NSString) as? String, "text")
        transport.close()
        try await consumer.value
    }

    private func initialize(
        _ client: ACPClient, transport: TestTransport, capabilities: JSONRecord, agent: JSONRecord = [:]
    ) async throws {
        let info = ACPImplementationInfo(name: "test", version: "1")
        // ACP wire records are not Sendable. Serialize before crossing the task boundary.
        let encoded = try JSONSerialization.data(withJSONObject: capabilities)
        let task = Task {
            let record = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? JSONRecord)
            return try await client.initialize(info: info, capabilities: record)
        }
        try transport.result(for: transport.nextWrite(), ["protocolVersion": 1, "agentCapabilities": agent])
        _ = try await task.value
    }
}
