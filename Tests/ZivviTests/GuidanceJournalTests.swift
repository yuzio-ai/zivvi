import AgentRuntimeCore
@testable import OrchestrationCore
@testable import WorkspacePersistence
import XCTest
@testable import Zivvi

@MainActor final class GuidanceJournalTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let store: SwiftDataWorkspaceStore
        let user: WorkAccess
        let target: WorkContext
        let session: SessionReference
        let proposal: HistoryMessageReference
        let author: WorkAccess
        var snapshot: WorkspaceSnapshot

        init(root: URL) async throws {
            self.root = root
            let project = ProjectRecord(path: root.path)
            target = .init(projectID: project.id, taskID: UUID())
            user = .init(userIn: project.id)
            var session = SessionReference(projectID: project.id, runtimeID: "acp:fixture")
            session.runtimeSessionID = "bound-root"
            self.session = session
            store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("workspace.store"))
            var snapshot = WorkspaceSnapshot()
            snapshot.projects = [project]
            snapshot.sessions = [session]
            snapshot.preferences.acpAgents = [.init(id: session.runtimeID, name: "fixture", executablePath: "/unused")]
            snapshot.revision = 1
            try await store.save(snapshot)
            self.snapshot = snapshot
            author = .init(agent: session.runtimeID, segment: session.activeHistorySegment, childID: nil, boundTo: target)
            try await store.commitHistory(.init(segment: session.activeHistorySegment, runtimeID: session.runtimeID,
                                                 remoteSessionID: session.runtimeSessionID, messages: [
                .init(sourceID: "plan", item: .init(id: "plan", kind: .assistant, text: "Plan for the local workspace"))
            ]))
            let page = try await store.historyTail(session.activeHistorySegment, childID: nil, before: nil, limit: 1)
            proposal = try XCTUnwrap(page.messages.first?.reference)
        }

        func item(fingerprint: String, key: String = "plan") -> GuidanceItem {
            .init(key: key, segment: session.activeHistorySegment, target: target, revision: 0,
                  action: .create(source: proposal, fingerprint: fingerprint, agent: session.runtimeID, instance: UUID()))
        }
        func request(_ id: UUID) -> WorkRequest {
            .init(.create(.init("Plan", goal: "Inspect"), phases: [], links: [.init(.message(proposal), purpose: "Plan source")]),
                  target: target, expectedRevision: 0, operationID: id, reason: "User selected create")
        }
    }

    func testUnknownAfterCommitRecoversOriginalAuthorAndTargetAfterRestartAndUninstall() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var f = try await Fixture(root: root)
        let fingerprint = try await f.store.planFingerprint(f.proposal, access: f.author)
        let hash = try XCTUnwrap(fingerprint)
        let url = root.appendingPathComponent("guidance.json")
        let journal = GuidanceJournal(url: url)
        let item = f.item(fingerprint: hash)
        let offered = try journal.offer(item)
        let entry = try journal.begin(item)
        XCTAssertEqual(offered.operationID, entry.operationID)
        XCTAssertThrowsError(try journal.begin(item))
        let restarted = GuidanceJournal(url: url)
        let pending = try XCTUnwrap(restarted.entries[item.key])
        XCTAssertEqual(pending.state, .unknown)
        try await restarted.recover(pending, domain: f.store)
        XCTAssertEqual(restarted.entries[item.key]?.state, .unknown)
        let tasks = try await f.store.tasks(access: f.user)
        XCTAssertTrue(tasks.isEmpty)
        let request = f.request(entry.operationID)
        let outcome = await f.store.submitGuidedCreate(request, source: f.proposal, fingerprint: hash, access: f.author)
        guard case .committed = outcome else { return XCTFail("Expected exact create, got \(outcome)") }
        let replay = await f.store.submitGuidedCreate(request, source: f.proposal, fingerprint: hash, access: f.author)
        XCTAssertEqual(replay, outcome)
        let mismatch = await f.store.submitGuidedCreate(request, source: f.proposal, fingerprint: "changed", access: f.author)
        XCTAssertEqual(mismatch, .rejected(.operationMismatch))
        f.snapshot.preferences.acpAgents = []
        f.snapshot.revision += 1
        try await f.store.save(f.snapshot)
        f.author.revoke()
        let cold = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("workspace.store"))
        try await restarted.recover(pending, domain: cold)
        XCTAssertEqual(restarted.entries[item.key]?.state, .succeeded)
        XCTAssertThrowsError(try restarted.finish(pending, as: .failed))
        let saved = try await cold.task(f.target, access: f.user)
        XCTAssertEqual(saved?.facts.links.map(\.anchor), [.message(f.proposal)])
        XCTAssertEqual(saved?.state, .planned)
        do {
            _ = try await cold.guidanceOutcome(operationID: entry.operationID, target: f.target, author: .localUser, intent: .create(.init(.message(f.proposal), fingerprint: hash)), access: f.user)
            XCTFail("Wrong author")
        } catch WorkRefusal.forbidden {}
    }

    func testSealedColdOperationWithoutReceiptFailsAndWrongIntentCannotConfirm() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root: root)
        let url = root.appendingPathComponent("guidance.json")
        let journal = GuidanceJournal(url: url)
        let item = f.item(fingerprint: "before-dispatch")
        try journal.offer(item)
        let entry = try journal.begin(item)
        let cold = GuidanceJournal(url: url)
        cold.reload(afterAcquiringWorkspaceLock: true)
        try await cold.recover(entry, domain: f.store)
        XCTAssertEqual(cold.entries[item.key]?.state, .failed)
        XCTAssertEqual(cold.entries[item.key]?.operationID, entry.operationID)
        let untouched = try await f.store.tasks(access: f.user)
        XCTAssertTrue(untouched.isEmpty)
        let other = f.request(entry.operationID)
        guard case .committed = await f.store.submit(other, access: f.author) else { return XCTFail() }
        do {
            _ = try await f.store.guidanceOutcome(operationID: entry.operationID, target: f.target, author: f.author.author,
                                                  intent: .create(.init(.message(f.proposal), fingerprint: "before-dispatch")), access: f.user)
            XCTFail("An ordinary create must never confirm a sealed semantic intent")
        } catch WorkRefusal.operationMismatch {}
    }

    func testEmptyReadThatPredatesRevocationCannotDiscardConcurrentCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root: root)
        let savedHash = try await f.store.planFingerprint(f.proposal, access: f.author)
        let hash = try XCTUnwrap(savedHash)
        let journal = GuidanceJournal(url: root.appendingPathComponent("guidance.json"))
        let item = f.item(fingerprint: hash)
        try journal.offer(item)
        let pending = try journal.begin(item)
        let intent = WorkGuidanceIntent.create(.init(.message(f.proposal), fingerprint: hash))
        try await journal.reconcile(pending) {
            let early = try await f.store.guidanceOutcome(operationID: pending.operationID, target: f.target,
                                                         author: f.author.author, intent: intent, access: f.user)
            XCTAssertNil(early)
            let committed = await f.store.submitGuidedCreate(f.request(pending.operationID), source: f.proposal,
                                                           fingerprint: hash, access: f.author)
            guard case .committed = committed else { XCTFail("Expected durable commit"); return early }
            f.author.revoke()
            journal.seal(pending)
            return early
        }
        XCTAssertEqual(journal.entries[item.key]?.state, .unknown)
        try await journal.reconcile(pending) {
            try await journal.recover(pending, domain: f.store)
            XCTAssertEqual(journal.entries[item.key]?.state, .succeeded)
            return nil // A late response to an overlapping read cannot undo success.
        }
        XCTAssertEqual(journal.entries[item.key]?.state, .succeeded)
    }

    func testChangedSourceAndOtherCommandFailInsideTransaction() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root: root)
        let original = try await f.store.planFingerprint(f.proposal, access: f.author)
        let hash = try XCTUnwrap(original)
        try await f.store.commitHistory(.init(segment: f.session.activeHistorySegment, runtimeID: f.session.runtimeID,
                                               remoteSessionID: f.session.runtimeSessionID, messages: [
            .init(sourceID: "plan", item: .init(id: "plan", kind: .assistant, text: "Changed plan"))
        ]))
        let stale = await f.store.submitGuidedCreate(f.request(UUID()), source: f.proposal, fingerprint: hash, access: f.author)
        XCTAssertEqual(stale, .rejected(.historyUnavailable))
        let wrong = WorkRequest(.start, target: f.target, expectedRevision: 0, operationID: UUID(), reason: "not create")
        let rejected = await f.store.submitGuidedCreate(wrong, source: f.proposal, fingerprint: hash, access: f.author)
        XCTAssertEqual(rejected, .rejected(.forbidden))
        let tasks = try await f.store.tasks(access: f.user)
        XCTAssertTrue(tasks.isEmpty)
    }

    func testDismissalSurvivesRefreshRestartAndSameSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root: root)
        let url = root.appendingPathComponent("guidance.json")
        let journal = GuidanceJournal(url: url)
        let item = f.item(fingerprint: "fingerprint")
        _ = try journal.offer(item)
        try journal.dismiss(item)
        let restored = GuidanceJournal(url: url)
        let duplicate = try restored.offer(f.item(fingerprint: "fingerprint"))
        XCTAssertEqual(duplicate.state, .dismissed)
        let repeated = HistoryMessageReference(segment: item.segment, childID: nil, messageID: UUID())
        let repeatItem = GuidanceItem(key: item.key, segment: item.segment,
                                      target: .init(projectID: item.target.projectID, taskID: UUID()), revision: 0,
                                      action: .create(source: repeated, fingerprint: "fingerprint", agent: f.session.runtimeID, instance: UUID()))
        let suppressed = try restored.offer(repeatItem)
        XCTAssertEqual(suppressed.item, item)
        XCTAssertEqual(suppressed.state, .dismissed)
        XCTAssertThrowsError(try restored.begin(item))
        try restored.prune(sessions: [], projects: f.snapshot.projects)
        XCTAssertTrue(GuidanceJournal(url: url).entries.isEmpty)
        let tasks = try await f.store.tasks(access: f.user)
        XCTAssertTrue(tasks.isEmpty)
    }

    func testDomainGuidanceUsesOriginalReceiptAfterLostResponseAndRejectsCompetingRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root: root)
        guard case .committed = await f.store.submit(f.request(UUID()), access: f.user) else { return XCTFail() }
        let url = root.appendingPathComponent("guidance.json")
        let journal = GuidanceJournal(url: url)
        let item = GuidanceItem(key: "start", segment: f.session.activeHistorySegment, target: f.target, revision: 1, action: .start)
        await f.store.setTaskCheckpoint { if $0 == .afterSave { throw CocoaError(.fileWriteUnknown) } }
        try await journal.submit(item, domain: f.store)
        let uncertain = try XCTUnwrap(journal.entries[item.key])
        XCTAssertEqual(uncertain.state, .unknown)
        XCTAssertThrowsError(try journal.begin(item))
        await f.store.setTaskCheckpoint(nil)
        let reopened = GuidanceJournal(url: url)
        try await reopened.recover(uncertain, domain: f.store)
        XCTAssertEqual(reopened.entries[item.key]?.state, .succeeded)
        let competing = WorkRequest(.complete, target: f.target, expectedRevision: 2, operationID: UUID(), reason: "Confirmed elsewhere")
        guard case .committed = await f.store.submit(competing, access: f.user) else { return XCTFail() }
        let obsolete = GuidanceItem(key: "finish", segment: item.segment, target: f.target, revision: 2, action: .complete)
        try await reopened.submit(obsolete, domain: f.store)
        XCTAssertEqual(reopened.entries[obsolete.key]?.state, .invalidated)
        let saved = try await f.store.task(f.target, access: f.user)
        XCTAssertEqual(saved?.revision, 3)
        XCTAssertEqual(saved?.changes.filter { $0.operationID == uncertain.operationID }.count, 1)
    }

    func testDirectedSendNeverStartsRuntimePreservesIdenticalDraftAndChecksAgainAfterSaving() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("work.store"))
        let project = ProjectRecord(path: root.path)
        let session = SessionReference(projectID: project.id, runtimeID: "acp:fixture")
        var snapshot = WorkspaceSnapshot()
        snapshot.projects = [project]
        snapshot.sessions = [session]
        snapshot.preferences.acpAgents = [.init(id: session.runtimeID, name: "Fixture", executablePath: "/unused")]
        snapshot.revision = 1
        try await store.save(snapshot)
        var launches = 0
        let runtime = FakeRuntime()
        let workspace = WorkspaceController(store: store) { _, _ in launches += 1; return runtime }
        await workspace.start()
        let first = await workspace.sendGuidance(session.id, instance: runtime.instanceID, prompt: .init(text: "/handled")) { true }
        XCTAssertEqual(first, .rejected)
        XCTAssertEqual(launches, 0)
        await workspace.select(session.id)
        await workspace.send(session.id, submitted: .init(text: "/handled"))
        let controller = try XCTUnwrap(workspace.execution(for: session.id))
        controller.draft = "/handled"
        let result = await workspace.sendGuidance(session.id, instance: runtime.instanceID, prompt: .init(text: "/handled")) { true }
        XCTAssertEqual(result, .handled)
        XCTAssertEqual(controller.draft, "/handled")
        let attachment = root.appendingPathComponent("unsubmitted.pdf")
        controller.draftFiles = [attachment]
        var checks = 0
        let invalid = await workspace.sendGuidance(session.id, instance: runtime.instanceID, prompt: .init(text: "obsolete intent")) {
            checks += 1
            return checks == 1
        }
        XCTAssertEqual(invalid, .rejected)
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(controller.draftFiles, [attachment])
        XCTAssertFalse(controller.transcript.contains { $0.originalText == "obsolete intent" })
        let saved = try await store.load()
        XCTAssertEqual(saved.sessions.first?.draftFiles, [attachment])
        XCTAssertEqual(launches, 1)
        _ = await workspace.disconnectAll(force: true)
    }

    func testUnreadableJournalFailsClosedAndDoesNotOverwrite() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data("invalid".utf8)
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let journal = GuidanceJournal(url: file)
        let item = GuidanceItem(key: "work", segment: .init(sessionID: UUID(), segmentID: UUID()),
                                target: .init(projectID: UUID(), taskID: UUID()), revision: 1, action: .start)
        XCTAssertTrue(journal.storageFailed)
        XCTAssertThrowsError(try journal.begin(item))
        XCTAssertTrue(journal.entries.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), data)
    }
}
