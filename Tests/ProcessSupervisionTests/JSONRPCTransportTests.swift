import ACP
import XCTest
import Foundation
@testable import ProcessSupervision

final class JSONRPCTransportTests: XCTestCase {
    func testConcurrentLongPromptInterleavedWithControlRequestsPermissionsAndNotifications() async throws {
        let script = """
        import json, sys

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        prompt_req = json.loads(sys.stdin.readline())
        assert prompt_req["jsonrpc"] == "2.0" and prompt_req["method"] == "session/prompt"
        prompt_id = prompt_req["id"]

        # Emit streaming notification while prompt is in flight.
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"seq": 1, "text": "hello"}})

        # Agent->Client request with STRING id.
        send({"jsonrpc": "2.0", "id": "perm-str-1", "method": "session/request_permission", "params": {"tool": "bash"}})

        # Agent->Client request with INT id.
        send({"jsonrpc": "2.0", "id": 99, "method": "session/request_permission", "params": {"tool": "edit"}})

        # Read control request, string-id permission reply, and int-id permission error reply in any order.
        got_control = False
        got_str_reply = False
        got_int_error = False
        while not (got_control and got_str_reply and got_int_error):
            msg = json.loads(sys.stdin.readline())
            if msg.get("method") == "session/set_config_option":
                assert msg["params"] == {"sessionId": "s1", "configId": "mode", "value": "plan"}
                mode = {"id": "mode", "name": "Mode", "category": "mode", "type": "select",
                        "currentValue": msg["params"]["value"], "options": [{"value": "plan", "name": "Plan"}]}
                send({"jsonrpc": "2.0", "id": msg["id"], "result": {"configOptions": [mode]}})
                got_control = True
            elif "result" in msg and msg.get("id") == "perm-str-1":
                assert isinstance(msg["id"], str), f"expected str id, got {type(msg['id'])}"
                got_str_reply = (msg["result"]["outcome"]["optionId"] == "allow_once")
            elif "error" in msg and msg.get("id") == 99:
                assert isinstance(msg["id"], int) and not isinstance(msg["id"], bool)
                got_int_error = (msg["error"]["code"] == -32001)

        # Emit final notification and complete the long-running prompt request.
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"seq": 2, "text": "world"}})
        send({"jsonrpc": "2.0", "id": prompt_id, "result": {"stopReason": "end_turn", "count": 2}})
        sys.stdin.read()
        """

        let transport = try JSONRPCProcess(
            executable: "/usr/bin/python3",
            arguments: ["-u", "-c", script],
            cwd: FileManager.default.temporaryDirectory,
            environment: ProcessInfo.processInfo.environment
        )
        defer { try? transport.close() }

        // Start long-running prompt request without blocking.
        let promptID = try transport.rpc.sendRequest(method: "session/prompt", params: ["text": "run"])
        let promptTask = Task { try await transport.rpc.awaitResponse(id: promptID, timeout: 10) }

        // Issue concurrent short control request while prompt is still running.
        let control = ACPCall.setConfigOption(sessionID: "s1", configID: "mode", value: "plan")
        let controlID = try transport.rpc.sendRequest(method: control.method, params: control.params)
        let controlResponse = try await transport.rpc.awaitResponse(id: controlID, timeout: 10)
        XCTAssertEqual(controlResponse.id, controlID)
        let options = try XCTUnwrap(controlResponse.resultRecord?["configOptions"] as? [[String: Any]])
        XCTAssertEqual(options.first?["currentValue"] as? String, "plan")

        // Consume inbound notifications and Agent->Client requests via inboundStream.
        var notificationSeqs: [Int] = []
        var handledRequests: [JSONRPCID] = []
        let deadline = Date().addingTimeInterval(10)

        for await inbound in transport.rpc.inboundStream() {
            switch inbound {
            case .notification(let note):
                XCTAssertEqual(note.method, "session/update")
                if let seq = note.params["seq"] as? Int {
                    notificationSeqs.append(seq)
                }
            case .request(let request):
                XCTAssertEqual(request.method, "session/request_permission")
                handledRequests.append(request.id)
                switch request.id {
                case .string("perm-str-1"):
                    try transport.rpc.sendResponse(
                        id: request.id,
                        result: ["outcome": ["outcome": "selected", "optionId": "allow_once"]]
                    )
                case .int(99):
                    try transport.rpc.sendErrorResponse(id: request.id, code: -32001, message: "Denied", data: ["reason": "test"])
                default:
                    XCTFail("Unexpected inbound request ID: \(request.id)")
                }
            }
            if notificationSeqs.count == 2 || Date() >= deadline {
                break
            }
        }

        let promptResponse = try await promptTask.value
        XCTAssertEqual(promptResponse.id, promptID)
        XCTAssertEqual(promptResponse.resultRecord?["stopReason"] as? String, "end_turn")
        XCTAssertEqual(promptResponse.resultRecord?["count"] as? Int, 2)
        XCTAssertEqual(notificationSeqs, [1, 2])
        XCTAssertEqual(handledRequests, [.string("perm-str-1"), .int(99)])
    }

    func testBackpressureBoundsInboundQueueWithoutBlockingResponses() async throws {
        let script = """
        import json, sys
        req = json.loads(sys.stdin.readline())
        for i in range(1500):
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"n": i}}) + "\\n")
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": {"done": True}}) + "\\n")
        sys.stdout.flush()
        sys.stdin.read()
        """

        let transport = try JSONRPCProcess(
            executable: "/usr/bin/python3",
            arguments: ["-u", "-c", script],
            cwd: FileManager.default.temporaryDirectory,
            environment: ProcessInfo.processInfo.environment,
            maximumQueueCount: 64
        )
        defer { try? transport.close() }

        let reqID = try transport.rpc.sendRequest(method: "session/prompt", params: ["burst": true])
        let responseTask = Task.detached { try transport.rpc.waitResponse(id: reqID, timeout: 10) }

        var received = 0
        let deadline = Date().addingTimeInterval(10)
        while received < 1500 && Date() < deadline {
            XCTAssertLessThanOrEqual(transport.rpc.bufferStatus.inbound, 64)
            let batch = transport.rpc.waitInbound(timeout: 0.05)
            received += batch.messages.count
            if batch.ended && batch.messages.isEmpty { break }
        }

        XCTAssertEqual(received, 1500)
        let response = try await responseTask.value
        XCTAssertEqual(response.resultRecord?["done"] as? Bool, true)
        XCTAssertEqual(transport.rpc.bufferStatus.bufferedResponses, 0)
        XCTAssertEqual(transport.rpc.bufferStatus.pendingRequests, 0)
    }

    func testClientRequestIDsPreserveTypeAndExactStringBytes() throws {
        let script = """
        import json, sys
        requests = [json.loads(sys.stdin.readline()) for _ in range(4)]
        for request in reversed(requests):
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": request["method"]}) + "\\n")
        sys.stdout.flush()
        sys.stdin.read()
        """

        let transport = try JSONRPCProcess(
            executable: "/usr/bin/python3",
            arguments: ["-u", "-c", script],
            cwd: FileManager.default.temporaryDirectory,
            environment: ProcessInfo.processInfo.environment
        )
        defer { try? transport.close() }

        let requests: [(JSONRPCID, String)] = [
            (.int(1), "int"), (.string("1"), "string"),
            (.string("caf\u{00E9}"), "composed"), (.string("cafe\u{0301}"), "decomposed")
        ]
        for (id, method) in requests {
            XCTAssertEqual(try transport.rpc.sendRequest(id: id, method: method), id)
        }
        for (id, method) in requests {
            let response = try transport.rpc.waitResponse(id: id, timeout: 5)
            XCTAssertEqual(response.id, id)
            XCTAssertEqual(response.result as? String, method)
        }
    }

    func testMalformedJSONIncompleteEOFAndOversizedRecordFailPendingCalls() throws {
        let cases: [(String, Int)] = [
            ("print('{bad-json}', flush=True)", 16 * 1_024 * 1_024),
            ("import sys; sys.stdout.write('{\"jsonrpc\":\"2.0\",\"id\":1}'); sys.stdout.flush()", 16 * 1_024 * 1_024),
            ("pass", 16 * 1_024 * 1_024),
            ("import json, sys; print(json.dumps({'jsonrpc':'2.0','method':'x','params':{'d':'a'*2048}}), flush=True)", 256)
        ]

        for (source, limit) in cases {
            let transport = try JSONRPCProcess(
                executable: "/usr/bin/python3",
                arguments: ["-u", "-c", source],
                cwd: FileManager.default.temporaryDirectory,
                environment: ProcessInfo.processInfo.environment,
                maximumRecordBytes: limit
            )
            defer { try? transport.close() }
            let id = try transport.rpc.sendRequest(method: "initialize")
            XCTAssertThrowsError(try transport.rpc.waitResponse(id: id, timeout: 3))
        }
    }

    func testOversizedStdioRecordPreservesEarlierReplyFromTheSameWrite() throws {
        let script = """
        import json, os, sys
        request = json.loads(sys.stdin.readline())
        json.loads(sys.stdin.readline())
        reply = json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": {"done": True}})
        os.write(sys.stdout.fileno(), (reply + "\\n" + "x" * 257 + "\\n").encode())
        """
        let transport = try JSONRPCProcess(
            executable: "/usr/bin/python3",
            arguments: ["-u", "-c", script],
            cwd: FileManager.default.temporaryDirectory,
            environment: ProcessInfo.processInfo.environment,
            maximumRecordBytes: 256
        )
        defer { try? transport.close() }

        let first = try transport.rpc.sendRequest(method: "first")
        let second = try transport.rpc.sendRequest(method: "second")
        XCTAssertThrowsError(try transport.rpc.waitResponse(id: second, timeout: 3)) {
            XCTAssertEqual(String(describing: $0), "Protocol record exceeds size limit")
        }
        let response = try transport.rpc.waitResponse(id: first, timeout: 3)
        XCTAssertEqual(response.resultRecord?["done"] as? Bool, true)
    }

    func testCloseEscalatesWhenChildIgnoresStdinEOF() throws {
        let script = """
        import signal, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        time.sleep(30)
        """
        let transport = try JSONRPCProcess(
            executable: "/usr/bin/python3",
            arguments: ["-u", "-c", script],
            cwd: FileManager.default.temporaryDirectory,
            environment: ProcessInfo.processInfo.environment
        )
        XCTAssertThrowsError(try transport.close(timeout: 0.2))
    }
}
