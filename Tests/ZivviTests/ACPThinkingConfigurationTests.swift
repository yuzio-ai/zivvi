import AgentRuntimeCore
import Foundation
import XCTest
@testable import ACPRuntimeAdapter

final class ACPThinkingConfigurationTests: XCTestCase {
    func testAbsentThinkingAndExplicitThinkingValuesStayDistinct() throws {
        try withConnection(scenario: "missing") { bridge in
            XCTAssertNil(try bridge.openSession().thinking)
            XCTAssertNil(try bridge.configure(.init(provider: "", modelID: "test")).thinking)
        }

        try withConnection(scenario: "keep") { bridge in
            XCTAssertEqual(try bridge.openSession().thinking, "normal")
            for value in ["", "—"] {
                let updated = try bridge.configure(.init(provider: "", modelID: "test", thinking: value))
                XCTAssertEqual(updated.thinking, value)
            }
        }
    }

    func testRemovedThinkingDoesNotConfirmAnExplicitSelection() throws {
        try withConnection(scenario: "drop") { bridge in
            XCTAssertEqual(try bridge.openSession().thinking, "normal")
            XCTAssertThrowsError(try bridge.configure(.init(provider: "", modelID: "test", thinking: "—"))) { error in
                XCTAssertEqual((error as? RuntimeFailure)?.kind, .protocolError)
            }
            XCTAssertNil(bridge.sessionSnapshot().thinking)
        }
    }

    private func withConnection(scenario: String, perform: (ACPConnection) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Zivvi-ACPThinking-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("agent.py")
        try Self.script.write(to: script, atomically: true, encoding: .utf8)
        let configuration = ACPConfiguration(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                             arguments: ["-u", script.path, scenario], workspace: root,
                                             runtimeID: "acp:thinking-fixture")
        let bridge = try ACPConnection(configuration: configuration, instanceID: UUID(), sink: RuntimeEventChannel(),
                                       deferDisconnectEvents: true, startPump: false)
        defer { try? bridge.close(force: true, notify: false) }
        try perform(bridge)
    }

    private static let script = """
    import json
    import sys

    scenario = sys.argv[1]
    model = {"id": "model", "name": "Model", "type": "select", "category": "model",
             "currentValue": "test", "options": [{"value": "test", "name": "Test"}]}
    thoughts = {"id": "thinking", "name": "Thinking", "type": "select", "category": "thought_level",
                "currentValue": "normal", "options": [{"value": v, "name": n} for v, n in
                [("normal", "Normal"), ("", "Empty"), ("—", "Dash")]]}

    for line in sys.stdin:
        request = json.loads(line)
        if "id" not in request:
            continue
        method = request["method"]
        response = {"jsonrpc": "2.0", "id": request["id"]}
        if method == "initialize":
            response["result"] = {"protocolVersion": 1}
        elif method == "session/new":
            options = [model] if scenario == "missing" else [model, thoughts]
            response["result"] = {"sessionId": "thinking-fixture", "configOptions": options}
        elif method == "session/set_config_option":
            assert scenario != "missing" and request["params"]["configId"] == "thinking"
            thoughts["currentValue"] = request["params"]["value"]
            response["result"] = {"configOptions": [model] if scenario == "drop" else [model, thoughts]}
        else:
            response["error"] = {"code": -32601, "message": "Unexpected fixture method"}
        print(json.dumps(response), flush=True)
    """
}
