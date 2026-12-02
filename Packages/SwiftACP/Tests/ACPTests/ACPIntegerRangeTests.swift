@testable import ACP
import Foundation
import XCTest

final class ACPIntegerRangeTests: XCTestCase {
    func testTerminalOutputByteLimitAcceptsUnsignedWireValues() throws {
        for (json, expected): (String, UInt64) in [
            ("0", 0), ("524288", 512 * 1024), ("9223372036854775808", UInt64(Int.max) + 1),
            ("18446744073709551615", UInt64.max),
        ] {
            let request = try terminalRequest("{\"outputByteLimit\":\(json)}")
            XCTAssertEqual(try request.terminalOutputByteLimit(), expected)
        }
        XCTAssertNil(try terminalRequest("{}").terminalOutputByteLimit())
        XCTAssertNil(try terminalRequest(#"{"outputByteLimit":null}"#).terminalOutputByteLimit())
    }

    func testTerminalOutputByteLimitRejectsInvalidWireValues() throws {
        for value in ["-1", "true", "1.5", "1.0000000000000001", #""1""#, "18446744073709551616"] {
            let request = try terminalRequest("{\"outputByteLimit\":\(value)}")
            XCTAssertThrowsError(try request.terminalOutputByteLimit(), "Unexpectedly parsed \(value)") {
                XCTAssertEqual($0 as? ACPClientError, .invalidParameters("outputByteLimit"))
            }
        }
    }

    func testUsageKeepsUnsignedWireCountsAndPairedCost() throws {
        let record = try parse(
            """
            {
              "used": 9223372036854775808,
              "size": 18446744073709551615,
              "cost": {"amount": 0.125, "currency": "USD", "_meta": {"source": "agent"}},
              "_meta": {"sample": 2}
            }
            """)
        let usage = try XCTUnwrap(ACPUsageSnapshot.parse(record))

        XCTAssertEqual(usage.used, UInt64(Int.max) + 1)
        XCTAssertEqual(usage.size, UInt64.max)
        XCTAssertEqual(usage.cost?.amount, 0.125)
        XCTAssertEqual(usage.cost?.currency, "USD")
        XCTAssertEqual(usage.cost?.metadata?.record["source"] as? String, "agent")
        XCTAssertEqual(usage.metadata?.record["sample"] as? Int, 2)

        let partialCost = try XCTUnwrap(ACPUsageSnapshot.parse(try parse(#"{"used":0,"size":0,"cost":{"amount":1}}"#)))
        XCTAssertEqual(partialCost.used, 0)
        XCTAssertEqual(partialCost.size, 0)
        XCTAssertNil(partialCost.cost)
    }

    func testUsageRejectsInvalidRequiredCounts() throws {
        for value in ["-1", "true", "1.5", #""1""#, "null", "18446744073709551616"] {
            let record = try parse("{\"used\":\(value),\"size\":1}")
            XCTAssertNil(ACPUsageSnapshot.parse(record), "Unexpectedly parsed \(value)")
        }
        XCTAssertNil(ACPUsageSnapshot.parse(["used": 1]))
    }

    func testFormPropertiesKeepUnsignedBoundsAndOriginalWireFields() throws {
        let schema = try parse(
            """
            {
              "properties": {
                "choices": {
                  "type": "array",
                  "items": {"type": "string", "enum": ["x"]},
                  "minItems": 9223372036854775808,
                  "maxItems": 18446744073709551615,
                  "_meta": {"provider": "synthetic"}
                },
                "text": {"type": "string", "minLength": 0, "maxLength": 4294967295}
              },
              "required": ["choices"]
            }
            """)
        let params: JSONRecord = ["mode": "form", "requestedSchema": schema]
        guard case .form(let fields, let required)? = ACPElicitationPayload(params)
        else { return XCTFail("Expected a form") }

        let choices = try XCTUnwrap(fields.first { $0.name == "choices" })
        let text = try XCTUnwrap(fields.first { $0.name == "text" })
        XCTAssertEqual(required, [choices.id])
        XCTAssertEqual(choices.minimumCount, UInt64(Int.max) + 1)
        XCTAssertEqual(choices.maximumCount, UInt64.max)
        XCTAssertEqual((choices.record["_meta"] as? JSONRecord)?["provider"] as? String, "synthetic")
        XCTAssertEqual(text.minimumCount, 0)
        XCTAssertEqual(text.maximumCount, UInt64(UInt32.max))
    }

    func testFormRejectsOutOfRangeAndNonNumericBounds() throws {
        for value in ["-1", "true", "1.5", #""1""#, "18446744073709551616"] {
            let schema = try parse(
                """
                {"properties":{"choices":{"type":"array","items":{"type":"string","enum":["x"]},"maxItems":\(value)}}}
                """)
            XCTAssertNil(ACPElicitationPayload(["mode": "form", "requestedSchema": schema]))
        }
        let schema = try parse(#"{"properties":{"text":{"type":"string","maxLength":4294967296}}}"#)
        XCTAssertNil(ACPElicitationPayload(["mode": "form", "requestedSchema": schema]))
    }

    func testURLElicitationKeepsEmptyIdentifier() {
        let params: JSONRecord = ["mode": "url", "elicitationId": "", "url": "https://example.invalid/confirm"]
        guard case .url(let id, _)? = ACPElicitationPayload(params) else { return XCTFail("Expected URL mode") }
        XCTAssertEqual(id, "")
    }

    private func terminalRequest(_ params: String) throws -> JSONRPCRequest {
        let wire = """
            {"jsonrpc":"2.0","id":1,"method":"terminal/create","params":\(params)}
            """
        guard case .request(let request) = try JSONRPCWireFrame.classifyDecoded(parse(wire)) else {
            throw JSONRPCConnectionError.failure("Expected terminal/create request")
        }
        return request
    }

    private func parse(_ text: String) throws -> JSONRecord {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSONRecord)
    }
}
