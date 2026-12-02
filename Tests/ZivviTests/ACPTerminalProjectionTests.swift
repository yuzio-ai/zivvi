import AgentRuntimeCore
import Foundation
import XCTest
@testable import ACPRuntimeAdapter

final class ACPTerminalProjectionTests: XCTestCase {
    @MainActor
    func testToolTerminalsStreamInEachScopeAndRetainReleasedOutput() async throws {
        for shared in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zivvi-acp-terminal-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let agent = directory.appendingPathComponent("agent.py")
            let command = directory.appendingPathComponent("terminal.py")
            let gate = directory.appendingPathComponent("continue")
            let finish = directory.appendingPathComponent("finish")
            try Self.agent.write(to: agent, atomically: true, encoding: .utf8)
            try Self.command.write(to: command, atomically: true, encoding: .utf8)
            var configuration = ACPConfiguration(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                                 arguments: ["-u", agent.path, command.path, gate.path, finish.path],
                                                 workspace: directory, runtimeID: "acp:terminal-projection")
            configuration.clientPermissions = [.terminals]
            let pool = ACPConnectionPool()
            if shared {
                await pool.configure([configuration], receipts: directory.appendingPathComponent("receipts"), sequence: 1)
            }
            let runtime = ACPRuntime(configuration: configuration, pool: shared ? pool : nil)
            addTeardownBlock {
                try? await runtime.close(force: true)
                _ = await pool.shutdown(force: true)
                try? FileManager.default.removeItem(at: directory)
            }
            let recorder = Recorder(runtime.events)
            defer { recorder.task?.cancel() }
            let connected = try await runtime.connect()
            XCTAssertEqual(connected.id, "root")
            let sharedImpact = await runtime.sharedConnectionImpact()
            XCTAssertEqual(sharedImpact != nil, shared)
            _ = try await runtime.send(.init(text: "Inspect synthetic terminal output"))
            let live = await recorder.waitUntil {
                $0.settled &&
                $0.root?.output.contains("root-one live") == true &&
                $0.root?.output.contains("root-two live") == true &&
                $0.child?.output.contains("child live") == true &&
                $0.churnCompleted
            }
            XCTAssertTrue(live, "Live terminal text must be delivered before releasing terminals")
            XCTAssertEqual(recorder.cached?.output, "replacement last\n\nold retained\n")
            XCTAssertEqual(recorder.root?.output.contains("child live"), false)
            XCTAssertEqual(recorder.child?.output.contains("root-one live"), false)
            XCTAssertTrue(recorder.settled)
            try Data().write(to: gate)
            let finalOutput = await recorder.waitUntil {
                $0.root?.output.contains("root-one final") == true &&
                $0.root?.output.contains("root-two final") == true &&
                $0.child?.output.contains("child final") == true
            }
            XCTAssertTrue(finalOutput, "Completed-tool churn must leave the existing live tracker attached")
            try Data().write(to: finish)
            let ended = await recorder.waitUntil { $0.root?.state == .completed && $0.child?.state == .completed }
            XCTAssertTrue(ended)
            XCTAssertEqual(recorder.root?.state, .completed)
            XCTAssertEqual(recorder.child?.state, .completed)
            XCTAssertTrue(recorder.root?.output.contains("Static text") == true)
            XCTAssertTrue(recorder.root?.output.contains("root-one final") == true)
            XCTAssertTrue(recorder.root?.output.contains("root-two final") == true)
            XCTAssertTrue(recorder.child?.output.contains("child final") == true)
            XCTAssertEqual(recorder.root?.truncated, true)
            XCTAssertLessThanOrEqual(recorder.root?.output.utf8.count ?? .max, 65_536)
            try await runtime.close(force: false)
            XCTAssertTrue(recorder.root?.output.contains("root-one final") == true)
            XCTAssertTrue(recorder.child?.output.contains("child final") == true)
        }
    }

    @MainActor
    private final class Recorder {
        var task: Task<Void, Never>?
        var root: RuntimeTool?
        var child: RuntimeTool?
        var cached: RuntimeTool?
        var churnCompleted = false
        var settled = false

        init(_ events: AsyncStream<RuntimeEnvelope>) {
            task = Task { [weak self] in
                for await envelope in events { self?.receive(envelope.event) }
            }
        }

        func receive(_ event: AgentEvent) {
            switch event {
            case .batch(let events), .backgroundOutput(let events): events.forEach(receive)
            case .tool(let value):
                switch value.id {
                case "root-tool": root = value
                case "cache-tool": cached = value
                case "pressure-34": churnCompleted = true
                default: break
                }
            case .subagentUpdated(let endpoint): child = endpoint.history.last(where: { $0.tool != nil })?.tool
            case .settled(aborted: false): settled = true
            default: break
            }
        }

        func waitUntil(_ predicate: (Recorder) -> Bool) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while ContinuousClock.now < deadline && !predicate(self) {
                try? await Task.sleep(for: .milliseconds(20))
            }
            return predicate(self)
        }
    }

    private static let command = #"""
    import pathlib, sys, time

    name, gate = sys.argv[1:]
    print(name + " live", flush=True)
    deadline = time.monotonic() + 15
    while not pathlib.Path(gate).exists() and time.monotonic() < deadline:
        time.sleep(.01)
    print(name + " final", flush=True)
    """#

    private static let agent = #"""
    import json, pathlib, sys, time

    terminal_script, gate, finish = sys.argv[1:]
    serial = 0

    def send(frame):
        print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)

    def reply(request, result):
        send({"id": request, "result": result})

    def client(method, session, **params):
        global serial
        serial += 1
        request = "reverse-" + str(serial)
        send({"id": request, "method": method, "params": {"sessionId": session, **params}})
        response = json.loads(sys.stdin.readline())
        assert response["id"] == request, response
        return response

    def update(session, kind, **fields):
        send({"method": "session/update", "params": {
            "sessionId": session, "update": {"sessionUpdate": kind, **fields}
        }})

    def create(session, title):
        return client("terminal/create", session, command="/usr/bin/python3",
            args=["-u", terminal_script, title, gate])["result"]["terminalId"]

    def item(terminal):
        return {"type": "terminal", "terminalId": terminal}

    def release(session, terminal):
        assert client("terminal/wait_for_exit", session, terminalId=terminal)["result"]["exitCode"] == 0
        assert client("terminal/release", session, terminalId=terminal)["result"] == {}
        assert client("terminal/output", session, terminalId=terminal)["error"]["code"] == -32002

    def released_output(text):
        terminal = client("terminal/create", "root", command="/bin/echo", args=[text])["result"]["terminalId"]
        release("root", terminal)
        return terminal

    for line in sys.stdin:
        request = json.loads(line)
        method = request.get("method")
        request_id = request.get("id")
        if method == "initialize":
            reply(request_id, {"protocolVersion": 1, "agentCapabilities": {"sessionCapabilities": {"close": {}}}})
        elif method == "session/new":
            reply(request_id, {"sessionId": "root"})
        elif method == "session/prompt":
            update("root", "subagent_update", sessionId="child", title="Terminal worker", state={"state": "running"})
            first = create("root", "root-one")
            second = create("root", "root-two")
            third = create("child", "child")
            assert client("terminal/output", "root", terminalId=third)["error"]["code"] == -32002
            contents = [{"type": "content", "content": {"type": "text", "text": "Static text " + "x" * 65536}}]
            update("root", "tool_call", toolCallId="root-tool", title="Root terminals", status="in_progress",
                content=contents + [item(first), item(third), item(second)])
            update("child", "tool_call", toolCallId="child-tool", title="Child terminal", status="in_progress",
                content=[item(first), item(third)])
            reply(request_id, {"stopReason": "end_turn"})
            old = released_output("old retained")
            update("root", "tool_call", toolCallId="cache-tool", title="Cached terminal", status="completed",
                content=[item(old)])
            for number in range(16):
                released_output("cache churn " + str(number))
            newest = released_output("replacement last")
            update("root", "tool_call_update", toolCallId="cache-tool", content=[item(newest), item(old)])
            for number in range(35):
                update("root", "tool_call", toolCallId="pressure-" + str(number), title="Finished terminal",
                    status="completed", content=[item(newest)])
            for session, terminal in [("root", first), ("root", second), ("child", third)]:
                release(session, terminal)
            deadline = time.monotonic() + 15
            while not pathlib.Path(finish).exists() and time.monotonic() < deadline:
                time.sleep(.01)
            update("root", "tool_call_update", toolCallId="root-tool", status="completed")
            update("child", "tool_call_update", toolCallId="child-tool", status="completed",
                content=[item(first), item(third)])
        elif method == "session/close":
            reply(request_id, {})
    """#
}
