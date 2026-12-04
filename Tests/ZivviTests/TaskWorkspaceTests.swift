import AgentRuntimeCore
import Foundation
@testable import OrchestrationCore
@testable import WorkspacePersistence
import XCTest

final class TaskWorkspaceTests: XCTestCase {
    private struct Fixture {
        let store: SwiftDataWorkspaceStore
        let url: URL
        let session: SessionReference
        let second: SessionReference
        let user: WorkAccess
        let task: WorkContext
        var workspace: WorkspaceSnapshot
        var segment: HistorySegment { session.activeHistorySegment }

        init(root: URL) async throws {
            url = root.appendingPathComponent("workspace.store")
            store = try SwiftDataWorkspaceStore(url: url)
            let project = ProjectRecord(path: root.path)
            task = .init(projectID: project.id, taskID: UUID())
            user = .init(userIn: project.id)
            session = .init(projectID: project.id, runtimeID: "acp:first")
            second = .init(projectID: project.id, runtimeID: "acp:second")
            workspace = .init()
            workspace.projects = [project]
            workspace.sessions = [session, second]
            workspace.preferences.acpAgents = [session, second].map { .init(id: $0.runtimeID, name: "Synthetic", executablePath: "/unused") }
            workspace.revision = 1
            try await store.save(workspace)
        }
        func phase(_ id: UUID) -> WorkContext { .init(projectID: task.projectID, taskID: task.taskID, phaseID: id) }
        func agent(_ session: SessionReference, target: WorkContext? = nil) -> WorkAccess {
            .init(agent: session.runtimeID, segment: session.activeHistorySegment, childID: nil, boundTo: target ?? task)
        }
        func request(_ cmd: WorkCommand, _ revision: Int, _ target: WorkContext? = nil, id: UUID = UUID()) -> WorkRequest {
            .init(cmd, target: target ?? task, expectedRevision: revision, operationID: id, reason: "Test confirmation")
        }
        func write(_ cmd: WorkCommand, _ revision: Int, _ target: WorkContext? = nil, as access: WorkAccess? = nil) async -> WorkOutcome {
            await store.submit(request(cmd, revision, target), access: access ?? user)
        }
        func snapshot() async throws -> WorkTask {
            let result = try await store.task(task, access: user)
            return try XCTUnwrap(result)
        }
    }

    private let simple = WorkCommand.create(.init("Same title", goal: "Verify work"), phases: [], links: [])

    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return try await Fixture(root: root)
    }

    @discardableResult private func accepted(_ result: WorkOutcome, _ revision: Int, file: StaticString = #filePath, line: UInt = #line) throws -> WorkReceipt {
        guard case let .committed(receipt) = result else {
            XCTFail("Expected commit at revision \(revision), got \(result)", file: file, line: line)
            throw WorkRefusal.invalidTransition
        }
        XCTAssertEqual(receipt.revision, revision, file: file, line: line)
        return receipt
    }
    private func equal<T: Equatable>(_ value: T, _ expected: T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(value, expected, file: file, line: line)
    }

    func testOptionalTaskAndZeroPhaseZeroSessionExplicitCompletion() async throws {
        let f = try await fixture()
        equal(try await f.store.tasks(access: f.user).count, 0)
        try accepted(await f.write(simple, 0), 1)
        let fresh = try await f.snapshot()
        XCTAssertNil(fresh.progress)
        XCTAssertTrue(fresh.facts.links.isEmpty)
        equal(await f.write(.resume, 1), .rejected(.invalidTransition))
        try accepted(await f.write(.complete, 1), 2)
        let done = try await f.snapshot()
        equal(done.state, .completed)
        equal(done.facts.acceptance, .unverified)
        equal(done.changes.last?.stamp.author, .localUser)
        try accepted(await f.write(.archive, 2), 3)
        equal(await f.write(.reopen, 3), .rejected(.invalidTransition))
        try accepted(await f.write(.unarchive, 3), 4)
        try accepted(await f.write(.reopen, 4), 5)
        try accepted(await f.write(.cancel, 5), 6)
        try accepted(await f.write(.reopen, 6), 7)
    }

    func testParallelPlanAndManyToManyWorkLinksWithoutImplicitContext() async throws {
        let f = try await fixture()
        let a = WorkPhaseSeed(id: UUID(), plan: .init("A", goal: "First"))
        let b = WorkPhaseSeed(id: UUID(), plan: .init("B", goal: "Second"))
        let link = WorkLink(.session(f.session.id), purpose: "Review")
        try accepted(await f.write(.create(.init("T", goal: "G"), phases: [a,b], links: [link]), 0), 1)
        let other = WorkContext(projectID: f.task.projectID, taskID: UUID())
        try accepted(await f.write(simple, 0, other), 1)
        try accepted(await f.write(.link(link), 1, other), 2)
        try accepted(await f.write(.link(link), 1, f.phase(a.id)), 2)
        try accepted(await f.write(.link(link), 2, f.phase(b.id)), 3)
        try accepted(await f.write(.link(.init(.session(f.second.id), purpose: "Execution")), 3, f.phase(a.id)), 4)
        try accepted(await f.write(.start, 4, f.phase(a.id)), 5)
        try accepted(await f.write(.start, 5, f.phase(b.id)), 6)
        let parallel = try await f.snapshot()
        equal(parallel.activePhases.map(\.id), [a.id,b.id])
        equal(parallel.progress?.required, 2)
        equal(await f.write(.complete, 6), .rejected(.unfinishedPhases))
        try accepted(await f.write(.reorder([b.id,a.id]), 6), 7)
        equal(await f.write(.reorder([a.id,a.id]), 7), .rejected(.invalidInput))
        try accepted(await f.write(.skip, 7, f.phase(a.id)), 8)
        try accepted(await f.write(.cancel, 8, f.phase(b.id)), 9)
        let empty = try await f.snapshot()
        XCTAssertNil(empty.progress)
        equal(empty.phases.map(\.facts.acceptance), [.unverified,.unverified])
        try accepted(await f.write(.complete, 9), 10)
        try accepted(await f.write(.reopen, 10, f.phase(b.id)), 11)
        let reopened = try await f.snapshot()
        equal(reopened.state, .active)
        equal(reopened.progress?.required, 1)
        XCTAssertTrue(reopened.changes.contains { $0.kind == .command(.complete) })
        equal(try WorkTaskFixtures.snapshot(parallel: true).activePhases.count, 2)
        XCTAssertNil(try WorkTaskFixtures.snapshot(parallel: false).progress)
    }

    func testConcurrentAgentsRetryAfterConflictAndGrantChecks() async throws {
        var f = try await fixture()
        let initial = f.request(simple, 0)
        let original = try accepted(await f.store.submit(initial, access: f.user), 1)
        let peer = try SwiftDataWorkspaceStore(url: f.url)
        equal(await peer.submit(initial, access: f.user), .committed(original))
        equal(await f.store.submit(f.request(.start, 0, id: initial.operationID), access: f.user), .rejected(.operationMismatch))
        let first = f.agent(f.session), second = f.agent(f.second)
        let reqA = f.request(.decide("A"), 1), reqB = f.request(.decide("B"), 1)
        let store = f.store
        async let a = store.submit(reqA, access: first)
        async let b = peer.submit(reqB, access: second)
        let results = await [a,b]
        equal(results.filter { $0 == .conflict(current: 2) }.count, 1)
        let retry = results[0] == .conflict(current: 2) ? (reqA, first) : (reqB, second)
        try accepted(await f.write(retry.0.command, 2, as: retry.1), 3)
        equal(try await f.snapshot().changes.count, 3)
        equal(await f.write(.delete, 3, as: first), .rejected(.forbidden))
        equal(await f.write(.link(.init(.session(f.second.id), purpose: "Other")), 3, as: first), .rejected(.forbidden))
        let seed = WorkPhaseSeed(id: UUID(), plan: .init("A", goal: "B"))
        try accepted(await f.write(.addPhase(seed), 3), 4)
        let scoped = f.agent(f.session, target: f.phase(seed.id))
        equal(await f.write(.start, 4, as: scoped), .rejected(.forbidden))
        do { _ = try await peer.task(f.task, access: scoped); XCTFail("Exposed task-wide information") } catch WorkRefusal.forbidden {}
        let view = try await peer.phase(f.phase(seed.id), access: scoped)
        equal(view?.revision, 4)
        try accepted(await f.write(.start, 4, f.phase(seed.id), as: scoped), 5)
        f.workspace.preferences.acpAgents = []
        f.workspace.revision += 1
        try await f.store.save(f.workspace)
        equal(await peer.submit(f.request(.complete, 5, f.phase(seed.id)), access: scoped), .rejected(.forbidden))
        equal(try await f.snapshot().revision, 5)
    }

    func testRevokedHandleAndStableRefusalsAcrossRestart() async throws {
        let f = try await fixture()
        try accepted(await f.write(simple, 0), 1)
        let agent = f.agent(f.session)
        let invalid = f.request(.resume, 1)
        equal(await f.store.submit(invalid, access: agent), .rejected(.invalidTransition))
        let fresh = try SwiftDataWorkspaceStore(url: f.url)
        equal(try await fresh.outcome(for: invalid.operationID, target: f.task, access: agent), .rejected(.invalidTransition))
        let stale = f.request(.start, 0)
        equal(await fresh.submit(stale, access: agent), .conflict(current: 1))
        try accepted(await f.write(.start, 1, as: agent), 2)
        equal(await fresh.submit(stale, access: agent), .conflict(current: 1))
        equal(await fresh.submit(f.request(.pause, 2, id: stale.operationID), access: agent), .rejected(.operationMismatch))
        agent.revoke()
        equal(await fresh.submit(invalid, access: agent), .rejected(.forbidden))
        do { _ = try await fresh.task(f.task, access: agent); XCTFail("Revoked handle") } catch WorkRefusal.forbidden {}
        equal(try await f.snapshot().revision, 2)
    }

    func testTurnObservationPauseBackfillAndFailedAcceptance() async throws {
        let f = try await fixture()
        let phase = WorkPhaseSeed(id: UUID(), plan: .init("Review", goal: "Review candidate", requirement: "Review passes"))
        let p = f.phase(phase.id)
        try accepted(await f.write(.create(.init("Release", goal: "Ship", requirement: "Approve"), phases: [phase], links: []), 0), 1)
        try accepted(await f.write(.start, 1), 2)
        try accepted(await f.write(.pause, 2), 3)
        let id = UUID()
        let turn = HistoryTurnReference(segment: f.segment, turnID: id)
        let finished = RecordedTurnRecord(id: id, endedAt: Date(), status: .completed)
        try await f.store.commitHistory(.init(segment: f.segment, runtimeID: f.session.runtimeID, remoteSessionID: nil, turns: [finished]))
        equal(try await f.snapshot().revision, 3)
        let exec = UUID()
        try accepted(await f.write(.observeExecution(id: exec, activity: "Review", turn: turn), 3, p, as: f.agent(f.session)), 4)
        equal(try await f.snapshot().phases[0].facts.executions.first?.state, .succeeded)
        equal(await f.write(.reportExecution(id: UUID(), activity: "Run", state: .running), 4, p), .rejected(.invalidTransition))
        try accepted(await f.write(.assess(passed: false, coverage: "Review found changes", evidence: [.turn(turn)]), 4, p), 5)
        try accepted(await f.write(.resume, 5), 6)
        equal(await f.write(.complete, 6, p), .rejected(.acceptanceRequired))
        equal(await f.write(.assess(passed: true, coverage: "Self report", evidence: []), 6, p, as: f.agent(f.session)), .rejected(.forbidden))
        try accepted(await f.write(.assess(passed: true, coverage: "Human recheck", evidence: [.turn(turn)]), 6, p), 7)
        try accepted(await f.write(.complete, 7, p), 8)
        equal(try await f.snapshot().state, .active)
        equal(await f.write(.complete, 8), .rejected(.acceptanceRequired))
        try accepted(await f.write(.assess(passed: true, coverage: "User accepted", evidence: []), 8), 9)
        try accepted(await f.write(.complete, 9), 10)
        try accepted(await f.write(.invalidate, 10, p), 11)
        let invalid = try await f.snapshot()
        equal(invalid.state, .active)
        equal(invalid.phases[0].state, .planned)
        equal(invalid.phases[0].facts.acceptance, .invalidated)
        equal(invalid.changes.compactMap(\.assessment).count, 3)
        try accepted(await f.write(.edit(.init("Review", goal: "New scope")), 11, p), 12)
        try accepted(await f.write(.complete, 12, p), 13)
    }

    func testAtomicFailureUnknownResponseAndDeletionTombstone() async throws {
        let f = try await fixture()
        let request = f.request(simple, 0)
        await f.store.setTaskCheckpoint { if $0 == .beforeSave { throw CocoaError(.fileWriteOutOfSpace) } }
        equal(await f.store.submit(request, access: f.user), .unknown)
        let cold = try SwiftDataWorkspaceStore(url: f.url)
        equal(try await cold.task(f.task, access: f.user), nil)
        equal(try await cold.receipt(for: request.operationID, target: f.task, access: f.user), nil)
        await cold.setTaskCheckpoint { if $0 == .afterSave { throw CocoaError(.userCancelled) } }
        equal(await cold.submit(request, access: f.user), .unknown)
        let recovered = try SwiftDataWorkspaceStore(url: f.url)
        let receipt = try await recovered.receipt(for: request.operationID, target: f.task, access: f.user)
        let original = try XCTUnwrap(receipt)
        equal(await recovered.submit(request, access: f.user), .committed(original))
        try accepted(await recovered.submit(f.request(.delete, 1), access: f.user), 2)
        equal(try await recovered.task(f.task, access: f.user), nil)
        equal(await recovered.submit(request, access: f.user), .committed(original))
        equal(await recovered.submit(f.request(simple, 0), access: f.user), .rejected(.identityInUse))
        equal(try await recovered.tasks(access: f.user), [])
    }

    func testScopedHistoryContentChangesAndSessionDeletionInvalidateCompletedWork() async throws {
        var f = try await fixture()
        let child = HistoryChildSource(id: "worker", parentID: "root", title: nil)
        func batch(_ text: String) -> HistoryBatch {
            .init(segment: f.segment, runtimeID: f.session.runtimeID, remoteSessionID: "root", child: child,
                  messages: [.init(sourceID: "result", item: .init(id: "result", kind: .assistant, text: text))])
        }
        try await f.store.commitHistory(batch("first report"))
        let children = try await f.store.historyChildren(f.segment)
        let childID = try XCTUnwrap(children.first?.id)
        let page = try await f.store.historyPage(f.segment, childID: childID, after: nil, limit: 1)
        let ref = try XCTUnwrap(page.messages.first?.reference)
        let phase = WorkPhaseSeed(id: UUID(), plan: .init("Acceptance", goal: "Check", requirement: "Inspect report", candidate: "c1"))
        let p = f.phase(phase.id)
        let bad = WorkAnchor.message(.init(segment: f.segment, childID: nil, messageID: ref.messageID))
        equal(await f.write(.create(.init("T", goal: "G"), phases: [phase], links: [.init(bad, purpose: "Bad")]), 0),
              .rejected(.historyUnavailable))
        try accepted(await f.write(.create(.init("T", goal: "G"), phases: [phase], links: []), 0), 1)
        try accepted(await f.write(.link(.init(.child(f.segment, childID), purpose: "Delegation")), 1, p), 2)
        let assess = WorkCommand.assess(passed: true, coverage: "Human reviewed retained text", evidence: [.message(ref)])
        try accepted(await f.write(assess, 2, p), 3)
        try accepted(await f.write(.complete, 3, p), 4)
        try accepted(await f.write(.complete, 4), 5)
        try await f.store.commitHistory(batch("changed report"))
        let corrected = try await f.snapshot()
        equal(corrected.revision, 6)
        equal(corrected.state, .active)
        equal(corrected.phases.first?.facts.acceptance, .invalidated)
        equal(corrected.changes.last?.stamp.author, .historyStore)
        try accepted(await f.write(assess, 6, p), 7)
        try accepted(await f.write(.complete, 7, p), 8)
        try accepted(await f.write(.complete, 8), 9)
        f.workspace.preferences.acpAgents = []
        f.workspace.revision += 1
        try await f.store.save(f.workspace)
        equal(try await f.snapshot().state, .completed)
        let offline = try SwiftDataWorkspaceStore(url: f.url)
        equal(try await offline.historyMessage(ref)?.item.text, "changed report")
        let removedID = f.session.id
        f.workspace.sessions.removeAll { $0.id == removedID }
        f.workspace.revision += 1
        try await f.store.save(f.workspace)
        let removed = try await f.snapshot()
        equal(removed.revision, 10)
        equal(removed.state, .active)
        equal(removed.phases[0].facts.acceptance, .invalidated)
        XCTAssertTrue(removed.unavailable.contains(.message(ref)))
        equal(try await offline.historyMessage(ref)?.reference, nil)
        do { try await f.store.commitHistory(batch("late")); XCTFail("Deleted stream accepted late data") } catch {}
    }

    func testProjectDeletionRequiresExactTaskVersionsAndTaskDeletionKeepsHistory() async throws {
        var f = try await fixture()
        let msg = HistoryWrite(sourceID: "one", item: .init(id: "one", kind: .assistant, text: "retained"))
        try await f.store.commitHistory(.init(segment: f.segment, runtimeID: f.session.runtimeID, remoteSessionID: nil, messages: [msg]))
        let req = f.request(simple, 0)
        try accepted(await f.store.submit(req, access: f.user), 1)
        let revisions = try await f.store.taskRevisions(in: f.task.projectID)
        let stale = ProjectDeletionSummary(id: f.task.projectID, name: "P", path: "", sessionCount: 2, taskRevisions: revisions, draftCount: 0)
        try accepted(await f.write(.start, 1), 2)
        f.workspace.sessions = []
        f.workspace.projects = []
        f.workspace.revision += 1
        do { try await f.store.save(f.workspace, confirming: stale); XCTFail("Stale consent") } catch ProjectDeletionConflict.changed {}
        do { try await f.store.save(f.workspace); XCTFail("Unconfirmed cascade") } catch ProjectDeletionConflict.changed {}
        equal(try await f.snapshot().revision, 2)
        try accepted(await f.write(.delete, 2), 3)
        equal(try await f.store.historyPage(f.segment, childID: nil, after: nil, limit: 8).messages.count, 1)
        let other = WorkContext(projectID: f.task.projectID, taskID: UUID())
        try accepted(await f.write(simple, 0, other), 1)
        let approved = ProjectDeletionSummary(id: f.task.projectID, name: "P", path: "", sessionCount: 2,
                                              taskRevisions: [other.taskID: 1], draftCount: 0)
        try await f.store.save(f.workspace, confirming: approved)
        equal(try await f.store.taskRevisions(in: other.projectID), [:])
        equal(await f.store.submit(req, access: f.user), .rejected(.forbidden))
        equal(try await f.store.historyPage(f.segment, childID: nil, after: nil, limit: 8).messages.count, 0)
    }

    func testExecutionOwnershipAttentionAndLateSettlement() async throws {
        let f = try await fixture()
        try accepted(await f.write(simple, 0), 1)
        let exec = UUID(), blocker = UUID()
        let agent = f.agent(f.session)
        try accepted(await f.write(.reportExecution(id: exec, activity: "Inspect", state: .queued), 1, as: agent), 2)
        try accepted(await f.write(.reportExecution(id: exec, activity: "Inspect", state: .running), 2, as: agent), 3)
        try accepted(await f.write(.block(id: blocker, issue: "Decision"), 3, as: agent), 4)
        equal(try await f.snapshot().attention, [.running,.blocked])
        equal(await f.write(.resolve(blocker), 4, as: f.agent(f.second)), .rejected(.forbidden))
        try accepted(await f.write(.resolve(blocker), 4), 5)
        try accepted(await f.write(.cancel, 5), 6)
        try accepted(await f.write(.archive, 6), 7)
        equal(await f.write(.reportExecution(id: exec, activity: "Inspect", state: .succeeded), 7, as: f.agent(f.second)), .rejected(.forbidden))
        try accepted(await f.write(.reportExecution(id: exec, activity: "Inspect", state: .unknown), 7, as: agent), 8)
        try accepted(await f.write(.reportExecution(id: exec, activity: "Inspect", state: .failed), 8, as: agent), 9)
        equal(await f.write(.reportExecution(id: exec, activity: "Inspect", state: .succeeded), 9, as: agent), .rejected(.invalidTransition))
        let final = try await f.snapshot()
        equal(final.state, .cancelled)
        XCTAssertTrue(final.archived)
        equal(final.facts.executions.first?.reportedBy, agent.author)
    }

    func testHumanCanReconcileReportedExecutionAfterAgentRemovalWithoutImpersonation() async throws {
        var f = try await fixture()
        let agent = f.agent(f.session)
        try accepted(await f.write(simple, 0), 1)
        let activity = UUID()
        try accepted(await f.write(.reportExecution(id: activity, activity: "Import", state: .running), 1, as: agent), 2)
        equal(await f.write(.reconcileExecution(id: activity, correction: .interrupted), 2, as: agent), .rejected(.forbidden))
        f.workspace.preferences.acpAgents = []
        f.workspace.revision += 1
        try await f.store.save(f.workspace)
        agent.revoke()
        try accepted(await f.write(.archive, 2), 3)
        try accepted(await f.write(.reconcileExecution(id: activity, correction: .unknown), 3), 4)
        let uncertain = try await f.snapshot()
        equal(uncertain.attention, [.uncertainExecution])
        equal(uncertain.facts.executions[0].reportedBy, agent.author)
        equal(uncertain.facts.executions[0].lastUpdate.author, .localUser)
        equal(uncertain.facts.executions[0].lastUpdate.reason, "Test confirmation")
        try accepted(await f.write(.reconcileExecution(id: activity, correction: .interrupted), 4), 5)
        equal(try await f.snapshot().attention, [])
        equal(await f.write(.reconcileExecution(id: activity, correction: .unknown), 5), .rejected(.invalidTransition))
    }

    func testPhaseProjectionRetainsRetiredEvidenceAndRedactsSiblingHistory() async throws {
        var f = try await fixture()
        let a = WorkPhaseSeed(id: UUID(), plan: .init("A", goal: "A", requirement: "A evidence"))
        let b = WorkPhaseSeed(id: UUID(), plan: .init("B", goal: "B", requirement: "B evidence"))
        try accepted(await f.write(.create(.init("T", goal: "G"), phases: [a,b], links: []), 0), 1)
        func messages(_ names: [String], session: SessionReference) async throws -> [WorkAnchor] {
            let segment = session.activeHistorySegment
            let writes = names.map { HistoryWrite(sourceID: $0, item: .init(id: $0, kind: .assistant, text: $0)) }
            try await f.store.commitHistory(.init(segment: segment, runtimeID: session.runtimeID, remoteSessionID: nil, messages: writes))
            return try await f.store.historyPage(segment, childID: nil, after: nil, limit: 8).messages.map { .message($0.reference) }
        }
        let old = try await messages(["retired A", "private B"], session: f.session)
        let replacement = try await messages(["new A"], session: f.second)
        func assess(_ anchor: WorkAnchor) -> WorkCommand { .assess(passed: true, coverage: "Reviewed", evidence: [anchor]) }
        try accepted(await f.write(assess(old[0]), 1, f.phase(a.id)), 2)
        try accepted(await f.write(assess(old[1]), 2, f.phase(b.id)), 3)
        try accepted(await f.write(assess(replacement[0]), 3, f.phase(a.id)), 4)
        let removed = f.session.id
        f.workspace.sessions.removeAll { $0.id == removed }
        f.workspace.revision += 1
        try await f.store.save(f.workspace)
        let cold = try SwiftDataWorkspaceStore(url: f.url)
        let target = f.phase(a.id)
        let value = try await cold.phase(target, access: f.agent(f.second, target: target))
        let view = try XCTUnwrap(value)
        equal(view.phase.facts.acceptance, .passed)
        equal(view.unavailable, [old[0]])
        equal(view.changes.last?.kind, .historyChanged([old[0]]))
        equal(view.changes.compactMap(\.assessment).flatMap(\.evidence).map(\.anchor), [old[0], replacement[0]])
        equal(try await f.snapshot().phases[1].facts.acceptance, .invalidated)
    }
}
