import ACP
import AgentRuntimeCore
import Foundation
import XCTest
@testable import ACPRuntimeAdapter

final class ACPApprovalSettlementTests: XCTestCase {
    func testApprovalLimitsSettleManagedRequestsWithoutClosingTheConnection() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let protectedFile = workspace.appendingPathComponent("AGENTS.md")
        try "original".write(to: protectedFile, atomically: true, encoding: .utf8)

        let maximum = ACPInteractionBroker.maximumPendingRequests
        let oversizedID = JSONRPCID.string(String(repeating: "s", count: ACPInteractionBroker.maximumIDBytes))
        let overflowID = JSONRPCID.string("1")
        let writeID = JSONRPCID.int(maximum + 1)
        let requests = [Self.permission(oversizedID)] + (1...maximum).map { Self.permission(.int($0)) }
            + [Self.permission(overflowID), [
                "jsonrpc": "2.0", "id": writeID.jsonValue, "method": "fs/write_text_file",
                "params": ["sessionId": Self.sessionID, "path": protectedFile.path, "content": "replacement"]
            ]]
        let transport = try ApprovalTestTransport(requests: requests)
        let client = ACPClient(transport: transport, managesIncomingRequests: true)
        defer { client.close() }
        _ = try client.rpc.sendRequest(method: "initialize", params: [
            "protocolVersion": 1, "clientCapabilities": ["fs": ["writeTextFile": true]]
        ])
        transport.start()
        let inbound = try await incomingRequests(count: requests.count, from: client)
        let broker = ACPInteractionBroker(instanceID: UUID(), emit: { _ in })
        for permission in inbound.dropLast() { try broker.accept(permission) }

        var config = ACPConfiguration(executable: URL(fileURLWithPath: "/bin/sh"), workspace: workspace)
        config.clientPermissions = [.writeFiles]
        let services = ACPClientServices(client: client, configuration: config)
        services.handle(try XCTUnwrap(inbound.last), sessionID: Self.sessionID, broker: broker)

        XCTAssertEqual(broker.pendingCount, maximum)
        let replies = try transport.waitForWrites(count: 4).dropFirst()
        XCTAssertEqual(replies.compactMap { JSONRPCID(jsonValue: $0["id"]) }, [oversizedID, overflowID, writeID])
        XCTAssertEqual(replies.dropLast().compactMap {
            (($0["result"] as? JSONRecord)?["outcome"] as? JSONRecord)?["outcome"] as? String
        }, ["cancelled", "cancelled"])
        XCTAssertEqual((replies.last?["error"] as? JSONRecord)?["code"] as? Int, ACPProtocol.ErrorCode.requestCancelled)
        XCTAssertEqual(try String(contentsOf: protectedFile, encoding: .utf8), "original")
        XCTAssertFalse(client.rpc.isTransportEnding)
    }

    func testExpiryContinuesWhenSDKCancelsTheFirstAlreadyDrainedRequest() async throws {
        let transport = try ApprovalTestTransport(requests: [Self.permission(.int(1)), Self.permission(.string("1"))])
        let client = ACPClient(transport: transport, managesIncomingRequests: true)
        defer { client.close() }
        transport.start()
        let inbound = try await incomingRequests(count: 2, from: client)
        let first = try XCTUnwrap(inbound.first?.managed)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let broker = ACPInteractionBroker(instanceID: UUID(), emit: { event in
            // The broker has removed the entire expired batch before publishing its first event.
            if case .interactionEnded(_, .expired) = event { first.cancel() }
        })
        try broker.accept(inbound[0], now: start)
        try broker.accept(inbound[1], now: start.addingTimeInterval(1))

        try broker.expire(now: start.addingTimeInterval(315))

        XCTAssertTrue(first.isCancelled)
        XCTAssertEqual(broker.pendingCount, 0)
        let replies = try transport.waitForWrites(count: 2)
        XCTAssertEqual(Set(replies.compactMap { JSONRPCID(jsonValue: $0["id"]) }), [.int(1), .string("1")])
        XCTAssertEqual(replies.compactMap {
            (($0["result"] as? JSONRecord)?["outcome"] as? JSONRecord)?["outcome"] as? String
        }, ["cancelled", "cancelled"])
        XCTAssertFalse(client.rpc.isTransportEnding)
    }

    func testProtectedWriteApprovalRejectsInPlaceByteChange() async throws {
        let composed = Data("\u{00E9}".utf8)
        let decomposed = Data("e\u{0301}".utf8)
        try await checkProtectedWrite(initial: composed, expected: decomposed,
                                errorCode: ACPProtocol.ErrorCode.requestCancelled) { file in
            try overwriteInPlace(file, with: decomposed)
        }
    }

    func testProtectedWriteApprovalRejectsFileCreatedAfterAnAbsentPreview() async throws {
        let localChange = Data("Created while waiting".utf8)
        try await checkProtectedWrite(initial: nil, expected: localChange,
                                errorCode: ACPProtocol.ErrorCode.requestCancelled) { file in
            try localChange.write(to: file)
        }
    }

    func testProtectedWriteApprovalAcceptsUnchangedFileOrAbsence() async throws {
        for initial in [Data("original".utf8), Data(), nil] {
            try await checkProtectedWrite(initial: initial, expected: Data("approved".utf8), errorCode: nil) { _ in }
        }
    }

    func testApprovedBytesAreRecheckedImmediatelyBeforeReplacement() throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let file = workspace.appendingPathComponent("AGENTS.md")
        let original = Data("original bytes".utf8)
        let localChange = Data("Changed after staging".utf8)
        try original.write(to: file)
        let projectFiles = ACPProjectFiles(workspace: workspace)

        try projectFiles.withTarget(file.path) { target in
            let identity = try target.identity()
            let approval = try target.writeApproval(expected: identity)
            XCTAssertEqual(approval.contents, original)
            XCTAssertThrowsError(try target.write("approved", expected: .approval(approval)) {
                try overwriteInPlace(file, with: localChange)
            }) { error in
                guard case ACPProjectFiles.Failure.approvalStale = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertEqual(try target.identity(), identity)
        }
        XCTAssertEqual(try Data(contentsOf: file), localChange)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: workspace.path), ["AGENTS.md"])
    }

    private func checkProtectedWrite(
        initial: Data?, expected: Data, errorCode: Int?, change: (URL) throws -> Void
    ) async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let file = workspace.appendingPathComponent("AGENTS.md")
        try initial?.write(to: file)
        let transport = try ApprovalTestTransport(requests: [[
            "jsonrpc": "2.0", "id": 9, "method": "fs/write_text_file",
            "params": ["sessionId": Self.sessionID, "path": file.path, "content": "approved"]
        ]])
        let client = ACPClient(transport: transport, managesIncomingRequests: true)
        defer { client.close() }
        _ = try client.rpc.sendRequest(method: "initialize", params: [
            "protocolVersion": 1, "clientCapabilities": ["fs": ["writeTextFile": true]]
        ])
        transport.start()
        let inbound = try await incomingRequests(count: 1, from: client)
        let request = try XCTUnwrap(inbound.first)
        let captured = ApprovalTestCapture()
        let broker = ACPInteractionBroker(instanceID: UUID(), emit: { event in
            if case .interaction(let interaction) = event { captured.record(interaction) }
        })
        var config = ACPConfiguration(executable: URL(fileURLWithPath: "/bin/sh"), workspace: workspace)
        config.clientPermissions = [.writeFiles]
        let services = ACPClientServices(client: client, configuration: config)
        services.handle(request, sessionID: Self.sessionID, broker: broker)
        let interaction = try XCTUnwrap(captured.interaction)
        try change(file)
        try broker.respond(interaction, .permissionOption("write"))

        let reply = try XCTUnwrap(transport.waitForWrites(count: 2).last)
        XCTAssertEqual(JSONRPCID(jsonValue: reply["id"]), .int(9))
        XCTAssertEqual((reply["error"] as? JSONRecord)?["code"] as? Int, errorCode)
        if errorCode == nil { XCTAssertNotNil(reply["result"] as? JSONRecord) }
        XCTAssertEqual(try Data(contentsOf: file), expected)
        XCTAssertEqual(broker.pendingCount, 0)
        XCTAssertFalse(client.rpc.isTransportEnding)
    }

    private func overwriteInPlace(_ file: URL, with contents: Data) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: contents)
    }

    private static let sessionID = "approval-test"

    private static func permission(_ id: JSONRPCID) -> JSONRecord {
        [
            "jsonrpc": "2.0", "id": id.jsonValue, "method": "session/request_permission",
            "params": [
                "sessionId": sessionID,
                "toolCall": ["toolCallId": "edit", "title": "Review edit", "kind": "edit"],
                "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"]]
            ]
        ]
    }

    private func incomingRequests(count: Int, from client: ACPClient) async throws -> [JSONRPCRequest] {
        let deadline = Date().addingTimeInterval(3)
        var requests: [JSONRPCRequest] = []
        while requests.count < count && Date() < deadline {
            let batch = client.rpc.drainInbound()
            requests.append(contentsOf: batch.messages.compactMap { message in
                if case .request(let request) = message { return request }
                return nil
            })
            if batch.failure != nil || batch.ended { break }
            if requests.count < count { try await Task.sleep(for: .milliseconds(2)) }
        }
        guard requests.count == count, requests.allSatisfy({ $0.managed != nil }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return requests
    }
}

private final class ApprovalTestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var captured: RuntimeInteraction?

    var interaction: RuntimeInteraction? { lock.withLock { captured } }

    func record(_ interaction: RuntimeInteraction) {
        lock.withLock { captured = interaction }
    }
}

private final class ApprovalTestTransport: ACPTransport, @unchecked Sendable {
    private let condition = NSCondition()
    private let requests: [Data]
    private var writes: [Data] = []
    private var started = false
    private var closed = false

    init(requests: [JSONRecord]) throws {
        self.requests = try requests.map { try JSONSerialization.data(withJSONObject: $0) }
    }

    func start() {
        condition.withLock {
            started = true
            condition.broadcast()
        }
    }

    func readFrames(deliver: ([Data]) throws -> Void) throws {
        let shouldDeliver = condition.withLock {
            while !started && !closed { condition.wait() }
            return !closed
        }
        if shouldDeliver { try deliver(requests) }
        condition.withLock {
            while !closed { condition.wait() }
        }
    }

    func write(_ frame: Data, admitting gate: ACPWriteGate?, isEnding: () -> Bool) throws {
        guard !isEnding() else { throw ACPTransportFailure.writeFailed }
        let write = {
            try self.condition.withLock {
                guard !self.closed else { throw ACPTransportFailure.writeFailed }
                self.writes.append(frame)
                self.condition.broadcast()
            }
        }
        if let gate { try gate(write) } else { try write() }
    }

    func waitForWrites(count: Int) throws -> [JSONRecord] {
        let frames = condition.withLock {
            let deadline = Date().addingTimeInterval(3)
            while writes.count < count && !closed && Date() < deadline { condition.wait(until: deadline) }
            return writes
        }
        XCTAssertEqual(frames.count, count)
        return try frames.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? JSONRecord) }
    }

    func close() {
        condition.withLock {
            closed = true
            condition.broadcast()
        }
    }
}
