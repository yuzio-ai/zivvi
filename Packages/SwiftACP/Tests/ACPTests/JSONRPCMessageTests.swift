import ACP
import Foundation
import XCTest

final class JSONRPCMessageTests: XCTestCase {
    private struct SamplePayload: Codable, Equatable, Sendable {
        let stopReason: String
        let count: Int
    }

    func testStringIDsUseExactBytes() {
        XCTAssertNotEqual(JSONRPCID.string("é"), JSONRPCID.string("e\u{301}"))
        XCTAssertNotEqual(JSONRPCID.string("1"), JSONRPCID.int(1))
    }

    func testJSONRPCIDPreservesTypeAndRejectsBooleansAndFloats() throws {
        XCTAssertEqual(JSONRPCID(jsonValue: 42), .int(42))
        XCTAssertEqual(JSONRPCID(jsonValue: "42"), .string("42"))
        XCTAssertNotEqual(JSONRPCID.int(42), JSONRPCID.string("42"))

        XCTAssertNil(JSONRPCID(jsonValue: true))
        XCTAssertNil(JSONRPCID(jsonValue: false))
        XCTAssertNil(JSONRPCID(jsonValue: NSNumber(value: true)))
        XCTAssertNil(JSONRPCID(jsonValue: NSNumber(value: 3.14)))
        XCTAssertNil(JSONRPCID(jsonValue: NSNumber(value: UInt64.max)))
        XCTAssertEqual(JSONRPCID(jsonValue: NSNull()), .null)
        XCTAssertNil(JSONRPCID(jsonValue: nil))
        XCTAssertNil(JSONRPCID(jsonValue: ["nested": 1]))

        // Verify JSONSerialization boolean vs integer distinction.
        let parsed = try XCTUnwrap(
            try JSONSerialization.jsonObject(
                with: Data("{\"boolId\":true,\"intId\":1,\"strId\":\"1\",\"floatId\":1.5}".utf8)) as? JSONRecord
        )
        XCTAssertNil(JSONRPCID(jsonValue: parsed["boolId"]))
        XCTAssertEqual(JSONRPCID(jsonValue: parsed["intId"]), .int(1))
        XCTAssertEqual(JSONRPCID(jsonValue: parsed["strId"]), .string("1"))
        XCTAssertNil(JSONRPCID(jsonValue: parsed["floatId"]))

        // Verify Codable round-trip preserves exact JSON type.
        let encodedInt = try JSONEncoder().encode(JSONRPCID.int(7))
        let encodedStr = try JSONEncoder().encode(JSONRPCID.string("7"))
        let encodedNull = try JSONEncoder().encode(JSONRPCID.null)
        XCTAssertEqual(String(decoding: encodedInt, as: UTF8.self), "7")
        XCTAssertEqual(String(decoding: encodedStr, as: UTF8.self), "\"7\"")
        XCTAssertEqual(String(decoding: encodedNull, as: UTF8.self), "null")
        XCTAssertEqual(try JSONDecoder().decode(JSONRPCID.self, from: encodedInt), .int(7))
        XCTAssertEqual(try JSONDecoder().decode(JSONRPCID.self, from: encodedStr), .string("7"))
        XCTAssertEqual(try JSONDecoder().decode(JSONRPCID.self, from: encodedNull), .null)
    }

    func testHostRequestTakesAnImmutableJSONSnapshot() throws {
        let payload: NSMutableDictionary = ["text": "original"]
        let request = try JSONRPCRequest(
            id: .int(1), method: "session/request_permission", params: ["toolCall": payload])
        payload["text"] = "changed"
        XCTAssertEqual((request.params["toolCall"] as? JSONRecord)?["text"] as? String, "original")
    }

    func testErrorDataDistinguishesExplicitNullFromOmission() throws {
        let error: JSONRecord = ["code": -32602, "message": "Invalid params"]
        var errorWithNull = error
        errorWithNull["data"] = NSNull()
        for (payload, hasData) in [(error, false), (errorWithNull, true)] {
            guard
                case .response(let response) = try JSONRPCWireFrame.classify([
                    "jsonrpc": "2.0", "id": 1, "error": payload,
                ])
            else { return XCTFail("Expected an error response") }
            XCTAssertEqual(response.error?.dataJSON, hasData ? Data("null".utf8) : nil)
            if hasData {
                XCTAssertTrue(response.error?.dataObject is NSNull)
            } else {
                XCTAssertNil(response.error?.dataObject)
            }
        }
    }

    func testFramerDeliversTheValidPrefixBeforeAnOversizedRecord() throws {
        for terminator in ["", "\n"] {
            var framer = JSONLFramer(maximumRecordBytes: 4)
            XCTAssertTrue(framer.feed(Data("{".utf8)).frames.isEmpty)

            let batch = framer.feed(Data("}\n12345\(terminator)".utf8))
            XCTAssertEqual(batch.frames, [Data("{}".utf8)])
            XCTAssertEqual(try XCTUnwrap(batch.failure).description, "Protocol record exceeds size limit")
            XCTAssertTrue(framer.pending.isEmpty)

            let next = framer.feed(Data("{}\n".utf8))
            XCTAssertTrue(next.frames.isEmpty)
            XCTAssertNotNil(next.failure)
        }
    }

    func testFloatingPointWireNumbersDoNotBecomeIntegerIDsOrErrorCodes() throws {
        let frames = [
            (#"{"jsonrpc":"2.0","id":1.0000000000000001,"result":{}}"#, "Malformed JSON-RPC response ID or result"),
            (
                #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000.000000000001,"message":"Auth"}}"#,
                "Malformed JSON-RPC error object"
            ),
        ]
        for (frame, expectedError) in frames {
            let transport = TestTransport()
            let connection = JSONRPCConnection(transport: transport)
            defer { connection.close() }

            let id = try connection.sendRequest(method: "session/new")
            XCTAssertEqual(id, .int(1))
            transport.emitRaw([Data(frame.utf8)])
            XCTAssertThrowsError(try connection.waitResponse(id: id, timeout: 1)) {
                XCTAssertEqual(String(describing: $0), expectedError)
            }
        }
    }

    func testHostGeneratedFramesRejectNonJSONValues() {
        XCTAssertThrowsError(try JSONRPCRequest(id: .int(1), method: "test", params: ["nested": [Date()]])) {
            XCTAssertEqual(String(describing: $0), "Invalid JSON-RPC payload")
        }
        XCTAssertThrowsError(
            try JSONRPCWireFrame.classify([
                "jsonrpc": "2.0", "method": "test", "params": ["nested": ["value": Double.nan]],
            ])
        ) {
            XCTAssertEqual(String(describing: $0), "Invalid JSON-RPC payload")
        }
    }

    func testClassifyAllThreeInboundShapesAndRejectsMalformedFrames() throws {
        // 1. Success response (int ID)
        let successRecord: JSONRecord = [
            "jsonrpc": "2.0",
            "id": 10,
            "result": ["stopReason": "end_turn", "count": 3],
        ]
        if case .response(let response) = try JSONRPCWireFrame.classify(successRecord) {
            XCTAssertEqual(response.id, .int(10))
            XCTAssertFalse(response.isError)
            let decoded = try response.decodeResult(SamplePayload.self)
            XCTAssertEqual(decoded, SamplePayload(stopReason: "end_turn", count: 3))
        } else {
            XCTFail("Expected response frame")
        }

        guard
            case .response(let nullResult) = try JSONRPCWireFrame.classify([
                "jsonrpc": "2.0", "id": 1, "result": NSNull(),
            ])
        else {
            return XCTFail("Expected an explicit null result to be a response")
        }
        XCTAssertNil(try nullResult.decodeResult(String?.self))

        // 2. Error response (string ID)
        let errorRecord: JSONRecord = [
            "jsonrpc": "2.0",
            "id": "req-auth",
            "error": ["code": -32000, "message": "Authentication required", "data": ["hint": "agy acp --login"]],
        ]
        if case .response(let response) = try JSONRPCWireFrame.classify(errorRecord) {
            XCTAssertEqual(response.id, .string("req-auth"))
            XCTAssertTrue(response.isError)
            XCTAssertEqual(response.error?.code, -32000)
            XCTAssertEqual(response.error?.message, "Authentication required")
            let dataDict = response.error?.dataObject as? JSONRecord
            XCTAssertEqual(dataDict?["hint"] as? String, "agy acp --login")
        } else {
            XCTFail("Expected error response frame")
        }

        // 3. Agent -> Client Request (string ID & int ID)
        let requestRecord: JSONRecord = [
            "jsonrpc": "2.0",
            "id": "perm-1",
            "method": "session/request_permission",
            "params": ["sessionId": "s1"],
        ]
        if case .request(let request) = try JSONRPCWireFrame.classify(requestRecord) {
            XCTAssertEqual(request.id, .string("perm-1"))
            XCTAssertEqual(request.method, "session/request_permission")
            XCTAssertEqual(request.params["sessionId"] as? String, "s1")
        } else {
            XCTFail("Expected inbound request frame")
        }

        // 4. Notification (no ID)
        let notificationRecord: JSONRecord = [
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": ["sessionId": "s1", "update": ["sessionUpdate": "agent_message_chunk"]],
        ]
        if case .notification(let notification) = try JSONRPCWireFrame.classify(notificationRecord) {
            XCTAssertEqual(notification.method, "session/update")
            XCTAssertEqual(notification.params["sessionId"] as? String, "s1")
        } else {
            XCTFail("Expected notification frame")
        }

        // 5. Malformed frames
        let malformed: [JSONRecord] = [
            ["id": 1, "result": [:]],
            ["jsonrpc": "1.0", "id": 1, "result": [:]],
            ["jsonrpc": "2.0", "id": 1],
            ["jsonrpc": "2.0", "id": 1, "result": [:], "error": ["code": -32000, "message": "Auth required"]],
            ["jsonrpc": "2.0", "id": 1, "result": [:], "error": NSNull()],
            ["jsonrpc": "2.0", "id": 1, "error": NSNull()],
            ["jsonrpc": "2.0", "method": ""],
            ["jsonrpc": "2.0", "method": "session/update", "params": NSNull()],
            ["jsonrpc": "2.0", "method": "session/update", "result": [:]],
            ["jsonrpc": "2.0", "id": NSNumber(value: true), "method": "session/request_permission"],
        ]
        for frame in malformed {
            XCTAssertThrowsError(try JSONRPCWireFrame.classify(frame))
        }
    }
}
