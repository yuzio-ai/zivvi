import ACP
import Foundation
import XCTest

final class ACPProtocolParsingTests: XCTestCase, @unchecked Sendable {
    func testEnablingClientCapabilitiesPreservesTheirExtensionMetadata() throws {
        let declaration: JSONRecord = ["_meta": ["com.example/feature": true]]
        let existing: JSONRecord = [
            "plan": declaration,
            "subagents": declaration,
            "session": [
                "notices": declaration, "compaction": declaration, "configOptions": ["boolean": declaration],
            ],
        ]
        let requested = ACPClientSessionCapabilities(
            booleanConfiguration: true, plan: true, compaction: true, notices: true, subagents: true)
        XCTAssertEqual(ACPWireObject(requested.adding(to: existing)), ACPWireObject(existing))
    }

    func testAuthenticateSendsOnlyAdvertisedAgentMethods() async throws {
        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }

        let handshake = Task {
            try await client.initialize(
                info: .init(name: "test", version: "1"), capabilities: ["auth": ["terminal": true]])
        }
        let initialize = try transport.nextWrite()
        let composed = "caf\u{e9}"
        let decomposed = "cafe\u{301}"
        let methods: [Any] = [
            NSNull(), "not an authentication method", false,
            ["id": 7, "name": "Invalid identifier"],
            ["id": "agent-login", "type": false],
            ["id": "agent-login", "name": "Agent login"],
            ["id": composed, "name": "Unicode login"],
            ["id": decomposed, "name": "Unicode login"],
            ["id": composed, "name": "Duplicate login"],
            ["id": "", "name": "Empty identifier login"],
            ["id": "terminal-login", "name": "Terminal login", "type": "terminal"],
            [
                "id": "legacy-terminal", "name": "Terminal defaults", "type": "terminal", "args": NSNull(),
                "env": NSNull(),
            ],
            ["id": "invalid-terminal", "name": "Invalid terminal", "type": "terminal", "args": 1],
            ["id": "null-login", "name": "Invalid login", "type": NSNull()],
            ["id": "numeric-login", "name": "Invalid login", "type": 1],
        ]
        try transport.result(for: initialize, ["protocolVersion": 1, "authMethods": methods])
        let initialization = try await handshake.value
        let agentIDs = ["agent-login", composed, decomposed, ""]
        XCTAssertEqual(
            initialization.authMethods.map { Data($0.id.utf8) },
            (agentIDs + ["terminal-login", "legacy-terminal"]).map { Data($0.utf8) })
        XCTAssertEqual(initialization.authMethods.last?.arguments, [])
        XCTAssertEqual(initialization.authMethods.last?.environment, [:])
        let secondMethod = try XCTUnwrap(initialization.authMethods.first { $0.id.utf8.elementsEqual(decomposed.utf8) })
        XCTAssertEqual(initialization.authMethods.firstIndex(of: secondMethod), 2)

        for methodID in ["terminal-login", "unknown-login", "null-login", "numeric-login"] {
            XCTAssertThrowsError(try client.start(.authenticate(methodID: methodID))) {
                XCTAssertEqual($0 as? ACPClientError, .invalidAuthenticationMethod)
            }
        }
        XCTAssertThrowsError(try client.start(.init(method: ACPProtocol.Method.authenticate))) {
            XCTAssertEqual($0 as? ACPClientError, .invalidAuthenticationMethod)
        }

        for methodID in agentIDs {
            let id = try client.start(.authenticate(methodID: methodID))
            let authenticate = try transport.nextWrite()
            XCTAssertEqual(authenticate["method"] as? String, ACPProtocol.Method.authenticate)
            let sentID = try XCTUnwrap((authenticate["params"] as? JSONRecord)?["methodId"] as? String)
            XCTAssertEqual(Data(sentID.utf8), Data(methodID.utf8))
            try transport.result(for: authenticate, [:])
            let response = try await client.rpc.awaitResponse(id: id)
            XCTAssertFalse(response.isError)
        }
    }

    func testCapabilitiesRequireJSONBooleans() throws {
        let data = Data(
            """
            {
                "loadSession": 1,
                "promptCapabilities": { "image": 1, "audio": true, "embeddedContext": false },
                "mcpCapabilities": { "http": 1, "sse": true }
            }
            """.utf8)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? JSONRecord)
        let capabilities = ACPAgentCapabilities.parse(record)
        XCTAssertFalse(capabilities.loadSession)
        XCTAssertFalse(capabilities.canRestoreSession)
        XCTAssertEqual(capabilities.promptCapabilities, ACPPromptCapabilities(audio: true))
        XCTAssertEqual(capabilities.mcpCapabilities, ACPMCPCapabilities(sse: true))
        XCTAssertTrue(ACPAgentCapabilities.parse(["loadSession": true]).canRestoreSession)
    }

    func testCapabilityMetadataTreatsOnlyObjectsAsDeclarations() {
        XCTAssertNil(ACPAgentCapabilities().rawCapabilities)
        let makeCapabilities = ACPAgentCapabilities.init(
            loadSession:promptCapabilities:mcpCapabilities:sessions:logout:systemPromptModes:)
        XCTAssertNil(makeCapabilities(false, .init(), .init(), [], false, []).rawCapabilities)
        XCTAssertNil(ACPAgentCapabilities.parse(nil).rawCapabilities)
        XCTAssertEqual(ACPAgentCapabilities.parse([:]).rawCapabilities, ACPWireObject([:]))

        for metadata in [nil, NSNull(), ["bad"], "bad", true] as [Any?] {
            var raw: JSONRecord = ["loadSession": true]
            raw["_meta"] = metadata
            let capabilities = ACPInitializeResult.parse(["protocolVersion": 1, "agentCapabilities": raw])?
                .agentCapabilities
            XCTAssertTrue(capabilities?.loadSession == true)
            XCTAssertEqual(capabilities?.rawCapabilities, ACPWireObject(raw))
            XCTAssertNil(capabilities?.metadata)
        }

        let empty = ACPAgentCapabilities.parse(["_meta": [:] as JSONRecord])
        XCTAssertEqual(empty.metadata, ACPWireObject([:]))
    }

    func testInitializePreservesResponseAndCapabilityMetadataSeparately() async throws {
        let metadata: JSONRecord = [
            "com.example/trace": ["id": "handshake", "tags": ["synthetic"], "detail": NSNull()]
        ]
        let capabilityMetadata: JSONRecord = ["com.example/trace": true]
        let result: JSONRecord = [
            "protocolVersion": 1, "_meta": metadata, "agentCapabilities": ["_meta": capabilityMetadata],
            "agentInfo": ["name": "agent", "version": "1", "_meta": metadata],
            "authMethods": [["id": "sign-in", "name": "Sign in", "_meta": metadata]],
        ]

        let transport = TestTransport()
        let client = ACPClient(transport: transport)
        defer { client.close() }
        let extensionMetadata = try XCTUnwrap(ACPWireObject(metadata))
        let handshake = Task {
            try await client.initialize(
                info: .init(name: "test", version: "1", metadata: extensionMetadata), metadata: extensionMetadata)
        }
        let request = try transport.nextWrite()
        let params = try XCTUnwrap(request["params"] as? JSONRecord)
        let clientInfo = params["clientInfo"] as? JSONRecord
        XCTAssertEqual(ACPWireObject(try XCTUnwrap(params["_meta"] as? JSONRecord)), extensionMetadata)
        XCTAssertEqual(ACPWireObject(try XCTUnwrap(clientInfo?["_meta"] as? JSONRecord)), extensionMetadata)
        try transport.result(for: request, result)
        let negotiated = try await handshake.value
        XCTAssertEqual(negotiated.metadata, extensionMetadata)
        XCTAssertEqual(negotiated.agentInfo?.metadata, extensionMetadata)
        XCTAssertEqual(negotiated.authMethods.first?.metadata, extensionMetadata)
        XCTAssertEqual(negotiated.agentCapabilities.metadata, ACPWireObject(capabilityMetadata))
        XCTAssertEqual(client.initialization, negotiated)

        let syncTransport = TestTransport()
        let syncClient = ACPClient(transport: syncTransport)
        defer { syncClient.close() }
        let rawHandshake = Task.detached {
            try syncClient.initializeResponse(info: .init(name: "test", version: "1"), capabilities: [:])
        }
        try syncTransport.result(for: syncTransport.nextWrite(), result)
        let response = try await rawHandshake.value
        let wireMetadata = (response.resultRecord?["_meta"] as? JSONRecord).flatMap(ACPWireObject.init)
        XCTAssertEqual(wireMetadata, negotiated.metadata)
        XCTAssertEqual(syncClient.initialization, negotiated)
    }

    func testInitializeResponseMetadataAcceptsOnlyObjects() throws {
        XCTAssertNil(ACPInitializeResult(protocolVersion: 1).metadata)
        for metadata in [nil, NSNull(), ["bad"], "bad", true] as [Any?] {
            var record: JSONRecord = ["protocolVersion": 1]
            record["_meta"] = metadata
            let result = try XCTUnwrap(ACPInitializeResult.parse(record))
            XCTAssertNil(result.metadata)
        }
        let empty = try XCTUnwrap(ACPInitializeResult.parse(["protocolVersion": 1, "_meta": [:] as JSONRecord]))
        XCTAssertEqual(empty.metadata, ACPWireObject([:]))
    }

    func testPromptUsagePreservesThoughtTokensWithoutOtherCounts() throws {
        let response = try XCTUnwrap(
            ACPPromptResponse.parse(["stopReason": "end_turn", "usage": ["thoughtTokens": 21]]))
        XCTAssertEqual(response.usage?.thoughtTokens, 21)
        XCTAssertNil(response.usage?.totalTokens)
    }
}
