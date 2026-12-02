import ACP
import Foundation
import XCTest

final class ACPConversationTests: XCTestCase, @unchecked Sendable {
    private static let serviceCapabilities = ACPWireObject([
        "fs": ["readTextFile": true, "writeTextFile": true], "terminal": true,
    ])

    func testPromptRequiresACompletedSessionSetupOnEveryEntryPoint() async throws {
        let (client, transport) = try await open()
        defer { client.close() }
        let opening = try client.start(.newSession(cwd: "/work"))
        let newSession = try transport.nextWrite()
        let prompt = ACPCall.prompt(sessionID: "root", contentBlocks: [.text("hello")])
        let notReady = ACPClientError.invalidParameters("sessionId: session setup is incomplete")
        XCTAssertThrowsError(try client.start(prompt)) { XCTAssertEqual($0 as? ACPClientError, notReady) }
        XCTAssertThrowsError(try client.request(prompt)) { XCTAssertEqual($0 as? ACPClientError, notReady) }
        do {
            _ = try await client.call(.prompt(sessionID: "root", contentBlocks: [.text("hello")]))
            XCTFail("Sent a prompt while session setup was pending")
        } catch { XCTAssertEqual(error as? ACPClientError, notReady) }
        do {
            _ = try await client.startPrompt(sessionID: "root", contentBlocks: [.text("hello")])
            XCTFail("Started a prompt while session setup was pending")
        } catch { XCTAssertEqual(error as? ACPClientError, notReady) }
        XCTAssertFalse(transport.hasQueuedWrites)
        try transport.result(for: newSession, ["sessionId": "root"])
        _ = try await client.rpc.awaitResponse(id: opening)
        _ = try client.start(prompt)
        XCTAssertEqual(try transport.nextWrite()["method"] as? String, "session/prompt")
    }

    func testContentRoundTripAndPromptCapabilityChecksAcrossEntryPoints() async throws {
        let image: JSONRecord = ["type": "image", "mimeType": "image/png", "data": "AQ==", "uri": "file:///input.png"]
        let audio: JSONRecord = ["type": "audio", "mimeType": "audio/wav", "data": "Ag=="]
        let link: JSONRecord = ["type": "resource_link", "name": "input", "uri": "file:///input", "size": 2]
        let textResource: JSONRecord = ["type": "resource", "resource": ["uri": "file:///input", "text": "hello"]]
        let blobResource: JSONRecord = ["type": "resource", "resource": ["uri": "file:///input", "blob": "Aw=="]]
        let text: JSONRecord = ["type": "text", "text": "hello", "_meta": ["example.org/field": [1, 2]]]
        let raw = [text, image, audio, link, textResource, blobResource]
        let blocks = try raw.map { try XCTUnwrap(ACPContentBlock($0)) }
        for (block, record) in zip(blocks, raw) {
            XCTAssertEqual(block.wire, ACPWireObject(record))
        }

        let (client, transport) = try await open(sessionIDs: ["s"])
        defer { client.close() }
        do {
            _ = try await client.startPrompt(sessionID: "s", contentBlocks: blocks)
            XCTFail("Sent an image without the image capability")
        } catch {
            XCTAssertEqual(error as? ACPClientError, .capabilityUnavailable("image"))
        }
        do {
            _ = try await client.call(.prompt(sessionID: "s", content: [audio]))
            XCTFail("Sent audio without the audio capability")
        } catch {
            XCTAssertEqual(error as? ACPClientError, .capabilityUnavailable("audio"))
        }
        XCTAssertThrowsError(try client.request(.prompt(sessionID: "s", content: [textResource]))) {
            XCTAssertEqual($0 as? ACPClientError, .capabilityUnavailable("embeddedContext"))
        }
        XCTAssertThrowsError(try client.start(.prompt(sessionID: "s", content: [text, ["type": "future"]]))) {
            XCTAssertEqual($0 as? ACPClientError, .invalidParameters("prompt.content.type"))
        }
        XCTAssertThrowsError(
            try client.start(
                .prompt(
                    sessionID: "s",
                    content: [
                        ["type": "image", "mimeType": "image/png", "data": "#"]
                    ]))
        ) {
            XCTAssertEqual($0 as? ACPClientError, .invalidParameters("prompt.content"))
        }

        let valid = try client.start(.prompt(sessionID: "s", content: [text, link]))
        let firstFrame = try transport.nextWrite()
        XCTAssertEqual(JSONRPCID(jsonValue: firstFrame["id"]), valid)
        let sent = try XCTUnwrap((firstFrame["params"] as? JSONRecord)?["prompt"] as? [JSONRecord])
        XCTAssertEqual(sent.map { $0["type"] as? String }, ["text", "resource_link"])

        let (richClient, richTransport) = try await open(
            agent: ["promptCapabilities": ["image": true, "audio": true, "embeddedContext": true]], sessionIDs: ["s"])
        defer { richClient.close() }
        let turn = try await richClient.startPrompt(sessionID: "s", contentBlocks: blocks)
        let frame = try richTransport.nextWrite()
        let richSent = try XCTUnwrap((frame["params"] as? JSONRecord)?["prompt"] as? [JSONRecord])
        XCTAssertEqual(richSent.compactMap(ACPWireObject.init), blocks.map(\.wire))
        let metadata: JSONRecord = ["com.example/turn": "complete"]
        try richTransport.result(for: frame, ["stopReason": "end_turn", "_meta": metadata])
        let response = try await turn.result()
        XCTAssertEqual(response.stopReason, .endTurn)
        XCTAssertEqual(response.metadata, ACPWireObject(metadata))
    }

    func testTypedChunksAndToolPatchPreserveWireData() throws {
        let update: JSONRecord = [
            "sessionUpdate": "agent_thought_chunk", "messageId": "opaque",
            "content": ["type": "future", "detail": ["key": true]],
            "_meta": ["example.org/trace": 3],
        ]
        let chunk = try XCTUnwrap(ACPMessageChunk(update))
        XCTAssertEqual(chunk.kind, .thought)
        XCTAssertEqual(chunk.messageID, "opaque")
        XCTAssertEqual(chunk.content.value, .unknown("future"))
        XCTAssertEqual(chunk.metadata?.record["example.org/trace"] as? Int, 3)
        XCTAssertNotNil(
            ACPMessageChunk(["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": ""]]))

        let tool: JSONRecord = [
            "toolCallId": "t", "title": "Inspect", "name": "inspect", "rawInput": [1, false],
            "locations": [["path": "/root/a", "line": 3]],
            "content": [
                ["type": "content", "content": ["type": "text", "text": "result"]],
                ["type": "diff", "path": "/root/a", "newText": "updated"],
                ["type": "terminal", "terminalId": "term"],
                ["type": "session", "sessionId": "child"],
                ["type": "future"],
            ],
        ]
        let call = try XCTUnwrap(ACPToolCall(tool))
        XCTAssertEqual(call.status, .pending)
        XCTAssertEqual(call.fields.locations?.first?.line, 3)
        XCTAssertEqual(
            call.fields.content?.map(\.value),
            [
                .content(.text("result")), .diff(.init(path: "/root/a", oldText: nil, newText: "updated")),
                .terminal("term"), .session("child"), .unknown("future"),
            ])
        let patch = try XCTUnwrap(
            ACPToolCallUpdate([
                "toolCallId": "t", "name": NSNull(), "rawInput": NSNull(), "rawOutput": false,
                "content": [], "locations": [], "status": "future",
            ]))
        let merged = try XCTUnwrap(ACPToolCall(patch.applying(to: tool)))
        XCTAssertEqual(merged.fields.name, "inspect")
        XCTAssertEqual((merged.fields.rawInput as? [Any])?.count, 2)
        XCTAssertEqual(merged.fields.rawOutput as? Bool, false)
        XCTAssertEqual(merged.fields.content, [])
        XCTAssertEqual(merged.fields.locations, [])
        XCTAssertEqual(merged.status, .unknown("future"))
    }

    func testMessageChunksKeepContentWithMalformedOptionalFieldsAndPromptRejectsIt() async throws {
        let (client, transport) = try await open(sessionIDs: ["s"])
        defer { client.close() }
        let kinds: [ACPMessageChunk.Kind] = [.user, .agent, .thought]
        let updates: [JSONRecord] = kinds.enumerated().map { index, kind in
            [
                "sessionUpdate": kind.rawValue, "messageId": false, "_meta": "invalid",
                "content": ["type": "text", "text": "message \(index)", "_meta": 1, "annotations": [true]],
            ]
        }
        let chunks = updates.compactMap(ACPMessageChunk.init)
        XCTAssertEqual(chunks.map(\.kind), kinds)
        XCTAssertEqual(chunks.map(\.content.value), [.text("message 0"), .text("message 1"), .text("message 2")])
        for (chunk, update) in zip(chunks, updates) {
            XCTAssertNil(chunk.messageID)
            XCTAssertNil(chunk.metadata)
            let raw = try XCTUnwrap(update["content"] as? JSONRecord)
            XCTAssertEqual(chunk.content.wire, ACPWireObject(raw))
            XCTAssertThrowsError(try client.start(.prompt(sessionID: "s", content: [raw]))) {
                XCTAssertEqual($0 as? ACPClientError, .invalidParameters("prompt.content"))
            }
        }
        XCTAssertThrowsError(try client.start(.prompt(sessionID: "s", contentBlocks: chunks.map(\.content)))) {
            XCTAssertEqual($0 as? ACPClientError, .invalidParameters("prompt.content"))
        }
        XCTAssertFalse(transport.hasQueuedWrites)

        let valid: JSONRecord = [
            "sessionUpdate": ACPMessageChunk.Kind.agent.rawValue, "messageId": "", "_meta": ["turn": 7],
            "content": ["type": "text", "text": "", "_meta": ["origin": "agent"], "annotations": ["priority": 1]],
        ]
        let chunk = try XCTUnwrap(ACPMessageChunk(valid))
        XCTAssertEqual(chunk.messageID, "")
        XCTAssertEqual(chunk.metadata?.record["turn"] as? Int, 7)
        XCTAssertEqual(chunk.content.wire, (valid["content"] as? JSONRecord).flatMap(ACPWireObject.init))
        for kind in kinds {
            XCTAssertNil(ACPMessageChunk(["sessionUpdate": kind.rawValue, "content": ["type": "text", "_meta": 1]]))
            XCTAssertNil(ACPMessageChunk(["sessionUpdate": kind.rawValue, "content": false]))
        }
    }

    func testToolPatchRetainsItemsWithMalformedOptionalFields() throws {
        let patch = try XCTUnwrap(
            ACPToolCallUpdate([
                "toolCallId": "edit",
                "locations": [["path": "relative"], ["path": "/work/a", "line": false]],
                "content": [
                    ["type": "diff", "path": "relative", "newText": "ignored"],
                    ["type": "diff", "path": "/work/a", "oldText": 7, "newText": "retained"],
                ],
            ]))
        let location = try XCTUnwrap(patch.locations?.first)
        XCTAssertEqual(patch.locations?.count, 1)
        XCTAssertEqual(location.path, "/work/a")
        XCTAssertNil(location.line)
        XCTAssertEqual(patch.content?.map(\.value), [.diff(.init(path: "/work/a", oldText: nil, newText: "retained"))])
        XCTAssertEqual((patch.applying(to: [:])["content"] as? [JSONRecord])?.count, 1)

        let raw: JSONRecord = ["type": "text", "text": "result", "_meta": false]
        guard case .content(let block)? = ACPToolContent(["type": "content", "content": raw])?.value else {
            return XCTFail("Expected text content from the tool")
        }
        XCTAssertEqual(block.value, .text("result"))
        XCTAssertEqual(block.wire, ACPWireObject(raw))
    }

    func testManagedCancellationMatchesIncomingInstanceAndPreservesOutboundWaiter() async throws {
        let (client, transport) = try await open(managed: true, services: Self.serviceCapabilities)
        defer { client.close() }
        var buffered: [JSONRPCInboundMessage] = []
        let outgoingID = try client.start(.init(method: "_example/operation"))
        let outbound = try transport.nextWrite()
        let wireID = try XCTUnwrap(outbound["id"])
        try transport.emit([
            request(wireID, "terminal/wait_for_exit", session: "a"),
            request(String(describing: wireID), "session/request_permission", session: "b"),
            cancel(wireID), cancel(wireID), cancel(false),
        ])
        let first = try readRequest(client, buffered: &buffered)
        let second = try readRequest(client, buffered: &buffered)
        let reply = try transport.nextWrite()
        XCTAssertEqual(JSONRPCID(jsonValue: reply["id"]), outgoingID)
        XCTAssertEqual((reply["error"] as? JSONRecord)?["code"] as? Int, -32800)
        XCTAssertTrue(first.isCancelled)
        XCTAssertFalse(second.isCancelled)
        XCTAssertThrowsError(try first.respond(result: [:] as JSONRecord))
        try second.respond(result: ACPPermissionOutcome.selected("allow").payload)
        XCTAssertEqual(JSONRPCID(jsonValue: try transport.nextWrite()["id"]), .string(String(describing: wireID)))

        let metadata = try XCTUnwrap(ACPWireObject(["correlation": "outbound"]))
        XCTAssertTrue(try client.rpc.requestCancellation(id: outgoingID, metadata: metadata))
        let cancellation = try transport.nextWrite()
        XCTAssertEqual(cancellation["method"] as? String, "$/cancel_request")
        XCTAssertEqual(
            ((cancellation["params"] as? JSONRecord)?["_meta"] as? JSONRecord)?["correlation"] as? String,
            "outbound")
        try transport.result(for: outbound, ["done": true])
        let response = try await client.rpc.awaitResponse(id: outgoingID)
        XCTAssertEqual(response.resultRecord?["done"] as? Bool, true)

        try transport.emit([request(wireID, "fs/read_text_file", session: "a")])
        let reused = try readRequest(client, buffered: &buffered)
        XCTAssertThrowsError(try first.respond(result: [:] as JSONRecord))
        try reused.respond(result: ["content": "new"])
        XCTAssertEqual((try transport.nextWrite()["result"] as? JSONRecord)?["content"] as? String, "new")
    }

    func testTurnCancellationSettlesQueuedAndLateApprovalsInOnlyTheTargetTurn() async throws {
        let (client, transport) = try await open(managed: true, sessionIDs: ["a", "b"])
        defer { client.close() }
        var buffered: [JSONRPCInboundMessage] = []
        let turn = try await client.startPrompt(sessionID: "a", contentBlocks: [.text("first")])
        let original = try transport.nextWrite()
        _ = try client.start(.prompt(sessionID: "b", contentBlocks: [.text("other")]))
        _ = try transport.nextWrite()
        try transport.emit([
            request("pending", "session/request_permission", session: "a"),
            request("other", "session/request_permission", session: "b"),
            request("queued", "session/request_permission", session: "a"),
        ])
        let pending = try readRequest(client, buffered: &buffered)
        let other = try readRequest(client, buffered: &buffered)
        // The third request can still be in the inbound queue when stop is sent.
        let metadata = try XCTUnwrap(ACPWireObject(["correlation": "turn"]))
        try client.cancelPrompt(sessionID: "a", metadata: metadata)
        let cancellation = try transport.nextWrite()
        XCTAssertEqual(cancellation["method"] as? String, "session/cancel")
        XCTAssertEqual(
            ((cancellation["params"] as? JSONRecord)?["_meta"] as? JSONRecord)?["correlation"] as? String,
            "turn")
        try transport.emit([request("late", "session/request_permission", session: "a")])
        let replies = try (0..<3).map { _ in try transport.nextWrite() }
        XCTAssertEqual(Set(replies.compactMap { $0["id"] as? String }), ["pending", "queued", "late"])
        for reply in replies {
            let outcome = (reply["result"] as? JSONRecord)?["outcome"] as? JSONRecord
            XCTAssertEqual(outcome?["outcome"] as? String, "cancelled")
        }
        XCTAssertTrue(pending.isCancelled)
        XCTAssertFalse(other.isCancelled)
        try other.respond(result: ACPPermissionOutcome.selected("allow").payload)
        XCTAssertEqual(try transport.nextWrite()["id"] as? String, "other")
        try transport.result(for: original, ["stopReason": "cancelled"])
        let result = try await turn.result()
        XCTAssertEqual(result.stopReason, .cancelled)
        _ = try await client.startPrompt(sessionID: "a", contentBlocks: [.text("next")])
        _ = try transport.nextWrite()
        try transport.emit([request("next", "session/request_permission", session: "a")])
        let next = try readRequest(client, buffered: &buffered, skippingCancelled: true)
        XCTAssertEqual(next.request.id, .string("next"))
        XCTAssertFalse(next.isCancelled)
    }

    func testTurnCancellationWinsOverApprovalStillWaitingToWrite() async throws {
        let (client, transport) = try await open(managed: true, sessionIDs: ["root"])
        defer { client.close() }
        _ = try client.start(.prompt(sessionID: "root", contentBlocks: [.text("work")]))
        _ = try transport.nextWrite()
        try transport.emit([request("held", "session/request_permission", session: "root")])
        var buffered: [JSONRPCInboundMessage] = []
        let approval = try readRequest(client, buffered: &buffered)
        transport.holdNextObservedWrite()
        defer { transport.releaseHeldWrite() }
        let selected = Task.detached {
            try approval.respond(result: ACPPermissionOutcome.selected("allow").payload)
        }
        XCTAssertTrue(transport.waitForHeldWrite())
        try client.cancelPrompt(sessionID: "root")
        XCTAssertEqual(try transport.nextWrite()["method"] as? String, "session/cancel")
        let reply = try transport.nextWrite()
        XCTAssertEqual(reply["id"] as? String, "held")
        XCTAssertEqual(
            ((reply["result"] as? JSONRecord)?["outcome"] as? JSONRecord)?["outcome"] as? String, "cancelled")
        transport.releaseHeldWrite()
        do {
            try await selected.value
            XCTFail("An already cancelled permission was sent")
        } catch is CancellationError {}
        XCTAssertFalse(transport.hasQueuedWrites)
    }

    func testEachDistinctChildCancelledUpdateSettlesNewPermissions() async throws {
        let (client, transport) = try await open(managed: true, subagents: true, sessionIDs: ["root"])
        defer { client.close() }
        try transport.emit([
            childState("child", parent: "root", reason: "cancelled"),
            request("second-turn", "session/request_permission", session: "child"),
            childState("child", parent: "root", reason: "cancelled"),
        ])
        let reply = try transport.nextWrite()
        XCTAssertEqual(reply["id"] as? String, "second-turn")
        XCTAssertEqual(
            ((reply["result"] as? JSONRecord)?["outcome"] as? JSONRecord)?["outcome"] as? String, "cancelled")
    }

    func testChildTurnStopsIndependentlyUntilItsParentReportsIdle() async throws {
        let (client, transport) = try await open(managed: true, subagents: true)
        defer { client.close() }
        var buffered: [JSONRPCInboundMessage] = []
        XCTAssertTrue(client.bindRootSession("root"))
        let announcement = try XCTUnwrap(
            ACPSubagentUpdate([
                "sessionId": "child", "capabilities": ["cancel": [:] as JSONRecord],
            ]))
        XCTAssertNotNil(client.observeSubagent(parentID: "root", update: announcement))
        try client.cancelPrompt(sessionID: "child")
        let notification = try transport.nextWrite()
        XCTAssertEqual((notification["params"] as? JSONRecord)?["sessionId"] as? String, "child")
        func childState(_ state: String, parent: String) -> JSONRecord {
            [
                "jsonrpc": "2.0", "method": "session/update",
                "params": [
                    "sessionId": parent,
                    "update": [
                        "sessionUpdate": "subagent_update", "sessionId": "child", "state": ["state": state],
                    ],
                ],
            ]
        }
        try transport.emit([
            childState("idle", parent: "unrelated"),
            request("late", "session/request_permission", session: "child"),
            request("root", "session/request_permission", session: "root"),
        ])
        XCTAssertEqual(try transport.nextWrite()["id"] as? String, "late")
        XCTAssertEqual(try readRequest(client, buffered: &buffered).request.id, .string("root"))
        try transport.emit([
            childState("idle", parent: "root"), request("new", "session/request_permission", session: "child"),
        ])
        let newApproval = try readRequest(client, buffered: &buffered)
        XCTAssertEqual(newApproval.request.id, .string("new"))
        try newApproval.respond(result: ACPPermissionOutcome.selected("allow").payload)
        _ = try transport.nextWrite()

        // A cancel sent while already idle must not spill into the next assignment.
        try client.cancelPrompt(sessionID: "child")
        _ = try transport.nextWrite()
        try transport.emit([
            childState("requires_action", parent: "root"),
            request("reassigned", "session/request_permission", session: "child"),
        ])
        let reassigned = try readRequest(client, buffered: &buffered)
        XCTAssertEqual(reassigned.request.id, .string("reassigned"))
        try client.cancelPrompt(sessionID: "child")
        _ = try transport.nextWrite()
        XCTAssertEqual(try transport.nextWrite()["id"] as? String, "reassigned")
        try transport.emit([request("late-reassigned", "session/request_permission", session: "child")])
        let late = try transport.nextWrite()
        XCTAssertEqual(late["id"] as? String, "late-reassigned")
        let outcome = (late["result"] as? JSONRecord)?["outcome"] as? JSONRecord
        XCTAssertEqual(outcome?["outcome"] as? String, "cancelled")
    }

    func testParentStopSettlesDescendantInteractionsOnlyAfterLiveCancellation() async throws {
        let (client, transport) = try await open(managed: true, subagents: true, elicitation: true)
        defer { client.close() }
        var buffered: [JSONRPCInboundMessage] = []
        XCTAssertTrue(client.bindRootSession("root"))
        for (parent, id) in [("root", "child"), ("child", "nested"), ("root", "sibling")] {
            let update = try XCTUnwrap(ACPSubagentUpdate(["sessionId": id, "capabilities": ["cancel": JSONRecord()]]))
            XCTAssertNotNil(client.observeSubagent(parentID: parent, update: update))
        }
        try transport.emit([
            request("approval", "session/request_permission", session: "nested"),
            elicitationRequest("form", session: "nested"),
            request("sibling", "session/request_permission", session: "sibling"),
        ])
        let approval = try readRequest(client, buffered: &buffered)
        let form = try readRequest(client, buffered: &buffered)
        let sibling = try readRequest(client, buffered: &buffered)
        try client.cancelPrompt(sessionID: "root")
        XCTAssertEqual(try transport.nextWrite()["method"] as? String, "session/cancel")
        XCTAssertFalse(approval.isCancelled)
        XCTAssertFalse(form.isCancelled)
        try transport.emit([childState("nested", parent: "child", reason: "cancelled")])
        let replies = try (0..<2).map { _ in try transport.nextWrite() }
        XCTAssertEqual(Set(replies.compactMap { $0["id"] as? String }), ["approval", "form"])
        XCTAssertEqual(
            (replies.first { $0["id"] as? String == "form" }?["result"] as? JSONRecord)?["action"] as? String, "cancel")
        XCTAssertThrowsError(try approval.respond(result: ACPPermissionOutcome.selected("allow").payload))
        XCTAssertThrowsError(try form.respond(result: ["action": "accept"]))
        XCTAssertFalse(sibling.isCancelled)
        try transport.emit([request("next-work", "session/request_permission", session: "nested")])
        XCTAssertEqual(try readRequest(client, buffered: &buffered).request.id, .string("next-work"))
    }

    func testLoadReplayIdleCannotChangeManagedCancellation() async throws {
        let (client, transport) = try await open(agent: ["loadSession": true], managed: true, subagents: true)
        defer { client.close() }
        let loading = Task { try await client.call(.loadSession(id: "root", cwd: "/work")) }
        let load = try transport.nextWrite()
        let receipt: JSONRecord = ["jsonrpc": "2.0", "id": try XCTUnwrap(load["id"]), "result": JSONRecord()]
        try transport.emit([
            childState("child", parent: "root", reason: "cancelled"),
            receipt,
            [
                "jsonrpc": "2.0", "method": "session/update",
                "params": [
                    "sessionId": "root",
                    "update": [
                        "sessionUpdate": "subagent_update", "sessionId": "child",
                        "capabilities": ["cancel": JSONRecord()],
                    ] as JSONRecord,
                ] as JSONRecord,
            ],
            request("sync", "session/request_permission", session: "root"),
        ])
        _ = try await loading.value
        var buffered: [JSONRPCInboundMessage] = []
        XCTAssertEqual(try readRequest(client, buffered: &buffered).request.id, .string("sync"))
        XCTAssertNil(client.subagent("child", belongingTo: "root")?.state)
        try client.cancelPrompt(sessionID: "child")
        _ = try transport.nextWrite()
        try transport.emit([request("late", "session/request_permission", session: "child")])
        XCTAssertEqual(try transport.nextWrite()["id"] as? String, "late")
    }

    func testDirectStopAndSessionCloseUseElicitationCancelResponses() async throws {
        let (client, transport) = try await open(
            agent: ["sessionCapabilities": ["close": JSONRecord()]], managed: true, subagents: true, elicitation: true)
        defer { client.close() }
        XCTAssertTrue(client.bindRootSession("root"))
        let child = try XCTUnwrap(ACPSubagentUpdate(["sessionId": "child", "capabilities": ["cancel": JSONRecord()]]))
        XCTAssertNotNil(client.observeSubagent(parentID: "root", update: child))
        var buffered: [JSONRPCInboundMessage] = []
        try transport.emit([
            elicitationRequest("child-form", session: "child"), elicitationRequest("root-form", session: "root"),
        ])
        let childForm = try readRequest(client, buffered: &buffered)
        let rootForm = try readRequest(client, buffered: &buffered)
        try client.cancelPrompt(sessionID: "child")
        _ = try transport.nextWrite()
        let childReply = try transport.nextWrite()
        XCTAssertEqual(childReply["id"] as? String, "child-form")
        XCTAssertEqual((childReply["result"] as? JSONRecord)?["action"] as? String, "cancel")
        XCTAssertTrue(childForm.isCancelled)
        XCTAssertFalse(rootForm.isCancelled)
        let close = Task { try await client.closeSession(id: "root") }
        try transport.result(for: transport.nextWrite(), [:])
        _ = try await close.value
        let rootReply = try transport.nextWrite()
        XCTAssertEqual(rootReply["id"] as? String, "root-form")
        XCTAssertEqual((rootReply["result"] as? JSONRecord)?["action"] as? String, "cancel")
        XCTAssertTrue(rootForm.isCancelled)
    }

    func testURLCompletionIsDeliveredOnceAfterAcceptAndHistoryDeletion() async throws {
        for managed in [false, true] {
            let (client, transport) = try await open(
                agent: ["sessionCapabilities": ["delete": JSONRecord()]], managed: managed, elicitation: true)
            defer { client.close() }
            let opening = Task { try await client.call(.newSession(cwd: "/work")) }
            try transport.result(for: transport.nextWrite(), ["sessionId": "root"])
            _ = try await opening.value
            func completion(_ id: String) -> JSONRecord {
                ["jsonrpc": "2.0", "method": "elicitation/complete", "params": ["elicitationId": id]]
            }
            try transport.emit([
                completion("opaque"),
                [
                    "jsonrpc": "2.0", "id": "url", "method": "elicitation/create",
                    "params": [
                        "sessionId": "root", "mode": "url", "message": "Open URL",
                        "url": "https://example.test", "elicitationId": "opaque",
                    ],
                ],
            ])
            let batch = client.rpc.waitInbound(timeout: 2).messages
            guard batch.count == 1, case .request(let url)? = batch.first else {
                return XCTFail("Only the pending URL request is deliverable")
            }
            try client.respond(to: url, result: ["action": "accept"])
            _ = try transport.nextWrite()
            let deleting = Task { try await client.deleteSession(id: "root") }
            try transport.result(for: transport.nextWrite(), [:])
            _ = try await deleting.value
            try transport.emit([
                completion("unknown"), completion("opaque"), completion("opaque"),
                ["jsonrpc": "2.0", "method": "_test/barrier"],
            ])
            var methods: [String] = []
            let deadline = ContinuousClock.now + .seconds(2)
            while !methods.contains("_test/barrier"), .now < deadline {
                for message in client.rpc.waitInbound(timeout: 0.1).messages {
                    if case .notification(let notification) = message { methods.append(notification.method) }
                }
            }
            XCTAssertEqual(methods, ["elicitation/complete", "_test/barrier"])
        }
    }

    func testRejectedURLCannotReuseAPendingPermissionRequestID() async throws {
        let (client, transport) = try await open(managed: true, elicitation: true)
        defer { client.close() }
        var buffered: [JSONRPCInboundMessage] = []
        func url(_ id: String) -> JSONRecord {
            [
                "jsonrpc": "2.0", "id": id, "method": "elicitation/create",
                "params": [
                    "sessionId": "root", "mode": "url", "message": "Test",
                    "url": "https://example.test", "elicitationId": "outstanding",
                ],
            ]
        }
        try transport.emit([url("first-url"), request("approval", "session/request_permission", session: "root")])
        _ = try readRequest(client, buffered: &buffered)
        let approval = try readRequest(client, buffered: &buffered)
        XCTAssertEqual(approval.request.id, .string("approval"))
        try transport.emit([url("approval")])
        let end = client.rpc.waitInbound(timeout: 2)
        XCTAssertTrue(end.failure?.contains("Duplicate inbound request ID") == true)
        client.close()
        XCTAssertFalse(transport.hasQueuedWrites)
        XCTAssertThrowsError(try approval.respond(result: ACPPermissionOutcome.selected("allow").payload))
    }

    func testSharedURLReservationsFollowManagedEndpointAndPreserveQueuedCompletionOwner() async throws {
        let (client, transport) = try await open(
            agent: ["sessionCapabilities": ["list": JSONRecord()]], managed: true, elicitation: true)
        defer { client.close() }
        let firstOwner = UUID()
        let secondOwner = UUID()
        let parent = try client.start(.listSessions())
        let parentFrame = try transport.nextWrite()
        var buffered: [JSONRPCInboundMessage] = []
        func openURL(_ requestID: String, _ id: String, session: String? = nil, owner: UUID) throws
            -> ACPIncomingRequest
        {
            var params: JSONRecord = [
                "mode": "url", "message": "Open fixture", "url": "https://example.test", "elicitationId": id,
            ]
            if let session {
                params["sessionId"] = session
            } else {
                params["sessionId"] = NSNull()
                params["requestId"] = parent.jsonValue
            }
            try transport.emit([
                ["jsonrpc": "2.0", "id": requestID, "method": "elicitation/create", "params": params]
            ])
            let incoming = try readRequest(client, buffered: &buffered)
            incoming.associateRequestScopedURL(with: owner)
            return incoming
        }
        func accept(_ incoming: ACPIncomingRequest) throws {
            try incoming.respond(result: ["action": "accept"])
            XCTAssertEqual((try transport.nextWrite()["result"] as? JSONRecord)?["action"] as? String, "accept")
        }
        func completed(_ id: String) -> JSONRecord {
            ["jsonrpc": "2.0", "method": "elicitation/complete", "params": ["elicitationId": id]]
        }

        let decomposed = "e\u{301}"
        let composed = "\u{e9}"
        let first = try openURL("reused-request", "retired", owner: firstOwner)
        try accept(first)
        try accept(openURL("queued-request", "queued", owner: firstOwner))
        try accept(openURL("other-request", decomposed, owner: secondOwner))
        try accept(openURL("session-request", composed, session: "session", owner: firstOwner))
        let pending = try openURL("pending-request", "pending", owner: firstOwner)
        // The parent reply precedes completion while both endpoint owners remain attached.
        try transport.result(for: parentFrame, ["sessions": []])
        _ = try await client.rpc.awaitResponse(id: parent)
        try transport.emit([completed("queued")])
        let batch = client.rpc.waitInbound(timeout: 2).messages
        guard batch.count == 1, case .notification(let queued)? = batch.first else {
            return XCTFail("Expected the completion after the parent response")
        }
        XCTAssertEqual(queued.requestScopedElicitationOwner, firstOwner)

        client.rpc.detachRequestScopedURLs(owner: firstOwner)
        try pending.respond(result: ["action": "cancel"])
        _ = try transport.nextWrite()
        try accept(openURL("pending-request", "pending", owner: secondOwner))
        try transport.emit([completed("retired")])
        let replacement = try openURL("reused-request", "retired", owner: secondOwner)
        first.associateRequestScopedURL(with: firstOwner)
        client.rpc.detachRequestScopedURLs(owner: firstOwner)
        try accept(replacement)
        try transport.emit([
            completed("retired"), completed("pending"), completed(decomposed), completed(composed),
            ["jsonrpc": "2.0", "method": "_test/end"],
        ])
        var seen: [(Data, UUID?)] = []
        let deadline = ContinuousClock.now + .seconds(2)
        while .now < deadline {
            for message in client.rpc.waitInbound(timeout: 0.1).messages {
                guard case .notification(let notification) = message else { continue }
                if notification.method == "_test/end" {
                    XCTAssertEqual(seen.map(\.0), ["retired", "pending", decomposed, composed].map { Data($0.utf8) })
                    XCTAssertEqual(seen.map(\.1), [secondOwner, secondOwner, secondOwner, nil])
                    return
                }
                let id = try XCTUnwrap(notification.params["elicitationId"] as? String)
                seen.append((Data(id.utf8), notification.requestScopedElicitationOwner))
            }
        }
        XCTFail("Missing completion barrier")
    }

    func testUnmanagedRootCloseDiscardsAcceptedChildURLCompletion() async throws {
        let (client, transport) = try await open(
            agent: ["sessionCapabilities": ["close": JSONRecord()]], subagents: true, elicitation: true)
        defer { client.close() }
        XCTAssertTrue(client.bindRootSession("root"))
        let child = try XCTUnwrap(ACPSubagentUpdate(["sessionId": "child"]))
        XCTAssertNotNil(client.observeSubagent(parentID: "root", update: child))
        try transport.emit([
            [
                "jsonrpc": "2.0", "id": "url", "method": "elicitation/create",
                "params": [
                    "sessionId": "child", "mode": "url", "message": "Test", "url": "https://example.test",
                    "elicitationId": "closed",
                ],
            ]
        ])
        let received = client.rpc.waitInbound(timeout: 2).messages.first
        guard case .request(let request)? = received else { return XCTFail("Expected the URL elicitation") }
        try client.respond(to: request, result: ["action": "accept"])
        _ = try transport.nextWrite()
        let closing = Task { try await client.closeSession(id: "root") }
        try transport.result(for: transport.nextWrite(), [:])
        _ = try await closing.value
        try transport.emit([
            ["jsonrpc": "2.0", "method": "elicitation/complete", "params": ["elicitationId": "closed"]],
            ["jsonrpc": "2.0", "method": "_test/barrier"],
        ])
        let messages = client.rpc.waitInbound(timeout: 2).messages
        guard messages.count == 1, case .notification(let barrier)? = messages.first else {
            return XCTFail("Expected only the barrier notification")
        }
        XCTAssertEqual(barrier.method, "_test/barrier")
    }

    func testCommitAndCancelWriteFailureLeaveTheCorrectRequestOwner() async throws {
        let (client, transport) = try await open(managed: true, services: Self.serviceCapabilities, sessionIDs: ["a"])
        defer { client.close() }
        var buffered: [JSONRPCInboundMessage] = []
        _ = try client.start(.prompt(sessionID: "a", contentBlocks: [.text("work")]))
        _ = try transport.nextWrite()
        try transport.emit([
            request(10, "fs/write_text_file", session: "a"),
            request(11, "session/request_permission", session: "a"),
        ])
        let write = try readRequest(client, buffered: &buffered)
        let approval = try readRequest(client, buffered: &buffered)
        try write.claimExecution()
        try transport.emit([cancel(10)])
        _ = client.rpc.waitInbound(timeout: 2)
        XCTAssertFalse(write.isCancelled)
        try write.respond(result: [:] as JSONRecord)
        XCTAssertEqual(try transport.nextWrite()["id"] as? Int, 10)

        transport.rejectNextFirstByte()
        XCTAssertThrowsError(try client.cancelPrompt(sessionID: "a"))
        XCTAssertFalse(approval.isCancelled)
        try approval.respond(result: ACPPermissionOutcome.selected("allow").payload)
        XCTAssertEqual(try transport.nextWrite()["id"] as? Int, 11)

        try transport.emit([request(12, "terminal/wait_for_exit", session: "a")])
        let wait = try readRequest(client, buffered: &buffered)
        let ended = expectation(description: "disconnect cancellation signal")
        wait.onCancellation { ended.fulfill() }
        client.close()
        await fulfillment(of: [ended], timeout: 2)
        XCTAssertTrue(wait.isCancelled)
    }

    func testCloseReceiptClearsPromptAndReverseRequestsWithoutSubagents() async throws {
        let (client, transport) = try await open(
            agent: ["sessionCapabilities": ["close": [:], "resume": [:]]], managed: true,
            services: Self.serviceCapabilities, sessionIDs: ["first", "other"])
        defer { client.close() }
        var buffered: [JSONRPCInboundMessage] = []
        let prompt = try client.start(.prompt(sessionID: "first", contentBlocks: [.text("work")]))
        _ = try transport.nextWrite()
        _ = try client.start(.prompt(sessionID: "other", contentBlocks: [.text("work")]))
        _ = try transport.nextWrite()

        try transport.emit([
            request("first", "session/request_permission", session: "first"),
            request("other", "session/request_permission", session: "other"),
            request("release", "terminal/release", session: "first"),
        ])
        let pending = try readRequest(client, buffered: &buffered)
        let other = try readRequest(client, buffered: &buffered)
        let releasedTerminal = try readRequest(client, buffered: &buffered)
        try releasedTerminal.claimExecution()
        let closing = Task { try await client.closeSession(id: "first") }
        let frame = try transport.nextWrite()
        try transport.emit([
            [
                "jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"]),
                "error": ["code": ACPProtocol.ErrorCode.resourceNotFound, "message": "Already closed"],
            ]
        ])
        let receipt = try await closing.value
        XCTAssertEqual(receipt, .alreadyAbsent)
        XCTAssertEqual(try transport.nextWrite()["id"] as? String, "first")
        XCTAssertTrue(pending.isCancelled)
        XCTAssertFalse(other.isCancelled)
        XCTAssertFalse(client.rpc.hasPendingRequest(prompt))
        XCTAssertFalse(releasedTerminal.isCancelled)
        try releasedTerminal.respond(result: [:] as JSONRecord)
        XCTAssertEqual(try transport.nextWrite()["id"] as? String, "release")
        XCTAssertThrowsError(try client.start(.prompt(sessionID: "first", contentBlocks: [.text("closed")]))) {
            XCTAssertEqual($0 as? ACPClientError, .invalidParameters("sessionId: session setup is incomplete"))
        }
        let resumed = try client.start(.resumeSession(id: "first", cwd: "/work"))
        try transport.result(for: transport.nextWrite(), [:])
        _ = try await client.rpc.awaitResponse(id: resumed)
        _ = try client.start(.prompt(sessionID: "first", contentBlocks: [.text("after recovery")]))
        XCTAssertEqual(try transport.nextWrite()["method"] as? String, "session/prompt")
    }

    func testManagedDefaultResponseConsumesTheHandleAndPermitsWireIDReuse() async throws {
        let (client, transport) = try await open(managed: true, services: Self.serviceCapabilities)
        defer { client.close() }
        var buffered: [JSONRPCInboundMessage] = []
        try transport.emit([request("reused", "_example/unknown", session: "s")])
        let unsupported = try readRequest(client, buffered: &buffered)
        for reply in [
            { try client.sendRequestCancelled(id: unsupported.request.id) },
            { try client.rpc.sendResponse(id: unsupported.request.id, result: [:] as JSONRecord) },
            { try client.rpc.sendErrorResponse(id: unsupported.request.id, code: -32601, message: "Unknown") },
        ] {
            XCTAssertThrowsError(try reply()) { XCTAssertEqual($0 as? ACPClientError, .managedResponseRequired) }
        }
        XCTAssertFalse(transport.hasQueuedWrites)
        try client.rejectUnhandled(unsupported.request)
        XCTAssertEqual((try transport.nextWrite()["error"] as? JSONRecord)?["code"] as? Int, -32601)
        try transport.emit([cancel("reused"), request("reused", "fs/read_text_file", session: "s")])
        let next = try readRequest(client, buffered: &buffered)
        try client.respond(to: next.request, result: ["content": "fresh"])
        XCTAssertEqual((try transport.nextWrite()["result"] as? JSONRecord)?["content"] as? String, "fresh")
    }

    func testCapabilityRejectionsNeverReachTheInboundQueue() async throws {
        let combinations: [(services: JSONRecord, allowed: Set<String>)] = [
            ([:], []),
            (["fs": ["readTextFile": true, "writeTextFile": 1], "terminal": false], ["fs/read_text_file"]),
            (
                ["fs": ["readTextFile": false, "writeTextFile": true], "terminal": true],
                [
                    "fs/write_text_file", "terminal/create", "terminal/output", "terminal/wait_for_exit",
                    "terminal/kill", "terminal/release",
                ]
            ),
        ]
        let methods = [
            "fs/read_text_file", "fs/write_text_file", "terminal/create", "terminal/output",
            "terminal/wait_for_exit", "terminal/kill", "terminal/release",
        ]
        for (index, combination) in combinations.enumerated() {
            let (client, transport) = try await open(managed: index != 0, services: ACPWireObject(combination.services))
            defer { client.close() }
            try transport.emit(
                methods.map { request($0, $0, session: "test") } + [
                    ["jsonrpc": "2.0", "method": "_test/barrier"]
                ])
            var received: [String] = []
            var reachedBarrier = false
            while !reachedBarrier {
                let batch = client.rpc.waitInbound(timeout: 2)
                guard !batch.messages.isEmpty else { return XCTFail("Missing inbound frame") }
                for message in batch.messages {
                    switch message {
                    case .request(let request): received.append(request.method)
                    case .notification(let notification):
                        XCTAssertEqual(notification.method, "_test/barrier")
                        reachedBarrier = true
                    }
                }
            }
            XCTAssertEqual(received, methods.filter(combination.allowed.contains))
            for denied in methods where !combination.allowed.contains(denied) {
                let reply = try transport.nextWrite()
                XCTAssertEqual(reply["id"] as? String, denied)
                XCTAssertEqual((reply["error"] as? JSONRecord)?["code"] as? Int, -32601)
            }
            XCTAssertFalse(transport.hasQueuedWrites)
        }
    }

    func testAnOlderReadBatchCannotUseNewlyAdvertisedCapabilities() async throws {
        let transport = TestTransport()
        let rpc = JSONRPCConnection(transport: transport, maximumQueueCount: 1)
        let client = ACPClient(rpc: rpc)
        defer { client.close() }

        let barrier = try rpc.sendRequest(method: "_test/barrier")
        _ = try transport.nextWrite()
        try transport.emit([
            ["jsonrpc": "2.0", "method": "_test/fillQueue"],
            ["jsonrpc": "2.0", "id": barrier.jsonValue, "result": [:] as JSONRecord],
            ["jsonrpc": "2.0", "method": "_test/backpressure"],
            request("older", "fs/read_text_file", session: "test"),
        ])
        _ = try await rpc.awaitResponse(id: barrier, timeout: 2)
        let handshake = Task {
            try await client.initialize(
                info: .init(name: "test", version: "1"), capabilities: ["fs": ["readTextFile": true]])
        }
        try transport.result(for: transport.nextWrite(), ["protocolVersion": 1])
        for method in ["_test/fillQueue", "_test/backpressure"] {
            let batch = rpc.waitInbound(timeout: 2)
            guard case .notification(let notification)? = batch.messages.first else {
                return XCTFail("Expected queued notification")
            }
            XCTAssertEqual(notification.method, method)
        }
        let rejection = try transport.nextWrite()
        XCTAssertEqual(rejection["id"] as? String, "older")
        XCTAssertEqual((rejection["error"] as? JSONRecord)?["code"] as? Int, -32601)
        _ = try await handshake.value

        try transport.emit([request("newer", "fs/read_text_file", session: "test")])
        guard case .request(let incoming)? = rpc.waitInbound(timeout: 2).messages.first else {
            return XCTFail("Expected a request after the advertisement")
        }
        XCTAssertEqual(incoming.id, .string("newer"))
    }

    func testCapabilityRejectionCannotSettleAnotherManagedRequest() async throws {
        let (client, transport) = try await open(managed: true)
        defer { client.close() }
        try transport.emit([request("same", "_test/managed", session: "test")])
        var buffered: [JSONRPCInboundMessage] = []
        let original = try readRequest(client, buffered: &buffered)
        try transport.emit([request("same", "fs/read_text_file", session: "test")])
        let failure = client.rpc.waitInbound(timeout: 2)
        XCTAssertEqual(failure.failure, "Duplicate inbound request ID")
        XCTAssertFalse(transport.hasQueuedWrites)
        XCTAssertThrowsError(try original.respond(result: [:] as JSONRecord))
    }

    func testRequestScopedElicitationAcceptsAnExplicitNullParentID() async throws {
        let (client, transport) = try await open(managed: true, elicitation: true)
        defer { client.close() }
        try client.rpc.sendRequest(id: .null, method: "_test/parent")
        let parent = try transport.nextWrite()
        let params: JSONRecord = [
            "requestId": NSNull(), "mode": "form", "message": "Input",
            "requestedSchema": ["type": "object", "properties": [:] as JSONRecord],
        ]
        try transport.emit([["jsonrpc": "2.0", "id": "input", "method": "elicitation/create", "params": params]])
        var buffered: [JSONRPCInboundMessage] = []
        let elicitation = try readRequest(client, buffered: &buffered)
        XCTAssertEqual(elicitation.request.parentRequestID, .some(.null))
        XCTAssertFalse(try client.rejectInvalidElicitation(elicitation.request))
        try elicitation.respond(result: ["action": "decline"])
        XCTAssertEqual(try transport.nextWrite()["id"] as? String, "input")
        try transport.result(for: parent, ["done": true])
        XCTAssertEqual(try client.rpc.waitResponse(id: .null).resultRecord?["done"] as? Bool, true)
    }

    private func open(
        agent: JSONRecord = [:], managed: Bool = false, subagents: Bool = false, elicitation: Bool = false,
        services: ACPWireObject? = nil, sessionIDs: [String] = []
    ) async throws -> (ACPClient, TestTransport) {
        let transport = TestTransport()
        let client = ACPClient(transport: transport, managesIncomingRequests: managed)
        let handshake = Task {
            var capabilities = services?.record ?? [:]
            if subagents { capabilities["subagents"] = JSONRecord() }
            if elicitation { capabilities["elicitation"] = ["form": JSONRecord(), "url": JSONRecord()] }
            return try await client.initialize(info: .init(name: "test", version: "1"), capabilities: capabilities)
        }
        try transport.result(for: transport.nextWrite(), ["protocolVersion": 1, "agentCapabilities": agent])
        _ = try await handshake.value
        for sessionID in sessionIDs {
            let opened = try client.start(.newSession(cwd: "/work"))
            try transport.result(for: transport.nextWrite(), ["sessionId": sessionID])
            _ = try await client.rpc.awaitResponse(id: opened)
        }
        return (client, transport)
    }

    private func readRequest(
        _ client: ACPClient, buffered: inout [JSONRPCInboundMessage], skippingCancelled: Bool = false
    ) throws -> ACPIncomingRequest {
        let deadline = Date().addingTimeInterval(2)
        while !buffered.isEmpty || Date() < deadline {
            if buffered.isEmpty { buffered = client.rpc.waitInbound(timeout: 0.1).messages }
            if !buffered.isEmpty, case .request(let request) = buffered.removeFirst(),
                let handle = request.managed, !skippingCancelled || !handle.isCancelled
            {
                return handle
            }
        }
        throw JSONRPCConnectionError.failure("Expected a managed request")
    }

    private func request(_ id: Any, _ method: String, session: String) -> JSONRecord {
        ["jsonrpc": "2.0", "id": id, "method": method, "params": ["sessionId": session]]
    }

    private func childState(_ session: String, parent: String, reason: String) -> JSONRecord {
        [
            "jsonrpc": "2.0", "method": "session/update",
            "params": [
                "sessionId": parent,
                "update": [
                    "sessionUpdate": "subagent_update", "sessionId": session,
                    "state": ["state": "idle", "stopReason": reason],
                ] as JSONRecord,
            ] as JSONRecord,
        ]
    }

    private func elicitationRequest(_ id: String, session: String) -> JSONRecord {
        [
            "jsonrpc": "2.0", "id": id, "method": "elicitation/create",
            "params": [
                "sessionId": session, "mode": "form", "message": "Test", "requestedSchema": JSONRecord(),
            ] as JSONRecord,
        ]
    }

    private func cancel(_ id: Any) -> JSONRecord {
        ["jsonrpc": "2.0", "method": "$/cancel_request", "params": ["requestId": id]]
    }
}
