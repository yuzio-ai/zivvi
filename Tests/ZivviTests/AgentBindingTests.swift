import Foundation
import XCTest
import AgentRuntimeCore
@testable import OrchestrationCore

private actor AgentBindingStore: WorkspaceStore {
    var snapshot: WorkspaceSnapshot
    init(snapshot: WorkspaceSnapshot) { self.snapshot = snapshot }
    func load() -> WorkspaceSnapshot { snapshot }
    func save(_ next: WorkspaceSnapshot) { snapshot = next }
}

@MainActor final class AgentBindingTests: XCTestCase {
    func testChangingWorktreeUsesAnEnabledDefaultAndPreservesBoundSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let tree = root.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = ProjectRecord(path: root.path)
        let disabled = RuntimeAgentProfile(id: "acp:old", name: "Old", executablePath: "/unused", enabled: false)
        let first = RuntimeAgentProfile(id: "acp:first", name: "First", executablePath: "/unused")
        let preferred = RuntimeAgentProfile(id: "acp:preferred", name: "Preferred", executablePath: "/unused")
        var original = SessionReference(projectID: project.id, runtimeID: disabled.id)
        original.runtimeSessionID = "bound"
        original.draft = "Carry the draft"
        original.draftFiles = [root.appendingPathComponent("notes.md")]
        var snapshot = WorkspaceSnapshot()
        snapshot.projects = [project]
        snapshot.sessions = [original]
        snapshot.selectedSessionID = original.id
        snapshot.preferences.acpAgents = [disabled]
        let store = AgentBindingStore(snapshot: snapshot)
        let workspace = WorkspaceController(store: store) { _, _ in FakeRuntime() }
        await workspace.start()
        let unavailable = await workspace.chooseWorkingDirectory(worktree: tree.path, for: original.id)
        XCTAssertFalse(unavailable)
        XCTAssertEqual(workspace.state.sessions.map(\.id), [original.id])
        XCTAssertEqual(workspace.selected?.id, original.id)
        for agents in [[disabled, first], [first, preferred]] {
            workspace.setACPAgents(agents)
            workspace.setDefaultRuntimeID(preferred.id)
            await workspace.select(original.id)
            let changed = await workspace.chooseWorkingDirectory(worktree: tree.path, for: original.id)
            XCTAssertTrue(changed)
            XCTAssertEqual(workspace.selected?.runtimeID, agents.last?.id)
            XCTAssertEqual(workspace.selected?.draftFiles, original.draftFiles)
            XCTAssertEqual(workspace.selected?.draft, original.draft)
            XCTAssertEqual(workspace.state.sessions.first?.runtimeID, disabled.id)
            XCTAssertEqual(workspace.state.sessions.first?.runtimeSessionID, "bound")
            XCTAssertEqual(workspace.state.sessions.first?.draft, original.draft)
        }
    }

    func testUnavailableDraftAgentCanBeReplacedByTheOnlyEnabledAgent() async throws {
        let project = ProjectRecord(path: FileManager.default.temporaryDirectory.path)
        var draft = SessionReference(projectID: project.id, runtimeID: "acp:removed")
        draft.draft = "Keep typing"
        draft.draftFiles = [URL(fileURLWithPath: "/tmp/notes.txt")]
        var snapshot = WorkspaceSnapshot()
        snapshot.projects = [project]
        snapshot.sessions = [draft]
        snapshot.selectedSessionID = draft.id
        let agent = RuntimeAgentProfile.antigravityPreset()
        snapshot.preferences.acpAgents = [agent]
        let store = AgentBindingStore(snapshot: snapshot)
        var launched: [String] = []
        let workspace = WorkspaceController(store: store) { _, ref in
            launched.append(ref.runtimeID)
            return FakeRuntime()
        }
        await workspace.start()
        XCTAssertTrue(workspace.canSwitchDraftAgent(for: draft))
        XCTAssertEqual(workspace.selected?.runtimeID, draft.runtimeID)
        let switched = await workspace.setSessionRuntime(agent.id, for: draft.id)
        XCTAssertTrue(switched)
        XCTAssertEqual(workspace.selected?.draftFiles, draft.draftFiles)
        XCTAssertEqual(workspace.selected?.draft, draft.draft)
        await workspace.send(draft.id, submitted: .init(text: "Continue"))
        XCTAssertEqual(launched, [agent.id])
        _ = await workspace.disconnectAll()
    }

    func testNewSessionRequiresEnabledAgentAndRetainsOriginalBinding() async throws {
        let store = AgentBindingStore(snapshot: .init())
        let workspace = WorkspaceController(store: store) { _, _ in FakeRuntime() }
        await workspace.start()
        let added = await workspace.addProject(FileManager.default.temporaryDirectory)
        let project = try XCTUnwrap(added)
        let empty = await workspace.createSession(in: project)
        XCTAssertNil(empty)
        XCTAssertTrue(workspace.state.sessions.isEmpty)
        var first = RuntimeAgentProfile(id: "acp:first", name: "First", executablePath: "/unused")
        let second = RuntimeAgentProfile(id: "older-custom-agent", name: "Second", executablePath: "/unused")
        workspace.setACPAgents([first, second])
        XCTAssertEqual(workspace.defaultRuntimeID, first.id)
        workspace.setDefaultRuntimeID(second.id)
        XCTAssertEqual(workspace.defaultRuntimeID, second.id)
        _ = await workspace.createSession(in: project, runtimeID: first.id)
        workspace.setDefaultRuntimeID(first.id)
        first.enabled = false
        workspace.setACPAgents([first, second])
        XCTAssertEqual(workspace.defaultRuntimeID, second.id)
        XCTAssertEqual(workspace.selected?.runtimeID, first.id)
    }
}
