import ACPRuntimeAdapter
import AgentRuntimeCore
import Foundation
import XCTest

final class ACPInboundRoutingTests: XCTestCase {
    func testSessionUpdatesRequireOwnedIDInReplayAndLiveOutput() async throws {
        for shared in [false, true] {
            let runtime = try await makeRuntime(shared: shared, expectedSessionID: "")
            let session = try await runtime.connectForHistory()
            XCTAssertEqual(session.id, "")
            let impact = await runtime.sharedConnectionImpact()
            XCTAssertEqual(impact != nil, shared)
            let history = await runtime.loadedSessionHistory()
            XCTAssertEqual(history?.map(\.text), ["replayed text"], "shared=\(shared)")

            let output = try await prompt("Check session updates", on: runtime)
            XCTAssertEqual(output, "live text", "shared=\(shared)")
            try await runtime.close(force: false)
        }
    }

    func testUnknownMethodIsClassifiedBeforeSessionOwnership() async throws {
        for shared in [false, true] {
            let runtime = try await makeRuntime(shared: shared)
            _ = try await runtime.connect()
            let impact = await runtime.sharedConnectionImpact()
            XCTAssertEqual(impact != nil, shared)

            let output = try await prompt("Check reverse request replies", on: runtime)
            let codes = try JSONDecoder().decode([Int].self, from: Data(output.utf8))
            XCTAssertEqual(codes, [-32601, -32601, -32601, -32601, -32002], "shared=\(shared)")
            try await runtime.close(force: false)
        }
    }

    private func makeRuntime(shared: Bool, expectedSessionID: String? = nil) async throws -> ACPRuntime {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zivvi-routing-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Verification/Fixtures/acp-inbound-routing.py")
        var configuration = ACPConfiguration(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-u", fixture.path],
            workspace: directory,
            runtimeID: "acp:inbound-routing",
            environmentOverrides: [:]
        )
        let pool = shared ? ACPConnectionPool() : nil
        if let pool {
            await pool.configure([configuration], receipts: directory.appendingPathComponent("receipts"), sequence: 1)
        }
        configuration.expectedSessionID = expectedSessionID
        let runtime = ACPRuntime(configuration: configuration, pool: pool)
        addTeardownBlock {
            try? await runtime.close(force: true)
            _ = await pool?.shutdown(force: true)
            try FileManager.default.removeItem(at: directory)
        }
        return runtime
    }

    private func prompt(_ input: String, on runtime: ACPRuntime) async throws -> String {
        let completed = expectation(description: "Synthetic prompt settled")
        let stream = runtime.events
        let output = Task {
            var text = ""
            for await envelope in stream {
                let events: [AgentEvent]
                if case .batch(let batch) = envelope.event {
                    events = batch
                } else {
                    events = [envelope.event]
                }
                for event in events {
                    if case .textDelta(_, _, let delta) = event {
                        text += delta
                    } else if case .settled(aborted: false) = event {
                        completed.fulfill()
                        return text
                    }
                }
            }
            return text
        }
        defer { output.cancel() }
        _ = try await runtime.send(.init(text: input))
        await fulfillment(of: [completed], timeout: 5)
        output.cancel()
        return await output.value
    }
}
