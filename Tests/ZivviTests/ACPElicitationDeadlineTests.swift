import AgentRuntimeCore
import Foundation
import XCTest
@testable import ACPRuntimeAdapter

final class ACPElicitationDeadlineTests: XCTestCase {
    func testListAndLogoutWaitForTheirFormsBeyondOrdinaryDeadline() async throws {
        for method in ["session/list", "logout"] {
            for shared in [false, true] {
                let fixture = try ElicitationDeadlineFixture(method: method)
                defer { fixture.remove() }
                let pool = shared ? ACPConnectionPool() : nil
                let config = fixture.configuration()
                if let pool { await pool.configure([config], receipts: fixture.receipts, sequence: 1) }
                let control = ACPAgentConnection(configuration: config, pool: pool, controlTimeout: 0.4, elicitationTimeout: 1.8)
                try await control.connect()
                do {
                    let hostID = await control.sharedConnectionID
                    XCTAssertEqual(hostID != nil, shared)
                    let responder = Task {
                        var admitted: [RuntimeInteraction] = []
                        for await envelope in control.events {
                            for item in Self.interactions(envelope.event) {
                                admitted.append(item)
                                if method == "logout" {
                                    // The Agent replies only after the input budget has ended.
                                    try await Task.sleep(for: .seconds(max(0, item.expiresAt.timeIntervalSinceNow - 0.28)))
                                } else if admitted.count == 1 {
                                    try await Task.sleep(for: .milliseconds(550))
                                }
                                try await control.respond(to: item, with: .value(#"{"confirm":true}"#))
                            }
                        }
                        return admitted
                    }
                    defer { responder.cancel() }
                    if method == "session/list" {
                        let page = try await control.list(cursor: nil)
                        XCTAssertEqual(page.sessions.map(\.id), ["parent"])
                    } else {
                        try await control.logout()
                    }
                    try await control.close()
                    let forms = try await responder.value
                    XCTAssertEqual(forms.count, method == "session/list" ? 2 : 1)
                    XCTAssertTrue(forms.allSatisfy { $0.expiresAt == forms.first?.expiresAt })
                    _ = await pool?.shutdown(force: true)
                } catch {
                    try? await control.close()
                    _ = await pool?.shutdown(force: true)
                    throw error
                }
            }
        }
    }

    func testNewLoadAndResumeWaitForTheirFormsBeyondOrdinaryDeadline() async throws {
        for method in ["session/new", "session/load", "session/resume"] {
            for shared in [false, true] {
                let fixture = try ElicitationDeadlineFixture(method: method)
                defer { fixture.remove() }
                let sink = RuntimeEventChannel()
                let host = try fixture.makeHost(shared: shared)
                defer { try? host?.shutdown(force: true) }
                let bridge = try fixture.makeEndpoint(host: host, sink: sink)
                defer { try? bridge.close(force: !shared, notify: false) }
                let responder = Task {
                    for await envelope in sink.stream() {
                        for item in Self.interactions(envelope.event) {
                            try await Task.sleep(for: .milliseconds(450))
                            try bridge.respond(item, .value(#"{"confirm":true}"#))
                        }
                    }
                }
                defer { sink.finish(); responder.cancel() }
                let session = try await Task.detached { try bridge.openSession() }.value
                XCTAssertEqual(session.id, "parent", "\(method), shared=\(shared)")
                sink.finish()
                try await responder.value
            }
        }
    }

    func testControlWithoutElicitationStillTimesOutAtOrdinaryDeadline() async throws {
        let fixture = try ElicitationDeadlineFixture(method: "silent")
        defer { fixture.remove() }
        let control = ACPAgentConnection(configuration: fixture.configuration(), controlTimeout: 0.12, elicitationTimeout: 30)
        try await control.connect()
        let start = ContinuousClock.now
        do {
            _ = try await control.list(cursor: nil)
            XCTFail("Expected an ordinary request timeout")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Deadline exceeded"))
            XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        }
        try await control.close()
    }

    func testModelProbeOmitsBothModesAndRejectsBothRequests() async throws {
        let fixture = try ElicitationDeadlineFixture(method: "probe")
        defer { fixture.remove() }
        let config = fixture.configuration()
        let options = try await withThrowingTaskGroup(of: RuntimeConfigurationOptions.self) { group in
            group.addTask { try await ACPRuntime.inspectModels(config) }
            group.addTask {
                try await Task.sleep(for: .seconds(4))
                throw CancellationError()
            }
            defer { group.cancelAll() }
            let next = try await group.next()
            return try XCTUnwrap(next)
        }
        XCTAssertEqual(options.models.map(\.modelID), ["fixture-model"])
        let result = try JSONDecoder().decode(ProbeReceipt.self, from: Data(contentsOf: fixture.probeReply))
        XCTAssertFalse(result.advertised)
        XCTAssertEqual(result.codes, ["first": -32602, "second": -32602])
    }

    private struct ProbeReceipt: Decodable {
        let advertised: Bool
        let codes: [String: Int]
    }

    private static func interactions(_ event: AgentEvent) -> [RuntimeInteraction] {
        switch event {
        case .interaction(let interaction): [interaction]
        case .batch(let batch): batch.flatMap(interactions)
        default: []
        }
    }
}

private struct ElicitationDeadlineFixture {
    let root: URL
    let method: String
    var receipts: URL { root.appendingPathComponent("supervision") }
    var probeReply: URL { root.appendingPathComponent("probe.json") }

    init(method: String) throws {
        self.method = method
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Zivvi-ElicitationDeadline-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            try Self.script.write(to: root.appendingPathComponent("agent.py"), atomically: true, encoding: .utf8)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func configuration(expectedSessionID: String? = nil) -> ACPConfiguration {
        ACPConfiguration(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-u", root.appendingPathComponent("agent.py").path, method, probeReply.path],
            workspace: root, runtimeID: "acp:elicitation-deadline", expectedSessionID: expectedSessionID
        )
    }

    func makeHost(shared: Bool) throws -> ACPSharedHost? {
        guard shared else { return nil }
        let host = try ACPSharedHost(configuration: configuration(), receipts: receipts,
                                     terminalAuthentication: false, onChange: { _ in })
        host.start()
        return host
    }

    func makeEndpoint(host: ACPSharedHost?, sink: RuntimeEventChannel) throws -> ACPConnection {
        let config = configuration(expectedSessionID: method == "session/new" ? nil : "parent")
        if let host {
            return try ACPConnection(configuration: config, instanceID: UUID(), sink: sink, host: host,
                                     deferDisconnectEvents: true, sessionSetupTimeout: 0.3, elicitationTimeout: 1.8)
        }
        return try ACPConnection(configuration: config, instanceID: UUID(), sink: sink,
                                 sessionSetupTimeout: 0.3, elicitationTimeout: 1.8)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    private static let script = #"""
    import json
    import pathlib
    import sys
    import time

    target, probe_receipt = sys.argv[1:]
    advertised = False
    parent = None
    replies = {}
    cwd = None

    def send(**frame):
        print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)

    def form(request_id):
        send(id=request_id, method="elicitation/create", params={
            "requestId": parent, "message": "Confirm fixture input", "mode": "form",
            "requestedSchema": {"type": "object", "properties": {"confirm": {"type": "boolean"}}}
        })

    def complete():
        if target == "session/list":
            send(id=parent, result={"sessions": [{"sessionId": "parent", "cwd": cwd}]})
        elif target in ("session/new", "probe"):
            send(id=parent, result={"sessionId": "parent", "configOptions": [{
                "id": "model", "name": "Model", "category": "model", "type": "select",
                "currentValue": "fixture-model", "options": [{"value": "fixture-model", "name": "Fixture model"}]
            }]})
        else:
            send(id=parent, result={})

    for line in sys.stdin:
        frame = json.loads(line)
        method = frame.get("method")
        request_id = frame.get("id")
        if method == "initialize":
            advertised = "elicitation" in frame["params"]["clientCapabilities"]
            send(id=request_id, result={"protocolVersion": 1, "agentCapabilities": {
                "loadSession": target == "session/load", "auth": {"logout": {}},
                "sessionCapabilities": {"resume": {}, "close": {}, "list": {}}
            }})
        elif (method and method == target) or (target == "probe" and method == "session/new"):
            parent = request_id
            cwd = frame.get("params", {}).get("cwd")
            form("first")
            if target == "probe":
                send(id="second", method="elicitation/create", params={
                    "requestId": parent, "message": "Open fixture URL", "mode": "url",
                    "elicitationId": "fixture-url", "url": "https://example.test/"
                })
        elif method == "session/close":
            send(id=request_id, result={})
        elif request_id in ("first", "second"):
            if target == "probe":
                replies[request_id] = frame.get("error", {}).get("code")
                if len(replies) == 2:
                    pathlib.Path(probe_receipt).write_text(json.dumps({"advertised": advertised, "codes": replies}))
                    complete()
            elif frame.get("result", {}).get("content") == {"confirm": True}:
                if target == "session/list" and request_id == "first":
                    form("second")
                else:
                    if target == "logout":
                        time.sleep(0.44)
                    complete()
    """#
}
