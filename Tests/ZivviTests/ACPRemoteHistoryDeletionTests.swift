import ACPRuntimeAdapter
import AgentRuntimeCore
import Foundation
import XCTest
@testable import Zivvi

final class ACPRemoteHistoryDeletionTests: XCTestCase {
    @MainActor
    func testRemoteDeleteRoutesEachAnswerThroughItsOwnControl() async throws {
        let answers: [(InteractionResponse, String)] = [
            (.value("{\"confirm\":true}"), "accept"),
            (.confirmed(false), "decline"),
            (.cancelled, "cancel"),
        ]
        for shared in [false, true] {
            for (answer, action) in answers {
                let fixture = try await makeControl(shared: shared)
                let presentation = ACPRemoteHistoryDeletionInteraction()
                let deletion = Task {
                    try await presentation.run(on: fixture.control) {
                        try await fixture.control.delete(sessionID: "test-history")
                    }
                }
                defer { deletion.cancel() }

                let request = try await waitForForm(presentation)
                presentation.respond(to: request, with: answer)
                presentation.respond(to: request, with: .confirmed(false))
                try await deletion.value
                XCTAssertNil(presentation.request)
                XCTAssertFalse(presentation.submitting)
                let result = try JSONDecoder().decode(FixtureResponse.self, from: Data(contentsOf: fixture.receipt))
                XCTAssertEqual(result.action, action, "Shared: \(shared)")
                XCTAssertEqual(result.content?["confirm"], action == "accept" ? true : nil)
                try await fixture.control.close()
            }
        }
    }

    @MainActor
    func testCancellingRemoteDeleteClearsItsPendingForm() async throws {
        for shared in [false, true] {
            let fixture = try await makeControl(shared: shared)
            let presentation = ACPRemoteHistoryDeletionInteraction()
            let deletion = Task {
                try await presentation.run(on: fixture.control) {
                    try await fixture.control.delete(sessionID: "test-history")
                }
            }
            defer { deletion.cancel() }

            _ = try await waitForForm(presentation)
            deletion.cancel()
            do {
                try await deletion.value
                XCTFail("Cancellation should not report a confirmed deletion")
            } catch is CancellationError {}
            XCTAssertNil(presentation.request)
            XCTAssertFalse(presentation.submitting)
            try await fixture.control.close()
        }
    }

    private struct FixtureResponse: Decodable {
        let action: String
        let content: [String: Bool]?
    }

    @MainActor
    private func waitForForm(_ presentation: ACPRemoteHistoryDeletionInteraction) async throws -> RuntimeInteraction {
        let deadline = ContinuousClock.now + .seconds(2)
        while presentation.request == nil, .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(presentation.request)
    }

    @MainActor
    private func makeControl(shared: Bool) async throws -> (control: ACPAgentConnection, receipt: URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zivvi-history-delete-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let receipt = directory.appendingPathComponent("reply.json")
        let agent = directory.appendingPathComponent("agent.py")
        let pool = shared ? ACPConnectionPool() : nil
        addTeardownBlock {
            _ = await pool?.shutdown(force: true)
            try FileManager.default.removeItem(at: directory)
        }
        try Self.agent.write(to: agent, atomically: true, encoding: .utf8)
        let configuration = ACPConfiguration(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-u", agent.path, receipt.path],
            workspace: directory,
            runtimeID: "acp:history-delete-test"
        )
        if let pool {
            await pool.configure([configuration], receipts: directory.appendingPathComponent("receipts"), sequence: 1)
        }
        let control = try await ACPAgentConnection.open(configuration, pool: pool)
        addTeardownBlock { try? await control.close() }
        let hostID = await control.sharedConnectionID
        XCTAssertEqual(hostID != nil, shared)
        return (control, receipt)
    }

    private static let agent = #"""
        import json
        import pathlib
        import sys

        receipt = pathlib.Path(sys.argv[1])
        deletion_id = None

        def send(**message):
            print(json.dumps({"jsonrpc": "2.0", **message}), flush=True)

        for line in sys.stdin:
            message = json.loads(line)
            method = message.get("method")
            if method == "initialize":
                send(id=message["id"], result={
                    "protocolVersion": 1,
                    "agentCapabilities": {"sessionCapabilities": {"close": {}, "delete": {}}}
                })
            elif method == "session/delete":
                assert message["params"]["sessionId"] == "test-history"
                deletion_id = message["id"]
                send(id="confirm-delete", method="elicitation/create", params={
                    "requestId": deletion_id, "mode": "form", "message": "Confirm synthetic deletion",
                    "requestedSchema": {
                        "type": "object", "properties": {"confirm": {"type": "boolean"}}, "required": ["confirm"]
                    }
                })
            elif message.get("id") == "confirm-delete" and "result" in message:
                receipt.write_text(json.dumps(message["result"]), encoding="utf-8")
                send(id=deletion_id, result={})
        """#
}
