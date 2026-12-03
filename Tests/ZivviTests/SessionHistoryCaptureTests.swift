import XCTest
import WorkspacePersistence
@testable import ACPRuntimeAdapter
import AgentRuntimeCore
@testable import OrchestrationCore

@MainActor final class SessionHistoryCaptureTests: XCTestCase {
    func testStreamingCheckpointFiltersThoughtAndPreservesRemoteMessageIdentity() async throws {
        let runtime = FakeRuntime()
        let controller = SessionController()
        var rows: [HistoryWrite] = []
        var turns: [RecordedTurnRecord] = []
        controller.onHistoryChange = { _, changes, records, _, _ in
            rows += changes
            turns += records
        }
        await controller.connect(runtime)
        let liveID = UUID()
        let source = Data("message-01".utf8)
        func emit(_ event: AgentEvent) {
            controller.receive(.init(instanceID: runtime.instanceID, event: event))
        }
        emit(.assistantStarted(liveID))
        emit(.assistantMessageIdentity(liveID, source))
        emit(.thought("transient thought"))
        for _ in 0..<1_000 { emit(.textDelta(liveID, 0, "x")) }
        XCTAssertTrue(rows.isEmpty)
        controller.flushHistoryChanges()
        let message = try XCTUnwrap(rows.first)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(message.item.text, String(repeating: "x", count: 1_000))
        XCTAssertEqual(message.item.sourceMessageID, source)
        emit(.settled(aborted: false))
        XCTAssertEqual(turns.last?.id, message.turn?.id)
        XCTAssertEqual(turns.last?.status, .completed)
        var replay = HistoryItem(id: "replay-99", kind: .assistant, text: "x")
        replay.sourceMessageID = source
        emit(.historyReplayed([replay]))
        XCTAssertEqual(rows.last?.sourceID, message.sourceID)
        _ = await controller.disconnect()
    }

    func testRootReplayKeepsSameToolIDFromEarlierRemoteBinding() async throws {
        let segment = HistorySegment(sessionID: UUID(), segmentID: UUID())
        let runtime = FakeRuntime()
        let controller = SessionController()
        func record(_ remoteID: String, _ output: String) -> HistoryMessage {
            let tool = RuntimeTool(id: "shared", name: "read", output: output, state: .completed)
            let item = HistoryItem(id: "tool-row", kind: .tool, tool: tool)
            let write = HistoryWrite(sourceID: HistoryWrite.toolSourceID(tool.id), item: item)
            return .init(reference: .init(segment: segment, childID: nil, messageID: UUID()), ordinal: 0,
                         runtimeID: "agent", remoteSessionID: remoteID, write: write, files: [], missingFiles: [])
        }
        let earlier = record("previous", "original")
        let current = record("current", "live")
        controller.onHistoryChange = { _, _, _, _, _ in }
        controller.showCanonicalHistory([earlier], children: [], partial: false)
        await controller.connect(runtime)
        controller.bindCanonicalChildren(segment: segment, runtimeID: "agent", remoteID: "current")
        controller.receive(.init(instanceID: runtime.instanceID, event: .historyReplayed([earlier.item])))
        let tool = try XCTUnwrap(current.item.tool)
        controller.receive(.init(instanceID: runtime.instanceID, event: .tool(tool)))
        controller.applyCanonicalReplay([earlier, current], partial: true)
        XCTAssertEqual(controller.transcript.compactMap { $0.tool?.output }, ["original", "live"])
        XCTAssertEqual(controller.transcript.first?.historyReference, earlier.reference)
        _ = await controller.disconnect(force: true)
    }

    func testLargeReceivedToolOutputsSurviveRootAndChildStorageWithBoundedDisplay() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("workspace.store")
        let store = try SwiftDataWorkspaceStore(url: url)
        let project = ProjectRecord(path: dir.path)
        let session = SessionReference(projectID: project.id, runtimeID: "agent")
        var snapshot = WorkspaceSnapshot()
        snapshot.revision = 1
        snapshot.sessions = [session]
        snapshot.projects = [project]
        try await store.save(snapshot)
        let scope = HistorySegment(sessionID: session.id, segmentID: session.segmentID)
        let controller = SessionController()
        let runtime = FakeRuntime()
        await controller.connect(runtime)
        var batches: [HistoryBatch] = []
        controller.onHistoryChange = { child, writes, _, replay, partial in
            batches.append(.init(segment: scope, runtimeID: "agent", remoteSessionID: "root",
                                 child: child, messages: writes, partial: partial, replay: replay))
        }
        let text = String(repeating: "x", count: ACPEventMapper.maximumOutputLength) + "unique tail"
        var live = ACPEventMapper()
        let rootEvents = live.mapSessionUpdate(["sessionUpdate": "tool_call", "toolCallId": "tool",
                                                "title": "read", "rawOutput": text]).events
        for event in rootEvents { controller.receive(.init(instanceID: runtime.instanceID, event: event)) }
        XCTAssertEqual(controller.transcript.last?.tool?.output.count, ACPEventMapper.maximumOutputLength)
        XCTAssertNil(controller.transcript.last?.tool?.receivedOutput)

        var replay = ACPEventMapper()
        replay.beginHistoryReplay()
        _ = replay.mapSessionUpdate(["sessionUpdate": "tool_call", "toolCallId": "tool", "title": "read",
                                     "content": [["type": "content", "content": ["type": "text", "text": text]]]])
        let items = replay.finishHistoryReplay()
        let child = RuntimeSubagent(sessionID: "child", parentID: "root", title: "Review", detail: nil,
                                    state: "idle", stopReason: nil, error: nil, canCancel: false,
                                    history: items, legacyPlan: [], plans: [], booleanOptions: [],
                                    selectOptions: [], usage: nil, workingDirectory: nil,
                                    historyChanges: items, historyIsReplay: true)
        controller.receive(.init(instanceID: runtime.instanceID, event: .subagentUpdated(child)))
        XCTAssertNil(controller.subagents.first?.history.first?.tool?.receivedOutput)
        for batch in batches { try await store.commitHistory(batch) }
        let reopened = try SwiftDataWorkspaceStore(url: url)
        let children = try await reopened.historyChildren(scope)
        let childID = try XCTUnwrap(children.first?.id)
        for id: UUID? in [nil, childID] {
            let page = try await reopened.historyPage(scope, childID: id, after: nil, limit: 10)
            let row = try XCTUnwrap(page.messages.first)
            let output = try XCTUnwrap(row.item.tool?.historicalOutput)
            XCTAssertEqual(output.text, text)
            XCTAssertFalse(output.truncated)
            XCTAssertTrue(row.displayItem.tool?.truncated == true)
            XCTAssertNil(row.displayItem.tool?.receivedOutput)
        }
        _ = await controller.disconnect()
    }

    func testToolSettlementAndUnknownRecoveryPreserveReceiptAndInstance() async throws {
        for exit in ["settled", "closed", "lost"] {
            let runtime = FakeRuntime()
            let controller = SessionController()
            await controller.connect(runtime)
            var writes: [(HistoryWrite, Bool)] = []
            controller.onHistoryChange = { _, items, _, _, partial in
                writes += items.map { ($0, partial) }
            }
            var tool = RuntimeTool(id: "command", name: "read")
            tool.output = "preview"
            tool.receivedOutput = .init(text: "original complete output", truncated: false)
            controller.receive(.init(instanceID: runtime.instanceID, event: .tool(tool)))
            let first = try XCTUnwrap(writes.first?.0)
            let scope = HistorySegment(sessionID: UUID(), segmentID: UUID())
            let message = HistoryMessage(reference: .init(segment: scope, childID: nil, messageID: UUID()),
                                         ordinal: 1, runtimeID: "agent", remoteSessionID: "root", write: first,
                                         files: [], missingFiles: [])
            XCTAssertEqual(message.item.tool?.state, .running)
            XCTAssertEqual(message.displayItem.tool?.state, .uncertain)
            switch exit {
            case "settled": controller.receive(.init(instanceID: runtime.instanceID, event: .settled(aborted: false)))
            case "closed": _ = await controller.disconnect(force: true)
            default: controller.receive(.init(instanceID: runtime.instanceID, event: .disconnected(cleanupConfirmed: false)))
            }
            let (last, partial) = try XCTUnwrap(writes.last)
            XCTAssertEqual(writes.count, 2)
            XCTAssertEqual(last.sourceID, first.sourceID)
            XCTAssertEqual(last.observationID, runtime.instanceID)
            XCTAssertEqual(last.item.tool?.state, exit == "lost" ? .uncertain : .interrupted)
            XCTAssertEqual(last.item.tool?.historicalOutput.text, "original complete output")
            XCTAssertEqual(partial, exit == "lost")
            _ = await controller.disconnect(force: true)
        }
    }

    func testReconnectedChildKeepsSavedPagesAndScopedReferencesThroughPartialReplay() async throws {
        let runtime = FakeRuntime()
        let root = try await runtime.currentSession().id
        let scope = HistorySegment(sessionID: UUID(), segmentID: UUID())
        let frozen = HistorySegment(sessionID: scope.sessionID, segmentID: UUID())
        func child(_ scope: HistorySegment, id: String, parent: String) -> HistoryChild {
            .init(segment: scope, id: UUID(), source: .init(id: id, parentID: parent, title: id),
                  runtimeID: "agent", remoteSessionID: root)
        }
        let worker = child(scope, id: "worker", parent: root)
        let oldWorker = child(frozen, id: "worker", parent: root)
        let nested = child(scope, id: "nested", parent: "worker")
        var message = HistoryItem(id: "remote", kind: .assistant, text: "saved prefix")
        message.sourceMessageID = Data("message".utf8)
        let stored = HistoryMessage(reference: .init(segment: scope, childID: worker.id, messageID: UUID()), ordinal: 1,
                                    runtimeID: "agent", remoteSessionID: root,
                                    write: .init(sourceID: "message:assistant:bWVzc2FnZQ==", item: message),
                                    files: [], missingFiles: [])
        let children = [(worker, [stored]), (oldWorker, []), (nested, [])]
        let controller = SessionController()
        controller.showCanonicalHistory([], children: children, partial: true)
        await controller.connect(runtime)
        controller.bindCanonicalChildren(segment: scope, runtimeID: "agent", remoteID: root)
        func send(_ history: [HistoryItem], replay: Bool) {
            let update = RuntimeSubagent(sessionID: "worker", parentID: root, title: "Agent", detail: nil,
                                         state: replay ? nil : "running", stopReason: nil, error: nil, canCancel: !replay,
                                         history: history, legacyPlan: [], plans: [], booleanOptions: [], selectOptions: [],
                                         usage: nil, workingDirectory: nil, historyChanges: history, historyIsReplay: replay)
            controller.receive(.init(instanceID: runtime.instanceID, event: .subagentUpdated(update)))
        }
        send([.init(id: "anonymous", kind: .assistant, text: "unconfirmed overlap")], replay: true)
        XCTAssertEqual(controller.subagents.first?.history.map(\.text), ["saved prefix"])
        let liveTool = HistoryItem(id: "acp-tool", kind: .tool, tool: .init(id: "fresh", name: "watch"))
        send([liveTool], replay: false)
        controller.setCanonicalChildren(children)
        let active = try XCTUnwrap(controller.subagents.first)
        XCTAssertEqual(active.sessionID, worker.id.uuidString)
        XCTAssertEqual(active.history.map(\.id), [stored.reference.messageID.uuidString, liveTool.id])
        XCTAssertEqual(controller.committedChildReference(active.history[0], in: active), stored.reference)
        XCTAssertNil(controller.committedChildReference(active.history[1], in: active))
        XCTAssertEqual(controller.liveChildSourceID(active), "worker")
        XCTAssertTrue(active.canCancel)
        XCTAssertNil(controller.liveChildSourceID(controller.subagents[1]))
        XCTAssertFalse(controller.subagents[1].canCancel)
        XCTAssertEqual(controller.subagents[2].parentID, worker.id.uuidString)
        let collision = RuntimeSubagent(sessionID: oldWorker.id.uuidString, parentID: "worker", title: "New child",
                                        detail: nil, state: "running", stopReason: nil, error: nil, canCancel: true,
                                        history: [], legacyPlan: [], plans: [], booleanOptions: [], selectOptions: [],
                                        usage: nil, workingDirectory: nil)
        controller.receive(.init(instanceID: runtime.instanceID, event: .subagentUpdated(collision)))
        XCTAssertEqual(controller.subagents.count, 4)
        let newChild = try XCTUnwrap(controller.subagents.last)
        XCTAssertNotEqual(newChild.id, controller.subagents[1].id)
        XCTAssertEqual(controller.liveChildSourceID(newChild), oldWorker.id.uuidString)
        XCTAssertFalse(controller.subagents[1].canCancel)
        var delegate = RuntimeTool(id: "delegate", name: "delegate")
        delegate.sessionReferences = [oldWorker.id.uuidString, "worker"]
        controller.receive(.init(instanceID: runtime.instanceID, event: .tool(delegate)))
        XCTAssertEqual(controller.transcript.last?.tool?.sessionReferences, [newChild.sessionID, worker.id.uuidString])
        controller.receive(.init(instanceID: runtime.instanceID, event: .subagentsDiscarded))
        XCTAssertEqual(controller.subagents.map(\.sessionID), [worker.id, oldWorker.id, nested.id].map(\.uuidString))
        XCTAssertEqual(controller.subagents.first?.history.map(\.text), ["saved prefix"])
        XCTAssertTrue(controller.subagents.allSatisfy { !$0.canCancel })
        _ = await controller.disconnect(force: true)
    }

    func testChildCaptureUsesOnlyObservedChangesAndIgnoresRetiredInstance() async {
        let runtime = FakeRuntime()
        let controller = SessionController()
        await controller.connect(runtime)
        var captured: [HistoryWrite] = []
        var sources: [HistoryChildSource] = []
        var replayFlags: [Bool] = []
        controller.onHistoryChange = { child, rows, _, replay, _ in
            if let child { sources.append(child); replayFlags.append(replay) }
            captured.append(contentsOf: rows)
        }
        let old = HistoryItem(id: "prior", kind: .user, text: "prior")
        let latest = HistoryItem(id: "current", kind: .assistant, text: "received")
        let update = RuntimeSubagent(sessionID: "child", parentID: "root", title: "Review", detail: nil,
                                     state: "running", stopReason: nil, error: nil, canCancel: true,
                                     history: [old, latest], legacyPlan: [], plans: [], booleanOptions: [],
                                     selectOptions: [], usage: nil, workingDirectory: "/outside",
                                     thought: "private", historyChanges: [latest], precedingReplayChanges: [old])
        controller.receive(.init(instanceID: UUID(), event: .subagentUpdated(update)))
        controller.receive(.init(instanceID: runtime.instanceID, event: .subagentUpdated(update)))
        controller.receive(.init(instanceID: runtime.instanceID, event: .subagentsDiscarded))
        XCTAssertEqual(sources.map(\.id), ["child", "child"])
        XCTAssertEqual(replayFlags, [true, false])
        XCTAssertEqual(captured.map(\.item.text), ["prior", "received"])
        XCTAssertTrue(captured[0].files.isEmpty)
        _ = await controller.disconnect()
    }
}
