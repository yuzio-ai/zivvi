import ACP
import AgentRuntimeCore
import Foundation
import XCTest
@testable import ACPRuntimeAdapter

final class ACPRequestScopedURLTests: XCTestCase {
    func testSharedControlDetachAndRevocationReleaseOnlyOwnedURLReservations() async throws {
        for revoke in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACP-Request-URL-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let agent = directory.appendingPathComponent("agent.py")
            try Self.agent.write(to: agent, atomically: true, encoding: .utf8)
            let config = ACPConfiguration(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                          arguments: ["-u", agent.path], workspace: directory, runtimeID: "acp:url-fixture")
            let host = try ACPSharedHost(configuration: config, receipts: directory.appendingPathComponent("receipts"),
                                         terminalAuthentication: false, onChange: { _ in })
            defer { try? host.shutdown(force: true) }

            func attach(isControl: Bool = true) throws -> ACPConnection {
                try ACPConnection(configuration: config, instanceID: UUID(), sink: RuntimeEventChannel(),
                                  host: host, deferDisconnectEvents: true, isControl: isControl)
            }

            let first = try attach()
            let other = try attach()
            let session = try attach(isControl: false)
            _ = try session.openSession()
            try await acceptURL("reusable", on: first, host: host)
            try await acceptURL("queued-old", on: first, host: host)
            try await acceptURL("other-owner", on: other, host: host)
            try await acceptURL("session-url", on: session, host: host, session: true)

            // The reader has matched this completion, but the host has not dispatched it yet.
            _ = try session.controlRequest("_test/complete", params: ["ids": ["queued-old"]], timeout: 2)
            if revoke {
                host.revokeControls()
                host.resumeControls()
            } else {
                try first.close(force: false, notify: false)
            }
            _ = try session.controlRequest("_test/complete", params: ["ids": ["reusable"]], timeout: 2)

            let replacement = try attach()
            try await acceptURL("reusable", on: replacement, host: host)
            try await acceptURL("queued-old", on: replacement, host: host)
            let staleCount = await completionCount(on: first.sink)
            let prematureCount = await completionCount(on: replacement.sink)
            XCTAssertEqual(staleCount, 0)
            XCTAssertEqual(prematureCount, 0)

            _ = try session.controlRequest("_test/complete", params: [
                "ids": ["reusable", "queued-old", "other-owner", "session-url"]
            ], timeout: 2)
            host.drainInbound {}
            let replacementCount = await completionCount(on: replacement.sink)
            let otherCount = await completionCount(on: other.sink)
            let sessionCount = await completionCount(on: session.sink)
            XCTAssertEqual(replacementCount, 2)
            XCTAssertEqual(otherCount, revoke ? 0 : 1)
            XCTAssertEqual(sessionCount, 1)
        }
    }

    private func acceptURL(_ name: String, on endpoint: ACPConnection,
                           host: ACPSharedHost, session: Bool = false) async throws {
        let order = try endpoint.sendLinkedRequest(.init(method: "_test/url", params: ["name": name, "session": session]))
        defer { endpoint.finishLinkedRequest(order) }
        var request: RuntimeInteraction?
        let deadline = ContinuousClock.now + .seconds(2)
        while request == nil, .now < deadline {
            host.drainInbound {}
            for event in await availableEvents(from: endpoint.sink) {
                if case .interaction(let item) = event { request = item }
                if case .notice = event { XCTFail("Completion for \(name) arrived before consent") }
            }
            if request == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let interaction = try XCTUnwrap(request, name)
        XCTAssertEqual(interaction.message, name)
        try endpoint.respond(interaction, .confirmed(true))
        let response = try await endpoint.client.rpc.awaitResponse(id: order, timeout: 2)
        XCTAssertNil(response.error)
    }

    private func completionCount(on sink: RuntimeEventChannel) async -> Int {
        await availableEvents(from: sink).count { if case .notice = $0 { return true }; return false }
    }

    private func availableEvents(from sink: RuntimeEventChannel) async -> [AgentEvent] {
        var events: [AgentEvent] = []
        var stream = sink.stream().makeAsyncIterator()
        while sink.bufferedCount > 0, let envelope = await stream.next() {
            if case .batch(let batch) = envelope.event { events.append(contentsOf: batch) }
            else { events.append(envelope.event) }
        }
        return events
    }

    private static let agent = #"""
    import json
    import sys

    pending = {}
    serial = 0

    def send(frame):
        print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)

    def result(id, value):
        send({"id": id, "result": value})

    for line in sys.stdin:
        frame = json.loads(line)
        id = frame.get("id")
        method = frame.get("method")
        params = frame.get("params", {})
        if method == "initialize":
            result(id, {"protocolVersion": 1, "agentCapabilities": {"sessionCapabilities": {"close": {}}}})
        elif method == "session/new":
            result(id, {"sessionId": "session"})
        elif method == "session/close":
            result(id, {})
        elif method == "_test/url":
            serial += 1
            child = "url-" + str(serial)
            pending[child] = id
            scope = {"sessionId": "session"} if params["session"] else {"requestId": id}
            send({"id": child, "method": "elicitation/create", "params": {
                **scope, "mode": "url", "message": params["name"],
                "url": "https://example.test/fixture", "elicitationId": params["name"]
            }})
        elif method is None and id in pending:
            parent = pending.pop(id)
            if frame.get("result", {}).get("action") == "accept":
                result(parent, {})
            else:
                send({"id": parent, "error": {"code": -32602, "message": "URL was not accepted"}})
        elif method == "_test/complete":
            for external in params["ids"]:
                send({"method": "elicitation/complete", "params": {"elicitationId": external}})
            result(id, {})
    """#
}
