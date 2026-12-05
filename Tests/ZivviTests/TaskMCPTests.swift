import AgentRuntimeCore
import Darwin
import Foundation
import OrchestrationCore
@testable import WorkspacePersistence
import XCTest
@testable import Zivvi

/// Exercises the same stdio relay consumed by an ACP client.
final class TaskMCPTestClient {
    let child = Process()
    let input = Pipe()
    let output = Pipe()
    var buffer = Data()
    var sequence = 0

    init(_ server: TaskMCPServer) throws {
        child.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        child.arguments = ["-U", server.socketPath]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        try output.fileHandleForWriting.close()
        try input.fileHandleForReading.close()
    }

    deinit {
        try? input.fileHandleForWriting.close()
        // The disposable test relay can outlive stdin EOF and SIGTERM while its socket is open.
        // Foundation monitors child exit. Teardown must not wait synchronously on an XCTest executor.
        if child.isRunning { _ = Darwin.kill(child.processIdentifier, SIGKILL) }
    }

    func send(_ method: String, _ params: [String: Any], id: Int?) throws {
        var json: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        json["id"] = id
        var data = try JSONSerialization.data(withJSONObject: json)
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    func request(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        sequence += 1
        try send(method, params, id: sequence)
        let handle = output.fileHandleForReading
        while buffer.firstIndex(of: 10) == nil {
            var readable = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&readable, 1, 5000) > 0 else { throw POSIXError(.ETIMEDOUT) }
            var bytes = [UInt8](repeating: 0, count: 8192)
            let n = read(handle.fileDescriptor, &bytes, bytes.count)
            guard n > 0 else { throw POSIXError(.ECONNRESET) }
            buffer.append(contentsOf: bytes.prefix(n))
        }
        let end = try XCTUnwrap(buffer.firstIndex(of: 10))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(buffer[..<end])) as? [String: Any])
        buffer.removeSubrange(...end)
        XCTAssertEqual(json["id"] as? Int, sequence)
        return json
    }

    func initialize(version: String = "2025-11-25") throws {
        let params: [String: Any] = ["protocolVersion": version, "clientInfo": ["name": "test", "version": "1"],
                                     "capabilities": [String: Any]()]
        let reply = try request("initialize", params)["result"] as? [String: Any]
        XCTAssertEqual(reply?["protocolVersion"] as? String, version)
        try send("notifications/initialized", [:], id: nil)
    }

    func tool(_ name: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
        try XCTUnwrap(request("tools/call", ["name": name, "arguments": args])["result"] as? [String: Any])
    }

    func value(_ name: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
        try XCTUnwrap(tool(name, args)["structuredContent"] as? [String: Any])
    }
}

private final class TaskMCPTestEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var collected = Set<TaskToolEvent>()
    func add(_ event: TaskToolEvent) { _ = lock.withLock { collected.insert(event) } }
    var events: Set<TaskToolEvent> { lock.withLock { collected } }
}

final class TaskMCPTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let store: SwiftDataWorkspaceStore
        let target: WorkContext
        let access: WorkAccess
        let server: TaskMCPServer
        let client: TaskMCPTestClient
        let events = TaskMCPTestEvents()

        init(root: URL) async throws {
            self.root = root
            store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("workspace.store"))
            let project = ProjectRecord(path: root.path)
            let session = SessionReference(projectID: project.id, runtimeID: "acp:test")
            target = .init(projectID: project.id, taskID: UUID())
            access = .init(agent: session.runtimeID, segment: session.activeHistorySegment, childID: nil, boundTo: target)
            var state = WorkspaceSnapshot()
            state.projects = [project]
            state.sessions = [session]
            state.preferences.acpAgents = [.init(id: session.runtimeID, name: "Synthetic", executablePath: "/unused")]
            state.revision = 1
            try await store.save(state)
            server = try TaskMCPServer(domain: store, access: access, onEvent: events.add)
            client = try TaskMCPTestClient(server)
        }
        var targetJSON: [String: String] { ["projectID": target.projectID.uuidString, "taskID": target.taskID.uuidString] }
        func request(_ revision: Int) -> [String: Any] {
            ["target": targetJSON, "operationID": UUID().uuidString, "expectedRevision": revision, "reason": "Requested by user"]
        }
        var create: [String: Any] {
            request(0).merging(["plan": ["title": "Deliver", "goal": "Verify"], "linkPurpose": "Primary work"]) { _, new in new }
        }
    }

    func testDiscoverySkillAndPermissionGatesOnActualStdio() async throws {
        let f = try await Fixture(root: makeStoreFixtureDirectory())
        defer { f.server.revoke() }
        XCTAssertEqual((try f.client.request("tools/list")["error"] as? [String: Any])?["code"] as? Int, -32002)
        try f.client.initialize()
        let listed = try XCTUnwrap((f.client.request("tools/list")["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(Set(listed.compactMap { $0["name"] as? String }), Set(TaskMCPTool.workspace.map(\.rawValue)))
        let skill = try XCTUnwrap((f.client.tool("task_management_skill")["content"] as? [[String: String]])?.first?["text"])
        XCTAssertTrue(skill.contains("name: task-management"))
        XCTAssertEqual(try f.client.value("task_context")["reason"] as? String, "forbidden")
        XCTAssertEqual(try f.client.value("task_create", f.create)["reason"] as? String, "forbidden")
        XCTAssertEqual(f.events.events, [.discovered, .skillRead])
        f.server.activate()
        let context = try f.client.value("task_context")
        XCTAssertEqual(context["target"] as? [String: String], f.targetJSON)
        XCTAssertEqual(context["revision"] as? Int, 0)
        let spoof = f.create.merging(["author": "localUser"]) { _, new in new }
        XCTAssertEqual(try f.client.value("task_create", spoof)["reason"] as? String, "invalidInput")
        let otherTarget = ["projectID": f.target.projectID.uuidString, "taskID": UUID().uuidString]
        XCTAssertEqual(try f.client.value("task_get", ["target": otherTarget])["reason"] as? String, "forbidden")
        let query = try await f.store.task(f.target, access: f.access)
        XCTAssertNil(query)
        f.server.revoke()
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.server.socketPath))
        XCTAssertThrowsError(try f.access.whileAuthorized {})
    }

    func testPhaseGrantCanReportAndLinkWithoutReadingSiblingOrAssessingAcceptance() async throws {
        let f = try await Fixture(root: makeStoreFixtureDirectory())
        defer { f.server.revoke() }
        try f.client.initialize()
        f.server.activate()
        let phaseID = UUID(), sibling = UUID()
        var create = f.create
        create["phases"] = [phaseID, sibling].map {
            ["id": $0.uuidString, "plan": ["title": "Check", "goal": "Verify", "requirement": "Human acceptance"]]
        }
        XCTAssertEqual(try f.client.value("task_create", create)["status"] as? String, "committed")
        let target = WorkContext(projectID: f.target.projectID, taskID: f.target.taskID, phaseID: phaseID)
        guard case let .agent(runtime, segment, child) = f.access.author else { return XCTFail("agent") }
        let access = WorkAccess(agent: runtime, segment: segment, childID: child, boundTo: target)
        let server = try TaskMCPServer(domain: f.store, access: access) { _ in }
        defer { server.revoke() }
        let client = try TaskMCPTestClient(server)
        try client.initialize()
        server.activate()
        let phase = f.targetJSON.merging(["phaseID": phaseID.uuidString]) { _, new in new }
        let other = f.targetJSON.merging(["phaseID": sibling.uuidString]) { _, new in new }
        let context = try client.value("task_context")
        XCTAssertEqual(context["target"] as? [String: String], phase)
        XCTAssertEqual(context["revision"] as? Int, 1)
        let snapshot = try client.value("task_get", ["target": phase])
        XCTAssertNotNil(snapshot["phase"])
        XCTAssertNil(snapshot["task"])
        for denied in [f.targetJSON, other] {
            XCTAssertEqual(try client.value("task_get", ["target": denied])["reason"] as? String, "forbidden")
        }
        for name in ["task_assess", "task_reopen"] {
            let response = try client.request("tools/call", ["name": name, "arguments": ["target": phase]])
            XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32602)
        }
        func write(_ revision: Int, _ extra: [String: Any] = [:]) -> [String: Any] {
            f.request(revision).merging(["target": phase]) { _, new in new }.merging(extra) { _, new in new }
        }
        let report = write(1, ["executionID": UUID().uuidString, "activity": "Checked result", "state": "succeeded"])
        XCTAssertEqual(try client.value("task_report_execution", report)["status"] as? String, "committed")
        XCTAssertEqual(try client.value("task_complete", write(2))["reason"] as? String, "acceptanceRequired")
        XCTAssertEqual(try client.value("task_link", write(2, ["purpose": "Work"]))["status"] as? String, "committed")
        let missing = write(3, ["executionID": UUID().uuidString, "activity": "Verify", "turnID": UUID().uuidString])
        XCTAssertEqual(try client.value("task_observe_execution", missing)["reason"] as? String, "historyUnavailable")
        let final = try await f.store.phase(target, access: access)
        XCTAssertEqual(final?.phase.facts.acceptance, .unverified)
        XCTAssertEqual(final?.phase.facts.executions.first?.reportedBy, access.author)
        XCTAssertEqual(final?.phase.facts.links.first?.anchor, .segment(segment))
        XCTAssertEqual(final?.revision, 3)
    }

    func testLegacyAndCurrentClientsRecoverTheSameCommittedReceipt() async throws {
        let f = try await Fixture(root: makeStoreFixtureDirectory())
        defer { f.server.revoke() }
        try f.client.initialize(version: "2024-11-05")
        f.server.activate()
        let command = f.create
        let response = try f.client.tool("task_create", command)
        XCTAssertNil(response["structuredContent"])
        let text = try XCTUnwrap((response["content"] as? [[String: String]])?.first?["text"])
        let legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(legacy["status"] as? String, "committed")

        let current = try TaskMCPTestClient(f.server)
        try current.initialize(version: "2025-06-18")
        let query: [String: Any] = ["target": f.targetJSON, "operationID": try XCTUnwrap(command["operationID"])]
        let recovered = try current.value("task_outcome", query)
        XCTAssertEqual(recovered["receipt"] as? NSDictionary, legacy["receipt"] as? NSDictionary)
    }

    func testBatchRevisionNegotiatesAnAvailableVersion() async throws {
        let f = try await Fixture(root: makeStoreFixtureDirectory())
        defer { f.server.revoke() }
        let parameters: [String: Any] = ["protocolVersion": "2025-03-26", "capabilities": [String: Any](),
                                         "clientInfo": ["name": "batch-client", "version": "1"]]
        let result = try XCTUnwrap(f.client.request("initialize", parameters)["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-11-25")
    }

    func testRateLimitIsSharedAcrossConnectionsWithReservedReceiptQueries() async throws {
        let f = try await Fixture(root: makeStoreFixtureDirectory())
        defer { f.server.revoke() }
        try f.client.initialize()
        f.server.activate()
        let command = f.create
        let created = try f.client.value("task_create", command)
        for _ in 1..<32 {
            XCTAssertEqual(try f.client.value("task_context")["revision"] as? Int, 1)
        }

        let other = try TaskMCPTestClient(f.server)
        try other.initialize()
        let start = f.request(1)
        let denied = try other.tool("task_start", start)
        XCTAssertEqual(denied["isError"] as? Bool, true)
        let limited = try XCTUnwrap(denied["structuredContent"] as? [String: Any])
        XCTAssertEqual(limited["status"] as? String, "rateLimited")
        let delay = try XCTUnwrap(limited["retryAfterMilliseconds"] as? Int)
        XCTAssertTrue((1...10000).contains(delay))
        let query: [String: Any] = ["target": f.targetJSON, "operationID": try XCTUnwrap(command["operationID"])]
        for _ in 0..<12 {
            let recovered = try other.value("task_outcome", query)
            XCTAssertEqual(recovered["receipt"] as? NSDictionary, created["receipt"] as? NSDictionary)
        }
        XCTAssertEqual(try f.client.value("task_outcome", query)["status"] as? String, "rateLimited")
        let state = try await f.store.task(f.target, access: f.access)
        XCTAssertEqual(state?.revision, 1)
        try await Task.sleep(for: .milliseconds(delay + 25))
        XCTAssertEqual(try other.value("task_start", start)["status"] as? String, "committed")
    }

    func testUnknownLostResponseAndConflictReturnOriginalScopedOutcome() async throws {
        let f = try await Fixture(root: makeStoreFixtureDirectory())
        defer { f.server.revoke() }
        try f.client.initialize()
        f.server.activate()
        let command = f.create
        let query: [String: Any] = ["target": f.targetJSON, "operationID": try XCTUnwrap(command["operationID"])]
        await f.store.setTaskCheckpoint { if $0 == .beforeSave { throw POSIXError(.EIO) } }
        XCTAssertEqual(try f.client.value("task_create", command)["status"] as? String, "unknown")
        XCTAssertEqual(try f.client.value("task_outcome", query)["status"] as? String, "notFound")
        XCTAssertFalse(f.events.events.contains(.committed))
        await f.store.setTaskCheckpoint { if $0 == .afterSave { throw POSIXError(.EIO) } }
        XCTAssertEqual(try f.client.value("task_create", command)["status"] as? String, "unknown")
        XCTAssertFalse(f.events.events.contains(.committed))
        await f.store.setTaskCheckpoint(nil)
        let receipt = try XCTUnwrap(try f.client.value("task_outcome", query)["receipt"] as? NSDictionary)
        XCTAssertFalse(f.events.events.contains(.committed), "Reading an older receipt does not prove this endpoint submitted it")
        XCTAssertEqual(try f.client.value("task_create", command)["receipt"] as? NSDictionary, receipt)
        XCTAssertTrue(f.events.events.contains(.committed))
        XCTAssertEqual(try f.client.value("task_start", f.request(0))["current"] as? Int, 1)
        let mismatch = command.merging(["reason": "Different"]) { _, new in new }
        XCTAssertEqual(try f.client.value("task_create", mismatch)["reason"] as? String, "operationMismatch")
        let state = try await f.store.task(f.target, access: f.access)
        XCTAssertEqual(state?.revision, 1)
        XCTAssertEqual(state?.facts.links.count, 1)
        XCTAssertEqual(state?.changes.first?.stamp.author, f.access.author)
    }
}
