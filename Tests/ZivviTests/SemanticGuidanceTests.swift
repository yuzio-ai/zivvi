import AgentRuntimeCore
import Foundation
import OrchestrationCore
@testable import WorkspacePersistence
import XCTest
@testable import Zivvi

@MainActor final class SemanticGuidanceTests: XCTestCase {
    @MainActor private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let instance = UUID()
        let store: SwiftDataWorkspaceStore
        let journal: GuidanceJournal
        let journalDirectory: URL
        let channel: SemanticGuidanceChannel
        let session: SessionReference

        init() async throws {
            let project = ProjectRecord(path: root.path)
            var session = SessionReference(projectID: project.id, runtimeID: "acp:fixture")
            session.runtimeSessionID = "synthetic-root"
            self.session = session
            store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("workspace.store"))
            var snapshot = WorkspaceSnapshot()
            snapshot.projects = [project]
            snapshot.sessions = [session]
            snapshot.preferences.acpAgents = [.init(id: session.runtimeID, name: "Fixture", executablePath: "/unused")]
            snapshot.revision = 1
            try await store.save(snapshot)
            try await store.commitHistory(.init(segment: session.activeHistorySegment, runtimeID: session.runtimeID,
                                                 remoteSessionID: session.runtimeSessionID, messages: [
                .init(sourceID: "plan", item: .init(id: "plan", kind: .assistant, text: "Inspect the result."))
            ]))
            journalDirectory = root.appendingPathComponent("journal")
            journal = GuidanceJournal(url: journalDirectory.appendingPathComponent("state"))
            channel = .init(scope: session, domain: store, journal: journal)
        }

        func arm() async throws -> GuidanceEntry {
            channel.confirm(instance)
            let sources = try await channel.sources()
            let source = try XCTUnwrap(sources.first)
            _ = try await channel.propose(messageID: source.messageID, fingerprint: source.fingerprint)
            let offered = try XCTUnwrap(journal.entries.values.first)
            let entry = try journal.begin(offered.item)
            try channel.arm(entry)
            return entry
        }

        func request(_ entry: GuidanceEntry) -> WorkRequest {
            WorkRequest(.create(.init("Inspect", goal: "Verify"), phases: [], links: []), target: entry.item.target,
                        expectedRevision: 0, operationID: entry.operationID, reason: "User confirmed creation")
        }
    }

    func testChangedCommittedPlanSignalsTheExactSourceAndRetiresItsAvailableOffer() async throws {
        let f = try await Fixture()
        defer { f.channel.revoke(); try? FileManager.default.removeItem(at: f.root) }
        f.channel.confirm(f.instance)
        let sources = try await f.channel.sources()
        let source = try XCTUnwrap(sources.first)
        _ = try await f.channel.propose(messageID: source.messageID, fingerprint: source.fingerprint)
        let entry = try XCTUnwrap(f.journal.entries.values.first)
        let guidance = SemanticGuidance(journal: f.journal)
        let original = try await guidance.planText(for: entry, reader: f.store)
        XCTAssertEqual(original, "Inspect the result.")
        let ref = HistoryMessageReference(segment: f.session.activeHistorySegment, childID: nil, messageID: source.messageID)
        let changed = expectation(forNotification: .workPlanSourcesDidChange, object: nil) { notification in
            notification.object as? Set<HistoryMessageReference> == [ref]
        }
        try await f.store.commitHistory(.init(segment: f.session.activeHistorySegment, runtimeID: f.session.runtimeID,
                                              remoteSessionID: f.session.runtimeSessionID, messages: [
            .init(sourceID: "plan", item: .init(id: "plan", kind: .assistant, text: "An updated plan."))
        ]))
        await fulfillment(of: [changed], timeout: 2)
        let missing = try await guidance.planText(for: entry, reader: f.store)
        XCTAssertNil(missing)
        XCTAssertEqual(f.journal.entries[entry.item.key]?.state, .invalidated)
        let next = try await f.channel.sources()
        _ = try await f.channel.propose(messageID: source.messageID, fingerprint: try XCTUnwrap(next.first?.fingerprint))
        XCTAssertEqual(f.journal.entries.values.filter { $0.state == .available }.count, 1)
    }

    func testSourceChangesCloseOnlyTheMatchingActivePermitAndPreserveCommittedResults() async throws {
        let f = try await Fixture()
        let root = f.root
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        defer { f.channel.revoke() }
        let old = try await f.arm()
        guard case let .create(ref, _, _, _) = old.item.action else { return XCTFail("Expected plan") }
        f.channel.boundary(instance: f.instance, submission: old.operationID, ended: false)
        func replaceSource(_ text: String) async throws {
            try await f.store.commitHistory(.init(segment: ref.segment, runtimeID: f.session.runtimeID,
                remoteSessionID: f.session.runtimeSessionID, messages: [
                    .init(sourceID: "plan", item: .init(id: "plan", kind: .assistant, text: text))
                ]))
        }
        // No task page or turn boundary participates in revocation.
        try await replaceSource("Second plan.")
        try await waitForState(.failed, in: f.journal, entry: old)
        XCTAssertFalse(f.channel.holds(old.operationID))
        do { _ = try await f.channel.submit(f.request(old)); XCTFail("Changed plan") } catch WorkRefusal.forbidden {}

        let updatedSources = try await f.channel.sources()
        let newer = try XCTUnwrap(updatedSources.first)
        XCTAssertEqual(newer.messageID, ref.messageID)
        _ = try await f.channel.propose(messageID: newer.messageID, fingerprint: newer.fingerprint)
        let proposed = try XCTUnwrap(f.journal.entries.values.first { $0.state == .available })
        let next = try f.journal.begin(proposed.item)
        try f.channel.arm(next)
        f.channel.boundary(instance: f.instance, submission: next.operationID, ended: false)

        // A delayed notification for the same message must re-read the new intent's
        // fingerprint. A delayed check for the old operation must not touch it.
        NotificationCenter.default.post(name: .workPlanSourcesDidChange, object: Set([ref]))
        let stale = try await f.channel.verifySource(for: old.operationID)
        let current = try await f.channel.verifySource(for: next.operationID)
        XCTAssertFalse(stale)
        XCTAssertTrue(current)
        let outcome = try await f.channel.submit(f.request(next))
        guard case .committed = outcome else { return XCTFail("Expected new plan receipt") }
        try await replaceSource("Third plan.")
        let deadline = ContinuousClock.now + .seconds(3)
        while f.channel.holds(next.operationID), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(f.channel.holds(next.operationID))
        XCTAssertEqual(f.journal.entries[next.item.key]?.state, .succeeded)
    }

    func testExactSubmissionActivatesAndUnknownAfterSaveIsRecoveredWithoutSecondWrite() async throws {
        let f = try await Fixture()
        defer { f.channel.revoke(); try? FileManager.default.removeItem(at: f.root) }
        do { _ = try await f.channel.sources(); XCTFail("Unconfirmed connection") } catch WorkRefusal.forbidden {}
        let entry = try await f.arm()
        let request = f.request(entry)
        do { _ = try await f.channel.submit(request); XCTFail("Not dispatched") } catch WorkRefusal.forbidden {}
        f.channel.boundary(instance: UUID(), submission: entry.operationID, ended: false)
        do { _ = try await f.channel.intent(); XCTFail("Foreign instance") } catch WorkRefusal.forbidden {}
        f.channel.boundary(instance: f.instance, submission: entry.operationID, ended: false)
        await f.store.setTaskCheckpoint { if $0 == .afterSave { throw POSIXError(.EIO) } }
        let unknown = try await f.channel.submit(request)
        XCTAssertEqual(unknown, .unknown)
        XCTAssertEqual(f.journal.entries[entry.item.key]?.state, .unknown)
        let recovered = try await f.channel.outcome(entry.operationID, target: entry.item.target)
        guard case .committed = recovered else { return XCTFail("Missing original receipt") }
        XCTAssertEqual(f.journal.entries[entry.item.key]?.state, .succeeded)
        let duplicate = try await f.channel.submit(request)
        XCTAssertEqual(duplicate, recovered)
        f.channel.boundary(instance: f.instance, submission: UUID(), ended: false)
        do { _ = try await f.channel.submit(request); XCTFail("New turn") } catch WorkRefusal.forbidden {}
        let task = try await f.store.task(entry.item.target, access: WorkAccess(userIn: f.session.projectID))
        XCTAssertEqual(task?.revision, 1)
    }

    func testRevokedPermitWithConfirmedAbsentReceiptEndsFailed() async throws {
        let f = try await Fixture()
        defer { f.channel.revoke(); try? FileManager.default.removeItem(at: f.root) }
        let entry = try await f.arm()
        f.channel.boundary(instance: f.instance, submission: entry.operationID, ended: false)
        await f.store.setTaskCheckpoint { if $0 == .beforeSave { throw POSIXError(.EIO) } }
        let unknown = try await f.channel.submit(f.request(entry))
        XCTAssertEqual(unknown, .unknown)
        XCTAssertEqual(f.journal.entries[entry.item.key]?.state, .unknown)
        f.channel.revoke()
        try await waitForState(.failed, in: f.journal, entry: entry)
        let records = try await f.store.tasks(access: WorkAccess(userIn: f.session.projectID))
        XCTAssertTrue(records.isEmpty)
    }

    func testSealedOperationWithUnqueryableProjectRemainsUnknown() async throws {
        let f = try await Fixture()
        defer { f.channel.revoke(); try? FileManager.default.removeItem(at: f.root) }
        let entry = try await f.arm()
        var snapshot = try await f.store.load()
        snapshot.sessions = []
        snapshot.projects = []
        snapshot.revision += 1
        try await f.store.save(snapshot)
        do {
            _ = try await f.channel.verifySource(for: entry.operationID)
            XCTFail("Expected an unavailable project")
        } catch WorkRefusal.forbidden {}
        XCTAssertTrue(f.channel.holds(entry.operationID), "Failed read does not establish a change of content")
        f.channel.revoke()
        try await waitForState(.unknown, in: f.journal, entry: entry)
    }

    private func waitForState(_ state: GuidanceState, in journal: GuidanceJournal, entry: GuidanceEntry) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while deadline > .now && journal.entries[entry.item.key]?.state != state {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(journal.entries[entry.item.key]?.state, state)
    }

    func testJournalWriteFailureAfterCommitStillReturnsDurableReceipt() async throws {
        let f = try await Fixture()
        defer { f.channel.revoke(); try? FileManager.default.removeItem(at: f.root) }
        let entry = try await f.arm()
        f.channel.boundary(instance: f.instance, submission: entry.operationID, ended: false)
        let backup = f.root.appendingPathComponent("journal-copy")
        try FileManager.default.moveItem(at: f.journalDirectory, to: backup)
        try Data().write(to: f.journalDirectory)
        let result = try await f.channel.submit(f.request(entry))
        guard case .committed(let receipt) = result else { return XCTFail("Expected domain receipt") }
        XCTAssertEqual(receipt.operationID, entry.operationID)
        XCTAssertTrue(f.journal.storageFailed)
        XCTAssertEqual(f.journal.entries[entry.item.key]?.state, .processing)
        try FileManager.default.removeItem(at: f.journalDirectory)
        try FileManager.default.moveItem(at: backup, to: f.journalDirectory)
        try await f.journal.recover(entry, domain: f.store)
        XCTAssertEqual(f.journal.entries[entry.item.key]?.state, .succeeded)
    }
}
