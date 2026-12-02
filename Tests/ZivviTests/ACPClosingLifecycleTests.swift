import AgentRuntimeCore
import Foundation
import OrchestrationCore
import XCTest
@testable import ACPRuntimeAdapter

@MainActor
final class ACPClosingLifecycleTests: XCTestCase {
    func testDisconnectRetainsTheLastToolUpdateFromTheRuntimeChannel() async {
        let controller = SessionController()
        let runtime = LifecycleRuntime()
        await controller.connect(runtime)
        runtime.emit(.backgroundOutput([.tool(.init(id: "local-tool", name: "Fixture", output: "Initial output"))]))
        let displayed = await waitUntil { controller.transcript.last?.tool?.output == "Initial output" }
        XCTAssertTrue(displayed)

        let disconnected = await controller.disconnect()
        XCTAssertTrue(disconnected)
        XCTAssertEqual(controller.connection, .disconnected)
        XCTAssertEqual(controller.transcript.last?.tool?.output, "Final output")
    }

    func testStopWaitsForOrderedNaturalAndCancelledSettlements() async {
        for aborted in [false, true] {
            let controller = SessionController()
            let runtime = LifecycleRuntime()
            runtime.stopEvent = .settled(aborted: aborted)
            var outcomes: [TurnStatus] = []
            controller.onTurnFinished = { outcomes.append($0.status) }
            await controller.connect(runtime)
            await controller.sendDraft(.init(text: "Run the fixture"))

            await controller.stop()

            XCTAssertEqual(outcomes, [aborted ? .stopped : .completed])
            XCTAssertEqual(controller.phase, .idle)
            XCTAssertFalse(controller.isStopping)
            _ = await controller.disconnect()
        }
    }

    func testStopKeepsAnOrderedUnknownOutcome() async {
        let controller = SessionController()
        let runtime = LifecycleRuntime()
        runtime.stopEvent = .failure(.init(.outcomeUnknown, "Fixture did not confirm the result"))
        var outcomes: [TurnStatus] = []
        controller.onTurnFinished = { outcomes.append($0.status) }
        await controller.connect(runtime)
        await controller.sendDraft(.init(text: "Run the fixture"))

        await controller.stop()

        XCTAssertEqual(outcomes, [.uncertain])
        XCTAssertEqual(controller.phase, .uncertain)
        XCTAssertEqual(controller.failure?.detail, "Fixture did not confirm the result")
        _ = await controller.disconnect(force: true)
    }

    func testStopKeepsSettlementWhenTheStopCallFailsAfterTheTurnEnds() async {
        let controller = SessionController()
        let runtime = LifecycleRuntime()
        runtime.stopEvent = .settled(aborted: false)
        runtime.stopError = .init(.connection, "Fixture could not send the final stop")
        var outcomes: [TurnStatus] = []
        controller.onTurnFinished = { outcomes.append($0.status) }
        await controller.connect(runtime)
        await controller.sendDraft(.init(text: "Run the fixture"))

        await controller.stop()

        XCTAssertEqual(outcomes, [.completed])
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.failure)
        _ = await controller.disconnect()
    }

    func testLateStopConfirmationUpdatesTheOriginalTurnAndClearsTimeout() async throws {
        let controller = SessionController()
        let runtime = LifecycleRuntime()
        runtime.stopEvent = nil
        runtime.stopError = .init(.outcomeUnknown, "Stop still pending")
        var outcomes: [(UUID, TurnStatus)] = []
        controller.onTurnFinished = { outcomes.append(($0.id, $0.status)) }
        await controller.connect(runtime)
        await controller.sendDraft(.init(text: "Run the fixture"))

        let turn = try XCTUnwrap(controller.activeTurn)
        await controller.stop()
        XCTAssertEqual(controller.failure, runtime.stopError)
        XCTAssertEqual(turn.status, .uncertain)
        XCTAssertNil(turn.endedAt)

        let lateAssistant = UUID()
        let backgroundAssistant = UUID()
        let lateTool = RuntimeTool(id: "late-tool", name: "Late tool")
        let lateCompaction = RuntimeCompaction(id: "late-compaction", status: "completed", summary: "Late summary", error: nil)
        let lateMessage = RuntimeSessionMessage(id: "late-message", sender: "child", recipient: "fixture",
                                                senderMessageID: nil, recipientMessageID: nil, text: "Late child message", images: [])
        let backgroundCompaction = RuntimeCompaction(id: "background-compaction", status: "completed", summary: "Unrelated summary", error: nil)
        let backgroundMessage = RuntimeSessionMessage(id: "background-message", sender: "child", recipient: "fixture",
                                                      senderMessageID: nil, recipientMessageID: nil, text: "Unrelated child message", images: [])
        controller.receive(.init(instanceID: runtime.instanceID, event: .batch([
            .phase(.running),
            .assistantStarted(lateAssistant),
            .assistantTimestamp(lateAssistant, 123),
            .textDelta(lateAssistant, 0, "Late reply"),
            .assistantCompleted(lateAssistant, "Late reply"),
            .tool(lateTool),
            .contextCompaction(lateCompaction),
            .sessionMessage(lateMessage),
            .backgroundOutput([
                .assistantStarted(backgroundAssistant),
                .assistantTimestamp(backgroundAssistant, 456),
                .assistantCompleted(backgroundAssistant, "Unrelated output"),
                .contextCompaction(backgroundCompaction),
                .sessionMessage(backgroundMessage)
            ])
        ])))
        controller.draft = "Next question"
        XCTAssertFalse(controller.canSend)
        XCTAssertTrue(controller.transcript.first { $0.id == "assistant:\(lateAssistant)" }?.turn === turn)
        XCTAssertTrue(controller.transcript.first { $0.id == "tool:late-tool" }?.turn === turn)
        XCTAssertTrue(controller.transcript.first { $0.id == lateCompaction.id }?.turn === turn)
        XCTAssertTrue(controller.transcript.first { $0.id == lateMessage.id }?.turn === turn)
        XCTAssertNil(controller.transcript.first { $0.id == "assistant:\(backgroundAssistant)" }?.turn)
        XCTAssertNil(controller.transcript.first { $0.id == backgroundCompaction.id }?.turn)
        XCTAssertNil(controller.transcript.first { $0.id == backgroundMessage.id }?.turn)
        XCTAssertEqual(turn.anchorAssistantTimestampMs, 123)
        XCTAssertEqual(turn.endAssistantTimestampMs, 123)
        XCTAssertEqual(turn.anchorToolCallID, lateTool.id)

        runtime.emit(.settled(aborted: true))
        let recovered = await waitUntil { controller.phase == .idle }
        XCTAssertTrue(recovered)
        XCTAssertNil(controller.failure)
        XCTAssertEqual(turn.status, .stopped)
        XCTAssertNotNil(turn.endedAt)
        XCTAssertEqual(outcomes.map(\.0), [turn.id, turn.id])
        XCTAssertEqual(outcomes.map(\.1), [.uncertain, .stopped])

        XCTAssertTrue(controller.canSend)
        await controller.sendDraft()
        let nextAssistant = UUID()
        controller.receive(.init(instanceID: runtime.instanceID, event: .assistantCompleted(nextAssistant, "Next reply")))
        let nextTurn = try XCTUnwrap(controller.transcript.last?.turn)
        XCTAssertNotEqual(nextTurn.id, turn.id)
        _ = await controller.disconnect(force: true)
    }

    func testLateFinalFailureReplacesTheStopTimeout() async throws {
        let controller = SessionController()
        let runtime = LifecycleRuntime()
        runtime.stopEvent = nil
        runtime.stopError = .init(.outcomeUnknown, "Stop still pending")
        await controller.connect(runtime)
        await controller.sendDraft(.init(text: "Original question"))
        let turn = try XCTUnwrap(controller.activeTurn)

        await controller.stop()
        let agentFailure = RuntimeFailure(.model, "Agent returned a final model error")
        controller.receive(.init(instanceID: runtime.instanceID, event: .batch([
            .failure(agentFailure), .settled(aborted: false)
        ])))

        XCTAssertEqual(turn.status, .failed)
        XCTAssertEqual(turn.failure, agentFailure)
        XCTAssertEqual(controller.failure, agentFailure)
        XCTAssertEqual(controller.retryableModelPrompt?.text, "Original question")
        _ = await controller.disconnect()
    }

    func testConfirmedDisconnectDoesNotWaitForAnUnfinishedStreamAfterCloseThrows() async {
        let controller = SessionController()
        let runtime = LifecycleRuntime()
        runtime.waitBeforeCloseFailure = {
            _ = await self.waitUntil { controller.connection == .disconnected }
        }
        await controller.connect(runtime)

        let disconnected = await controller.disconnect()
        XCTAssertTrue(disconnected)
        XCTAssertNil(controller.runtimeInstanceID)
    }

    func testGracefulACPCloseDeliversRootAndChildUpdatesBeforeReceiptOnly() async throws {
        for shared in [false, true] {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("zivvi-close-boundary-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let script = directory.appendingPathComponent("agent.py")
            try Data(Self.fixture.utf8).write(to: script)
            try Data("Synthetic project note".utf8).write(to: directory.appendingPathComponent("fixture.txt"))
            var config = ACPConfiguration(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                          arguments: ["-u", script.path], workspace: directory)
            config.clientPermissions = [.readFiles]
            let pool = shared ? ACPConnectionPool() : nil
            if let pool {
                await pool.configure([config], receipts: directory.appendingPathComponent("receipts"), sequence: 1)
            }
            let runtime = ACPRuntime(configuration: config, pool: pool)
            addTeardownBlock {
                try? await runtime.close(force: true)
                _ = await pool?.shutdown(force: true)
                try FileManager.default.removeItem(at: directory)
            }
            let controller = SessionController()
            await controller.connect(runtime)
            XCTAssertEqual(controller.connection, .connected)
            let connectedThroughPool = await runtime.sharedConnectionImpact() != nil
            XCTAssertEqual(connectedThroughPool, shared)
            try Data().write(to: directory.appendingPathComponent("seed.ready"))
            let seeded = await waitUntil {
                controller.transcript.last?.tool?.output == "Root initial"
                    && controller.subagents.first?.history.last?.tool?.output == "Child initial"
            }
            XCTAssertTrue(seeded)

            let disconnected = await controller.disconnect()
            XCTAssertTrue(disconnected)
            XCTAssertEqual(controller.transcript.last?.tool?.output, "Root before close receipt")
            XCTAssertEqual(controller.subagents.first?.history.last?.tool?.output, "Child before close receipt")
            XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("reverse.txt"), encoding: .utf8), "-32002")
        }
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private static let fixture = #"""
    import json
    from pathlib import Path
    import sys
    import time

    root = "root"
    child = "child"
    closing = None

    def send(frame):
        print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)

    def update(session, **fields):
        send({"method": "session/update", "params": {"sessionId": session, "update": fields}})

    def tool(session, kind, content):
        update(session, sessionUpdate=kind, toolCallId=session + "-tool", title="Tool", status="completed",
               content=[{"type": "content", "content": {"type": "text", "text": content}}])

    for line in sys.stdin:
        message = json.loads(line)
        method = message.get("method")
        request_id = message.get("id")
        if method == "initialize":
            send({"id": request_id, "result": {
                "protocolVersion": 1, "agentCapabilities": {"sessionCapabilities": {"close": {}}}
            }})
        elif method == "session/new":
            send({"id": request_id, "result": {"sessionId": root}})
            deadline = time.monotonic() + 5
            while not Path("seed.ready").exists():
                if time.monotonic() > deadline:
                    sys.exit(1)
                time.sleep(.005)
            update(root, sessionUpdate="subagent_update", sessionId=child, title="Worker")
            tool(root, "tool_call", "Root initial")
            tool(child, "tool_call", "Child initial")
        elif method == "session/close":
            closing = request_id
            tool(root, "tool_call_update", "Root before close receipt")
            tool(child, "tool_call_update", "Child before close receipt")
            send({"id": "reverse", "method": "fs/read_text_file", "params": {
                "sessionId": root, "path": str(Path.cwd() / "fixture.txt")
            }})
        elif method is None and request_id == "reverse" and closing is not None:
            Path("reverse.txt").write_text(str(message.get("error", {}).get("code")), encoding="utf-8")
            send({"id": closing, "result": {}})
            tool(root, "tool_call_update", "Root after close receipt")
            tool(child, "tool_call_update", "Child after close receipt")
    """#
}

@MainActor
private final class LifecycleRuntime: AgentRuntime {
    nonisolated let instanceID = UUID()
    nonisolated let events: AsyncStream<RuntimeEnvelope>
    nonisolated var reportsStopSettlement: Bool { true }
    nonisolated var finishesEventStreamOnClose: Bool { true }
    private let channel = RuntimeEventChannel()
    var stopEvent: AgentEvent? = .settled(aborted: true)
    var stopError: RuntimeFailure?
    var waitBeforeCloseFailure: (() async -> Void)?

    init() { events = channel.stream() }

    func connect() async throws -> RuntimeSession {
        .init(id: "fixture", model: "fixture", thinking: nil, capabilities: [.streaming, .tools, .interruption])
    }

    func send(_ prompt: UserPrompt) async throws -> PromptDisposition { .started }

    func stop() async throws {
        if let stopEvent { emit(stopEvent) }
        if let stopError { throw stopError }
    }

    func close(force: Bool) async throws {
        if let waitBeforeCloseFailure {
            emit(.disconnected(cleanupConfirmed: true))
            await waitBeforeCloseFailure()
            throw RuntimeFailure(.supervision, "Fixture close reported an unconfirmed status")
        }
        emit(.backgroundOutput([.tool(.init(id: "local-tool", name: "Fixture", output: "Final output", state: .completed))]))
        channel.finish()
    }

    func emit(_ event: AgentEvent) { channel.send(.init(instanceID: instanceID, event: event)) }
}
