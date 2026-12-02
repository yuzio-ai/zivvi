import AgentRuntimeCore
import Foundation
import XCTest
@testable import ACPRuntimeAdapter

final class ACPFinalInboundTests: XCTestCase {
    func testDedicatedDisconnectDrainsFinalUpdatesAfterProcessExit() async throws {
        try await verifyFinalUpdates(shared: false, startSharedPump: false)
    }

    func testSharedShutdownCompetingWithPumpDrainsFinalUpdates() async throws {
        try await verifyFinalUpdates(shared: true, startSharedPump: true)
    }

    func testSharedShutdownDrainsFinalUpdatesBeforeClearingRoutes() async throws {
        try await verifyFinalUpdates(shared: true, startSharedPump: false)
    }

    private func verifyFinalUpdates(shared: Bool, startSharedPump: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("zivvi-acp-final-inbound-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let script = directory.appendingPathComponent("fixture.py")
        try Data(Self.fixture.utf8).write(to: script)
        let configuration = ACPConfiguration(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                             arguments: ["-u", script.path], workspace: directory)
        let sink = RuntimeEventChannel(capacity: 2)
        let host = shared ? try ACPSharedHost(configuration: configuration,
                                             receipts: directory.appendingPathComponent("receipts"),
                                             terminalAuthentication: false, onChange: { _ in }) : nil
        let bridge: ACPConnection
        if let host {
            bridge = try ACPConnection(configuration: configuration, instanceID: UUID(), sink: sink,
                                       host: host, deferDisconnectEvents: false)
        } else {
            bridge = try ACPConnection(configuration: configuration, instanceID: UUID(), sink: sink,
                                       deferDisconnectEvents: false)
        }
        defer {
            sink.finish()
            if let host { try? host.shutdown(force: true) }
            else { try? bridge.close(force: true, notify: false) }
        }

        XCTAssertEqual(try bridge.openSession().id, "root")
        if startSharedPump { host?.start() }
        try Data().write(to: directory.appendingPathComponent("send-prefix"))
        if !shared || startSharedPump {
            // The third event has already entered the host's dispatch, but publishing
            // it is blocked by the two notices filling the event channel.
            let prefixClaimed = try await waitUntil { bridge.sessionSnapshot().modeID == "blocked" }
            XCTAssertTrue(prefixClaimed)
            XCTAssertEqual(sink.bufferedCount, 2)
        }
        try Data().write(to: directory.appendingPathComponent("send-tail"))
        let exited = try await waitUntil { !bridge.client.isRunning }
        XCTAssertTrue(exited)
        // The tail exceeds the reader queue size. EOF cannot be seen until the host
        // resumes draining, even though the peer has already written it and exited.
        XCTAssertFalse(bridge.client.isTransportEnding)

        let shutdown: Task<Void, Error>?
        if let host {
            let starting = expectation(description: "Shared pool shutdown started")
            shutdown = Task.detached {
                starting.fulfill()
                try host.shutdown(force: false)
            }
            await fulfillment(of: [starting], timeout: 2)
        } else {
            shutdown = nil
        }

        let disconnected = expectation(description: "Disconnect after final updates")
        let collect = Task.detached {
            var received: [AgentEvent] = []
            for await envelope in sink.stream() {
                let events: [AgentEvent]
                if case .batch(let batch) = envelope.event { events = batch }
                else { events = [envelope.event] }
                received.append(contentsOf: events)
                if events.contains(where: { if case .disconnected = $0 { return true }; return false }) {
                    disconnected.fulfill()
                    break
                }
            }
            return received
        }
        await fulfillment(of: [disconnected], timeout: 8)
        sink.finish()
        let events = await collect.value
        try await shutdown?.value
        let notices = events.compactMap { event -> String? in
            if case .liveNotice(let notice) = event { return notice.title }
            return nil
        }
        XCTAssertEqual(notices, ["first", "second"] + (0..<130).map { "tail \($0)" })
        XCTAssertTrue(events.last.map { if case .disconnected(cleanupConfirmed: true) = $0 { return true }; return false } ?? false)
    }

    private func waitUntil(_ predicate: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate() {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private static let fixture = #"""
    import json
    from pathlib import Path
    import sys
    import time

    def wait_for(name):
        deadline = time.monotonic() + 10
        while not Path(name).exists():
            if time.monotonic() >= deadline:
                sys.exit(1)
            time.sleep(.005)

    def send(frame):
        print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)

    def update(**fields):
        send({"method": "session/update", "params": {"sessionId": "root", "update": fields}})

    def notice(title):
        update(sessionUpdate="notice", title=title, severity="info")

    for line in sys.stdin:
        message = json.loads(line)
        if message["method"] == "initialize":
            send({"id": message["id"], "result": {"protocolVersion": 1, "agentCapabilities": {
                "sessionCapabilities": {"close": {}}
            }}})
        if message["method"] == "session/new":
            send({"id": message["id"], "result": {"sessionId": "root"}})
            wait_for("send-prefix")
            notice("first")
            notice("second")
            update(sessionUpdate="current_mode_update", currentModeId="blocked")
            wait_for("send-tail")
            for index in range(130):
                notice(f"tail {index}")
            break
    """#
}
