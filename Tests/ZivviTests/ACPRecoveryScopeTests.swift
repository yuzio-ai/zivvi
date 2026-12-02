import AgentRuntimeCore
import Foundation
import XCTest
@testable import ACPRuntimeAdapter

final class ACPRecoveryScopeTests: XCTestCase {
    func testFailedRecoveryAcceptsOnlyThePendingAuthenticationForm() async throws {
        for method in ["session/load", "session/resume"] {
            for shared in [false, true] {
                let fixture = try RecoveryScopeFixture(method: method, requiresAuthentication: true)
                defer { fixture.remove() }
                let sink = RuntimeEventChannel()
                let host = try fixture.makeHost(shared: shared)
                defer { try? host?.shutdown(force: true) }
                let bridge = try fixture.makeBridge(host: host, sink: sink)
                defer { try? bridge.close(force: !shared, notify: false) }

                XCTAssertThrowsError(try bridge.openSession()) {
                    XCTAssertEqual(($0 as? RuntimeFailure)?.kind, .authentication)
                }
                let responder = Task {
                    var forms: [String] = []
                    for await envelope in sink.stream() {
                        let events: [AgentEvent]
                        if case .batch(let batch) = envelope.event { events = batch }
                        else { events = [envelope.event] }
                        for case .interaction(let form) in events {
                            forms.append(form.message)
                            try bridge.respond(form, .value(#"{"confirm":true}"#))
                        }
                    }
                    return forms
                }
                defer { sink.finish(); responder.cancel() }
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await bridge.authenticateAgent(methodID: "fixture") }
                    group.addTask {
                        try await Task.sleep(for: .seconds(5))
                        throw RecoveryScopeFixture.Timeout.waitingForReply
                    }
                    _ = try await group.next()
                    group.cancelAll()
                }
                XCTAssertEqual(try bridge.openSession().id, "parent")
                sink.finish()
                let forms = try await responder.value
                XCTAssertEqual(forms, ["Confirm fixture login"], "\(method), shared=\(shared)")
                let replies = try await fixture.replies(auth: true)
                XCTAssertEqual(replies, [
                    "session-form": "-32002",
                    "empty-session-form": "-32002",
                    "other-form": "-32002",
                    "login-form": "accepted",
                ], "\(method), shared=\(shared)")
            }
        }
    }

    func testLiveChildrenInheritDirectoriesWhileRecoveredChildrenRemainUnconfirmed() async throws {
        for method in ["session/load", "session/resume"] {
            for shared in [false, true] {
                let fixture = try RecoveryScopeFixture(method: method, requiresAuthentication: false)
                defer { fixture.remove() }
                let sink = RuntimeEventChannel()
                let host = try fixture.makeHost(shared: shared)
                defer { try? host?.shutdown(force: true) }
                let bridge = try fixture.makeBridge(host: host, sink: sink)
                defer { try? bridge.close(force: !shared, notify: false) }
                XCTAssertEqual(try bridge.openSession().id, "parent")
                _ = try bridge.send(.init(text: "Check fixture directories"))
                let replies = try await fixture.replies(auth: false)
                XCTAssertEqual(replies, [
                    "recovered": "-32001",
                    "live": "Workspace note",
                    "live-extra": "Additional note",
                ], "\(method), shared=\(shared)")
            }
        }
    }
}

private struct RecoveryScopeFixture {
    enum Timeout: Error { case waitingForReply }

    let root: URL
    let method: String
    let requiresAuthentication: Bool

    init(method: String, requiresAuthentication: Bool) throws {
        self.method = method
        self.requiresAuthentication = requiresAuthentication
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Zivvi-RecoveryScope-\(UUID())")
        do {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("work/narrow"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("additional"), withIntermediateDirectories: true)
            try "Workspace note".write(to: root.appendingPathComponent("work/note.txt"), atomically: true, encoding: .utf8)
            try "Additional note".write(to: root.appendingPathComponent("additional/note.txt"), atomically: true, encoding: .utf8)
            try Self.script.write(to: root.appendingPathComponent("agent.py"), atomically: true, encoding: .utf8)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private func configuration(expected: String?) -> ACPConfiguration {
        var configuration = ACPConfiguration(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-u", root.appendingPathComponent("agent.py").path, method, requiresAuthentication ? "auth" : "read", root.path],
            workspace: root.appendingPathComponent("work"), runtimeID: "acp:recovery-scope", expectedSessionID: expected
        )
        configuration.clientPermissions = [.readFiles]
        configuration.sessionSetup = .init(additionalDirectories: [root.appendingPathComponent("additional").path])
        return configuration
    }

    func makeHost(shared: Bool) throws -> ACPSharedHost? {
        guard shared else { return nil }
        let host = try ACPSharedHost(configuration: configuration(expected: nil),
                                     receipts: root.appendingPathComponent("supervision"), terminalAuthentication: false,
                                     onChange: { _ in })
        host.start()
        return host
    }

    func makeBridge(host: ACPSharedHost?, sink: RuntimeEventChannel) throws -> ACPConnection {
        if let host {
            return try ACPConnection(configuration: configuration(expected: "parent"), instanceID: UUID(),
                                     sink: sink, host: host, deferDisconnectEvents: true)
        }
        return try ACPConnection(configuration: configuration(expected: "parent"), instanceID: UUID(),
                                 sink: sink, deferDisconnectEvents: true)
    }

    func replies(auth: Bool) async throws -> [String: String] {
        let result = root.appendingPathComponent(auth ? "auth.json" : "reads.json")
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: result.path) {
            guard ContinuousClock.now < deadline else { throw Timeout.waitingForReply }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: result))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    private static let script = #"""
    import json
    import pathlib
    import sys

    recovery, mode, root = sys.argv[1:]
    root = pathlib.Path(root)
    authenticated = mode != "auth"
    auth_request = None
    prompt_request = None
    auth_replies = {}
    read_replies = {}

    def send(frame):
        print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)

    def result(id, data):
        send({"id": id, "result": data})

    def error(id, code, message):
        send({"id": id, "error": {"code": code, "message": message}})

    def child(id, **directory):
        send({"method": "session/update", "params": {"sessionId": "parent", "update": {
            "sessionUpdate": "subagent_update", "sessionId": id, "state": {"state": "running"}, **directory
        }}})

    def read(id, session, path):
        send({"id": id, "method": "fs/read_text_file", "params": {"sessionId": session, "path": str(path)}})

    def form(id, message, **scope):
        send({"id": id, "method": "elicitation/create", "params": {
            **scope, "mode": "form", "message": message,
            "requestedSchema": {"type": "object", "properties": {"confirm": {"type": "boolean"}}, "required": ["confirm"]}
        }})

    def record(name, value):
        temp = root / (name + ".tmp")
        temp.write_text(json.dumps(value), encoding="utf-8")
        temp.replace(root / name)

    for line in sys.stdin:
        incoming = json.loads(line)
        method = incoming.get("method")
        id = incoming.get("id")
        if method == "initialize":
            result(id, {"protocolVersion": 1,
                        "authMethods": [{"id": "fixture", "type": "agent", "name": "Fixture"}],
                        "agentCapabilities": {"loadSession": recovery == "session/load",
                            "sessionCapabilities": {"resume": {}, "close": {}, "additionalDirectories": {}}}})
        elif method == recovery:
            if not authenticated:
                error(id, -32000, "Fixture login required")
            else:
                if mode == "read":
                    child("previously-known")
                result(id, {})
        elif method == "authenticate":
            auth_request = id
            form("session-form", "Rejected session form", sessionId="parent")
            form("empty-session-form", "Rejected explicit empty session", sessionId="")
            form("other-form", "Rejected unrelated form", requestId="unrelated")
            form("login-form", "Confirm fixture login", sessionId=None, requestId=id)
        elif method == "session/prompt":
            prompt_request = id
            child("previously-known")
            child("new-child", additionalDirectories=[])
            child("extra-child", cwd=str(root / "work/narrow"))
            read("recovered", "previously-known", root / "work/note.txt")
            read("live", "new-child", root / "work/note.txt")
            read("live-extra", "extra-child", root / "additional/note.txt")
        elif method == "session/close":
            result(id, {})
        elif method is None and auth_request is not None and id in {"session-form", "empty-session-form", "other-form", "login-form"}:
            reply = incoming.get("result")
            auth_replies[id] = ("accepted" if reply == {"action": "accept", "content": {"confirm": True}}
                                else str(incoming.get("error", {}).get("code")))
            if len(auth_replies) == 4:
                record("auth.json", auth_replies)
                if auth_replies["login-form"] == "accepted":
                    authenticated = True
                    result(auth_request, {})
                else:
                    error(auth_request, -32000, "Fixture login rejected")
                auth_request = None
        elif method is None and prompt_request is not None and id in {"recovered", "live", "live-extra"}:
            read_replies[id] = incoming.get("result", {}).get("content", str(incoming.get("error", {}).get("code")))
            if len(read_replies) == 3:
                record("reads.json", read_replies)
                result(prompt_request, {"stopReason": "end_turn"})
                prompt_request = None
    """#
}
