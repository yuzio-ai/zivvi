import AgentRuntimeCore
import Foundation
import XCTest
@testable import ACPRuntimeAdapter

final class ACPReceiptValidationTests: XCTestCase {
    func testMalformedRecoveryReceiptsDiscardUpdatesAndCloseSharedBinding() async throws {
        for method in ["session/load", "session/resume"] {
            for shared in [false, true] {
                let fixture = try ReceiptFixture(method: method, result: method == "session/load" ? "null" : "[]")
                defer { fixture.remove() }
                let configuration = fixture.configuration(expectedSessionID: "prior")
                let sink = RuntimeEventChannel()
                let host = if shared {
                    try ACPSharedHost(configuration: fixture.configuration(),
                                      receipts: fixture.root.appendingPathComponent("receipts"),
                                      terminalAuthentication: false, onChange: { _ in })
                } else { nil as ACPSharedHost? }
                defer { try? host?.shutdown(force: true) }
                let bridge = if let host {
                    try ACPConnection(configuration: configuration, instanceID: UUID(), sink: sink,
                                      host: host, deferDisconnectEvents: true)
                } else {
                    try ACPConnection(configuration: configuration, instanceID: UUID(), sink: sink,
                                      deferDisconnectEvents: true)
                }
                defer { try? bridge.close(force: shared ? false : true, notify: false) }
                XCTAssertThrowsError(try bridge.openSession(), "\(method), shared=\(shared)") { error in
                    XCTAssertEqual((error as? RuntimeFailure)?.kind, .protocolError)
                }
                XCTAssertNil(bridge.takeLoadedHistory())

                try bridge.close(force: false, notify: false)
                if shared {
                    XCTAssertTrue(try fixture.methods().contains("session/close"))
                    XCTAssertTrue(host?.isEmpty == true)
                }
                let events = await drain(sink)
                XCTAssertFalse(events.contains { event in
                    switch event {
                    case .historyReplayed, .backgroundOutput, .textDelta, .liveNotice: true
                    default: false
                    }
                }, "\(method), shared=\(shared)")
            }
        }
    }

    func testObjectRecoveryReceiptPublishesStagedUpdates() async throws {
        for method in ["session/load", "session/resume"] {
            let fixture = try ReceiptFixture(method: method, result: #"{"future_member": true}"#)
            defer { fixture.remove() }
            let sink = RuntimeEventChannel()
            let bridge = try ACPConnection(configuration: fixture.configuration(expectedSessionID: "prior"),
                                           instanceID: UUID(), sink: sink, deferDisconnectEvents: true,
                                           startPump: false)
            defer { try? bridge.close(force: true, notify: false) }
            XCTAssertEqual(try bridge.openSession().id, "prior")
            if method == "session/load" {
                XCTAssertEqual(bridge.takeLoadedHistory()?.map(\.text), ["pending"])
            } else {
                let events = await drain(sink)
                let titles = events.compactMap { event -> String? in
                    if case .liveNotice(let notice) = event { return notice.title }
                    return nil
                }
                XCTAssertEqual(Array(titles.prefix(2)), ["pending", "Worker · early child"])
            }
        }
    }

    func testResumeNoticeOverflowRetainsAnOrderedPrefixAndAcceptsTheReceipt() async throws {
        for valid in [true, false] {
            let fixture = try ReceiptFixture(method: "session/resume", result: valid ? "{}" : "[]", noticeCount: 129)
            defer { fixture.remove() }
            let sink = RuntimeEventChannel()
            let collected = Task { await Self.collect(sink) }
            defer { sink.finish() }
            let bridge = try ACPConnection(configuration: fixture.configuration(expectedSessionID: "prior"),
                                           instanceID: UUID(), sink: sink, deferDisconnectEvents: true)
            defer { try? bridge.close(force: true, notify: false) }
            if valid {
                XCTAssertEqual(try bridge.openSession().id, "prior")
            } else {
                XCTAssertThrowsError(try bridge.openSession()) { error in
                    XCTAssertEqual((error as? RuntimeFailure)?.kind, .protocolError)
                }
            }

            sink.finish()
            let events = await collected.value
            let childTitles = events.compactMap { event -> String? in
                guard case .liveNotice(let notice) = event, notice.title.hasPrefix("Worker · ") else { return nil }
                return notice.title
            }
            let recoveryNotices = events.filter { event in
                if case .notice = event { return true }
                return false
            }
            let recoveryWarnings = events.compactMap { event -> String? in
                guard case .liveNotice(let notice) = event, notice.severity == "warning" else { return nil }
                return notice.title
            }
            XCTAssertEqual(childTitles, valid ? (1...128).map { "Worker · \($0)" } : [])
            XCTAssertEqual(recoveryNotices.count, valid ? 1 : 0)
            XCTAssertEqual(recoveryWarnings.count, valid ? 1 : 0)
            if !valid {
                XCTAssertFalse(events.contains { event in
                    if case .subagentUpdated = event { return true }
                    return false
                })
            }
        }
    }

    func testOnlyCurrentResumeDirectoriesAuthorizeReadsBeforeTheReceipt() throws {
        for method in ["session/resume", "session/load"] {
            let fixture = try ReceiptFixture(method: method, result: "{}", probeDirectories: true)
            defer { fixture.remove() }
            let workspace = fixture.root.appendingPathComponent("work")
            let child = workspace.appendingPathComponent("child")
            let outside = fixture.root.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try "allowed".write(to: child.appendingPathComponent("read.txt"), atomically: true, encoding: .utf8)
            try "peer".write(to: workspace.appendingPathComponent("peer.txt"), atomically: true, encoding: .utf8)
            try "outside".write(to: outside.appendingPathComponent("read.txt"), atomically: true, encoding: .utf8)
            var configuration = fixture.configuration(expectedSessionID: "prior")
            configuration.workspace = workspace
            configuration.clientPermissions = [.readFiles]
            let bridge = try ACPConnection(configuration: configuration, instanceID: UUID(),
                                           sink: RuntimeEventChannel(), deferDisconnectEvents: true)
            defer { try? bridge.close(force: true, notify: false) }

            XCTAssertEqual(try bridge.openSession().id, "prior")
            let replies = try fixture.methods().filter { $0.hasPrefix("probe:") }
            XCTAssertEqual(Set(replies), [
                "probe:unconfirmed:-32001",
                method == "session/resume" ? "probe:allowed:allowed" : "probe:allowed:-32001",
                "probe:peer:-32001",
                "probe:outside:-32001",
            ], method)
            XCTAssertEqual(replies.count, 4)
        }
    }

    func testAuthenticationAndLogoutRequireObjectsAndAllowExtensions() async throws {
        for (result, valid) in [("false", false), ("null", false), ("[]", false),
                                (#"{"future_member": 1}"#, true)] {
            let fixture = try ReceiptFixture(method: "authenticate", result: result)
            defer { fixture.remove() }
            let control = try await ACPAgentConnection.open(fixture.configuration())
            addTeardownBlock { try? await control.close() }
            let operations: [() async throws -> Void] = [
                { try await control.authenticate(methodID: "fixture") },
                { try await control.logout() }
            ]
            for operation in operations {
                do {
                    try await operation()
                    XCTAssertTrue(valid, "Expected a malformed receipt to fail")
                } catch let failure as RuntimeFailure {
                    XCTAssertFalse(valid)
                    XCTAssertEqual(failure.kind, .protocolError)
                }
            }
            try await control.close()
            XCTAssertEqual(try fixture.methods(), ["initialize", "authenticate", "logout"])
        }
    }

    private func drain(_ sink: RuntimeEventChannel) async -> [AgentEvent] {
        sink.finish()
        return await Self.collect(sink)
    }

    private static func collect(_ sink: RuntimeEventChannel) async -> [AgentEvent] {
        var events: [AgentEvent] = []
        for await envelope in sink.stream() {
            if case .batch(let batch) = envelope.event { events.append(contentsOf: batch) }
            else { events.append(envelope.event) }
        }
        return events
    }
}

private struct ReceiptFixture {
    let root: URL
    let method: String
    let result: String
    let noticeCount: Int
    let probeDirectories: Bool

    init(method: String, result: String, noticeCount: Int = 0, probeDirectories: Bool = false) throws {
        self.method = method
        self.result = result
        self.noticeCount = noticeCount
        self.probeDirectories = probeDirectories
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Zivvi-ReceiptFixture-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        do {
            try Self.script.write(to: root.appendingPathComponent("agent.py"), atomically: true, encoding: .utf8)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func configuration(expectedSessionID: String? = nil) -> ACPConfiguration {
        ACPConfiguration(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                         arguments: ["-u", root.appendingPathComponent("agent.py").path,
                                     method, result, root.appendingPathComponent("methods.txt").path,
                                     String(noticeCount), probeDirectories ? "true" : "false"],
                         workspace: root, runtimeID: "acp:receipt-fixture", expectedSessionID: expectedSessionID)
    }

    func methods() throws -> [String] {
        try String(contentsOf: root.appendingPathComponent("methods.txt"), encoding: .utf8)
            .split(whereSeparator: \.isNewline).map(String.init)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    private static let script = """
    import json
    import os
    import sys

    recovery, value, methods, notice_count, probe_directories = sys.argv[1:]
    result = json.loads(value)
    notice_count = int(notice_count)
    probe_directories = probe_directories == "true"

    def notification(session, **update):
        return {"jsonrpc": "2.0", "method": "session/update",
                "params": {"sessionId": session, "update": update}}

    def send(*frames):
        print("\\n".join(json.dumps(frame) for frame in frames), flush=True)

    def read_probe(id, child, path):
        return {"jsonrpc": "2.0", "id": id, "method": "fs/read_text_file",
                "params": {"sessionId": child, "path": path}}

    pending = None
    directory_replies = set()
    for line in sys.stdin:
        request = json.loads(line)
        if "method" not in request:
            if pending is not None and request.get("id") in ("unconfirmed", "allowed", "peer", "outside"):
                id = request["id"]
                payload = request.get("result", {}).get("content", request.get("error", {}).get("code"))
                with open(methods, "a", encoding="utf-8") as log:
                    print(f"probe:{id}:{payload}", file=log)
                directory_replies.add(id)
                if id == "unconfirmed":
                    send(
                        notification(session, sessionUpdate="subagent_update", sessionId=child_id,
                                     cwd=child_cwd, additionalDirectories=[outside_cwd]),
                        read_probe("allowed", child_id, child_cwd + "/read.txt"),
                        read_probe("peer", child_id, cwd + "/peer.txt"),
                        read_probe("outside", child_id, outside_cwd + "/read.txt"),
                    )
                if len(directory_replies) == 4:
                    send(pending)
                    pending = None
            continue
        if "id" not in request:
            continue
        method = request["method"]
        with open(methods, "a", encoding="utf-8") as log:
            print(method, file=log)
        response = {"jsonrpc": "2.0", "id": request["id"], "result": {}}
        if method == "initialize":
            response["result"] = {
                "protocolVersion": 1, "authMethods": [{"id": "fixture", "name": "Fixture", "type": "agent"}],
                "agentCapabilities": {
                    "loadSession": recovery == "session/load",
                    "sessionCapabilities": {"resume": {}, "close": {}},
                    "auth": {"logout": {}}
                }
            }
        elif method in ("session/load", "session/resume"):
            session = request["params"]["sessionId"]
            response["result"] = result
            if probe_directories:
                cwd = request["params"]["cwd"]
                child_id = session + "/child"
                child_cwd = cwd + "/child"
                outside_cwd = os.path.join(os.path.dirname(cwd), "outside")
                pending = response
                send(
                    notification(session, sessionUpdate="subagent_update", sessionId=child_id, title="Worker"),
                    read_probe("unconfirmed", child_id, child_cwd + "/read.txt"),
                )
                continue
            initial = notification(session, sessionUpdate="agent_message_chunk",
                                   content={"type": "text", "text": "pending"}) if method == "session/load" else (
                                   notification(session, sessionUpdate="notice", severity="info", title="pending"))
            early = [initial]
            if method == "session/resume":
                child_id = session + "/child"
                early.append(notification(session, sessionUpdate="subagent_update", sessionId=child_id, title="Worker"))
                if notice_count:
                    early = early[1:] + [
                        notification(child_id, sessionUpdate="notice", severity="info", title=str(number))
                        for number in range(1, notice_count + 1)
                    ]
                else:
                    early.append(notification(child_id, sessionUpdate="notice", severity="info", title="early child"))
            send(*early, response, notification(session, sessionUpdate="notice", severity="info", title="after receipt"))
            continue
        elif method in ("authenticate", "logout"):
            response["result"] = result
        send(response)
    """
}
