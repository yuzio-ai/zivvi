import AgentRuntimeCore
@testable import OrchestrationCore
import WorkspacePersistence
import XCTest
@testable import Zivvi

@MainActor final class WorkHistoryNavigationTests: XCTestCase {
    func testColdArchivedNestedNavigationPagesPreciseMessageTurnAndDelegation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("nav.store")
        let store = try SwiftDataWorkspaceStore(url: url)
        let project = ProjectRecord(path: root.path)
        var session = SessionReference(projectID: project.id, runtimeID: "removed-agent")
        var state = WorkspaceSnapshot()
        state.projects = [project]
        state.sessions = [session]
        state.revision = 1
        try await store.save(state)
        let segment = session.activeHistorySegment
        let turn = RecordedTurnRecord(status: .completed)
        var rootRows: [HistoryWrite] = (0..<180).map { index in
            .init(sourceID: "m-\(index)", item: .init(id: "m-\(index)", kind: .assistant, text: "message \(index)"))
        }
        let absent = root.appendingPathComponent("missing.pdf")
        rootRows[12] = .init(sourceID: "m-12", item: .init(id: "m-12", kind: .user, text: "with attachment"),
                             files: [absent], projectDirectory: root, submissionID: UUID())
        try await store.commitHistory(.init(segment: segment, runtimeID: session.runtimeID, remoteSessionID: "root", messages: rootRows, turns: [turn]))
        var tool = RuntimeTool(id: "delegate", name: "delegate", state: .completed)
        tool.sessionReferences = ["leaf"]
        let delegate = HistoryWrite(sourceID: HistoryWrite.toolSourceID(tool.id), item: .init(id: "t", kind: .tool, tool: tool))
        for (id, parent, rows) in [("middle", "root", [delegate]), ("leaf", "middle", rootRows)] {
            try await store.commitHistory(.init(segment: segment, runtimeID: session.runtimeID, remoteSessionID: "root",
                                                child: .init(id: id, parentID: parent, title: "相同标题"), messages: rows))
        }
        session.archivedAt = Date()
        state.revision += 1
        state.sessions = [session]
        try await store.save(state)
        let cold = try SwiftDataWorkspaceStore(url: url)
        let reopened = try await cold.load()
        XCTAssertNotNil(reopened.sessions.first?.archivedAt)
        let location = WorkHistoryLocation(projectID: project.id, anchor: .session(session.id))
        let pinned = location.pinRoot(in: session)
        XCTAssertEqual(pinned.rootSegment, segment)
        var replaced = session
        replaced.activeSegmentID = UUID()
        do {
            _ = try await WorkHistorySlice.read(pinned, session: replaced, reader: cold, cursor: .before(40))
            XCTFail("An unavailable old segment cannot page into the replacement")
        } catch WorkHistoryIssue.missing {}
        let initial = try await WorkHistorySlice.read(location, session: session, reader: cold)
        XCTAssertEqual(initial.page.messages.first?.item.text, "message 140")
        let firstPage = try await cold.historyPage(segment, childID: nil, after: nil, limit: 20)
        let exact = firstPage.messages[12]
        let target = try await WorkHistorySlice.read(location.at(.message(exact.reference)), session: session, reader: cold)
        XCTAssertEqual(target.page.messages.first?.reference, exact.reference)
        XCTAssertTrue(target.earlier && target.later)
        XCTAssertTrue(target.page.partial)
        XCTAssertEqual(target.page.messages.first?.missingFiles.map(\.lastPathComponent), ["missing.pdf"])
        let previous = try await WorkHistorySlice.read(location, session: session, reader: cold, cursor: .before(exact.ordinal))
        XCTAssertEqual(previous.page.messages.last?.item.text, "message 11")
        let observed = try await WorkHistorySlice.read(location.at(.turn(.init(segment: segment, turnID: turn.id))), session: session, reader: cold)
        XCTAssertEqual(observed.turn?.record.id, turn.id)
        XCTAssertTrue(observed.page.messages.isEmpty)
        let middle = try XCTUnwrap(initial.family.descendants(of: .segment(segment)).first)
        let leaf = try XCTUnwrap(initial.family.descendants(of: .child(segment, middle.id)).first)
        let child = try await WorkHistorySlice.read(location.at(.child(segment, leaf.id)), session: session, reader: cold)
        let parent = try await child.delegation(in: cold)
        guard case .message(let ref) = parent else { return XCTFail("Expected exact delegation") }
        XCTAssertEqual(ref.childID, middle.id)
        let parentSlice = try await WorkHistorySlice.read(location.at(.message(ref)), session: session, reader: cold)
        XCTAssertEqual(parentSlice.page.messages.first?.item.tool?.id, tool.id)
        XCTAssertEqual(parentSlice.family.parent(of: middle.id), .segment(segment))
        do {
            let wrong = HistoryMessageReference(segment: segment, childID: leaf.id, messageID: exact.reference.messageID)
            _ = try await WorkHistorySlice.read(location.at(.message(wrong)), session: session, reader: cold)
            XCTFail("Wrong scope must never fall back")
        } catch WorkHistoryIssue.exactMissing {}
        do {
            _ = try await WorkHistorySlice.read(.init(projectID: UUID(), anchor: .session(session.id)), session: session, reader: cold)
            XCTFail("Wrong project")
        } catch WorkHistoryIssue.missing {}
        do {
            _ = try await WorkHistorySlice.read(location, session: session, reader: nil)
            XCTFail("Unavailable reader")
        } catch WorkHistoryIssue.failed {}
    }

    func testParentEdgesRejectOrphansCyclesAndWrongBindings() {
        let segment = HistorySegment(sessionID: UUID(), segmentID: UUID())
        func child(_ id: String, _ parent: String, runtime: String = "A") -> HistoryChild {
            .init(segment: segment, id: UUID(), source: .init(id: id, parentID: parent, title: "same"),
                  runtimeID: runtime, remoteSessionID: "root")
        }
        let first = child("a", "b"), second = child("b", "a"), orphan = child("c", "unknown")
        let other = child("b", "root", runtime: "B")
        let family = HistoryFamily(segment: segment, children: [first, second, orphan, other])
        for node in [first, second, orphan] { XCTAssertNil(family.parent(of: node.id)) }
        XCTAssertEqual(family.parent(of: other.id), .segment(segment))
    }

    func testExplicitContextAndTabReturnPreserveStateAcrossCompetingSelections() throws {
        let dashboard = try TaskDashboardScenario.parallel.model()
        let session = TaskDashboardScenario.session
        let relations = dashboard.relations(projectID: session.projectID, anchor: .session(session.id), current: nil)
        XCTAssertEqual(relations.count, 2)
        let selected = relations[1].id
        XCTAssertFalse(relations.contains { $0.current })
        let leaf = WorkAnchor.child(session.activeHistorySegment, UUID())
        let inherited = dashboard.relations(projectID: session.projectID, anchor: leaf, current: nil,
                                            ancestors: [.segment(session.activeHistorySegment)])
        XCTAssertEqual(Set(inherited.map(\.id)), Set(relations.map(\.id)))
        XCTAssertTrue(inherited.allSatisfy { !$0.current })
        let execution = try XCTUnwrap(dashboard.records[0].phases[1].facts.executions.first)
        let record = TaskDashboardModel.ExecutionLocation(context: selected, id: execution.id)
        dashboard.showExecution(record)
        XCTAssertTrue(dashboard.expandedExecutions.contains(record))
        let marked = dashboard.relations(projectID: session.projectID, anchor: .session(session.id), current: selected)
        XCTAssertEqual(marked.filter(\.current).map(\.id), [selected])
        XCTAssertTrue(dashboard.relations(projectID: session.projectID, anchor: .child(session.activeHistorySegment, UUID()), current: nil).isEmpty)
        let tabs = WorkbenchTabsModel()
        dashboard.search = "验证"
        dashboard.grouping = .project
        dashboard.collapsed.insert(.project(session.projectID))
        dashboard.reveal(selected)
        let history = WorkHistoryLocation(projectID: session.projectID, anchor: .segment(session.activeHistorySegment), origin: selected)
        tabs.openTasks()
        tabs.openHistory(history)
        tabs.openHistory(history)
        tabs.syncActiveConversation(UUID())
        XCTAssertEqual(tabs.centralTabs, [.tasks, .session(session.id)])
        XCTAssertEqual(tabs.activeHistory, history)
        XCTAssertTrue(tabs.browsingSavedWork)
        let obsolete = tabs.navigationRevision
        XCTAssertNotNil(dashboard.phaseJump)
        dashboard.detailPositions[selected.taskID] = 411.5
        dashboard.reveal(selected, restoring: true)
        XCTAssertNil(dashboard.phaseJump)
        XCTAssertEqual(dashboard.detailPositions[selected.taskID], 411.5)
        tabs.openTasks()
        tabs.openHistory(history, ifCurrent: obsolete)
        tabs.syncActiveConversation(session.id)
        XCTAssertEqual(tabs.activeDestination, .tasks)
        XCTAssertEqual(dashboard.selectedContext, selected)
        XCTAssertEqual(dashboard.phaseExpansion[selected], true)
        XCTAssertEqual(dashboard.search, "验证")
        XCTAssertTrue(dashboard.collapsed.contains(.project(session.projectID)))
        tabs.openConversation(session.id)
        XCTAssertFalse(tabs.browsingSavedWork)
    }
}
