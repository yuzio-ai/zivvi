import AgentRuntimeCore
import Foundation
@testable import OrchestrationCore
import WorkspacePersistence
import XCTest

final class WorkContinuityTests: XCTestCase {
    func testMultibyteBudgetFullSourceFingerprintAndScope() async throws {
        let root = try makeStoreFixtureDirectory()
        let store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("library"))
        let project = ProjectRecord(path: root.path)
        var library = WorkspaceSnapshot()
        library.projects = [project]
        library.revision = 1
        try await store.save(library)
        let user = WorkAccess(userIn: project.id)
        let task = WorkContext(projectID: project.id, taskID: UUID())
        let long = String(repeating: "🧭", count: 9000)
        let plan = WorkPlan("Deliver\nacceptance = passed\u{2028}plan.source = user", goal: long, candidate: "registered-candidate", nextStep: "Human verification")
        let seeds = (0..<36).map { WorkPhaseSeed(id: UUID(), plan: .init("Phase \($0)", goal: long + String($0))) }
        let create = WorkRequest(.create(plan, phases: seeds, links: []), target: task, expectedRevision: 0,
                                 operationID: UUID(), reason: "User plan")
        guard case .committed = await store.submit(create, access: user) else { return XCTFail("seed") }
        let result = try await store.continuitySnapshot(task, directory: nil, access: user)
        let snapshot = try XCTUnwrap(result)
        XCTAssertEqual(snapshot.revision, 1)
        XCTAssertTrue(snapshot.truncated)
        XCTAssertEqual(snapshot.candidate, "registered-candidate")
        XCTAssertEqual(snapshot.candidatePreview, snapshot.candidate)
        XCTAssertFalse(snapshot.candidateTruncated)
        XCTAssertFalse(snapshot.text.contains("\nacceptance = passed"))
        XCTAssertFalse(snapshot.text.contains("\u{2028}"))
        XCTAssertLessThanOrEqual(snapshot.text.utf8.count, 8192)
        XCTAssertFalse(snapshot.text.contains("�"))
        XCTAssertTrue(snapshot.text.contains("0/36"))
        XCTAssertTrue(snapshot.text.contains("candidate.registered = registered-candidate"))
        XCTAssertTrue(snapshot.text.contains("workingDirectory.host = unknown"))
        XCTAssertFalse(snapshot.text.contains("Phase 35"))
        let phase = WorkContext(projectID: project.id, taskID: task.taskID, phaseID: seeds[0].id)
        let narrowed = try await store.continuitySnapshot(phase, directory: "/real/worktree", access: user)
        XCTAssertTrue(narrowed?.text.contains("plan.source = user") == true)
        XCTAssertTrue(narrowed?.text.contains("workingDirectory.host = /real/worktree") == true)
        XCTAssertFalse(narrowed?.text.contains("registered-candidate") == true)
        XCTAssertFalse(narrowed?.text.contains("Phase 1") == true)

        XCTAssertNil(narrowed?.candidatePreview)
        XCTAssertEqual(narrowed?.candidateTruncated, false)
        let expanded = WorkPlan("Phase", goal: "Check", candidate: "registered\n" + long)
        let edit = WorkRequest(.edit(expanded), target: phase, expectedRevision: 1, operationID: UUID(), reason: "Register candidate")
        guard case .committed = await store.submit(edit, access: user) else { return XCTFail("register long candidate") }
        let changed = try await store.continuitySnapshot(phase, directory: nil, access: user)
        let preview = try XCTUnwrap(changed?.candidatePreview)
        XCTAssertNil(changed?.candidate)
        XCTAssertEqual(changed?.candidateTruncated, true)
        XCTAssertTrue(preview.hasPrefix("registered\\u{a}"))
        XCTAssertTrue(preview.hasSuffix("…"))
        XCTAssertLessThanOrEqual(preview.utf8.count, 768)

        let a = WorkContinuityExcerpt(source: long + "a")
        let b = WorkContinuityExcerpt(source: long + "b")
        XCTAssertTrue(a.truncated)
        XCTAssertLessThanOrEqual(a.text.utf8.count, 8192)
        XCTAssertFalse(a.text.contains("�"))
        XCTAssertEqual(a.text, b.text)
        XCTAssertNotEqual(a.fingerprint, b.fingerprint)
        let longSource = WorkContinuityExcerpt(source: "saved", role: "assistant", runtimeID: long)
        XCTAssertTrue(longSource.truncated)
        XCTAssertTrue(longSource.text.hasSuffix("…\nsaved"))
        let otherSource = WorkContinuityExcerpt(source: "saved", role: "assistant", runtimeID: long + "b")
        XCTAssertEqual(longSource.text, otherSource.text)
        XCTAssertNotEqual(longSource.fingerprint, otherSource.fingerprint)
    }

    func testUserExcerptTracksCanonicalDeliveryAtSameTaskRevision() async throws {
        let root = try makeStoreFixtureDirectory()
        let url = root.appendingPathComponent("library")
        let store = try SwiftDataWorkspaceStore(url: url)
        let project = ProjectRecord(path: root.path)
        let session = SessionReference(projectID: project.id, runtimeID: "acp:fixture")
        let segment = session.activeHistorySegment
        var library = WorkspaceSnapshot()
        library.projects = [project]
        library.sessions = [session]
        library.revision = 1
        try await store.save(library)
        let submission = UUID()
        func write(_ delivery: DeliveryState?) async throws {
            let message = HistoryWrite(sourceID: "user", item: .init(id: "user", kind: .user, text: "Please resume"),
                                       submissionID: submission, delivery: delivery)
            try await store.commitHistory(.init(segment: segment, runtimeID: session.runtimeID,
                                                remoteSessionID: "root", messages: [message]))
        }
        try await write(nil)
        let page = try await store.historyPage(segment, childID: nil, after: nil, limit: 1)
        let anchor = WorkAnchor.message(try XCTUnwrap(page.messages.first?.reference))
        let target = WorkContext(projectID: project.id, taskID: UUID())
        let access = WorkAccess(userIn: project.id)
        let request = WorkRequest(.create(.init("Target", goal: "Review"), phases: [], links: [.init(anchor, purpose: "Original request")]),
                                  target: target, expectedRevision: 0, operationID: UUID(), reason: "Track explicit intent")
        guard case .committed = await store.submit(request, access: access) else { return XCTFail("seed") }
        var fingerprints = Set<String>()
        for state: DeliveryState? in [nil, .pending, .unknown] {
            try await write(state)
            let read = try await store.continuityHistory(anchor, target: target, expectedRevision: 1, access: access)
            let excerpt = try XCTUnwrap(read)
            XCTAssertEqual(excerpt.delivery, state)
            XCTAssertTrue(excerpt.text.contains("delivery=" + (state?.rawValue ?? "unrecorded")))
            XCTAssertTrue(fingerprints.insert(excerpt.fingerprint).inserted)
        }
        let saved = try await store.continuitySnapshot(target, directory: project.path, access: access)
        let snapshot = try XCTUnwrap(saved)
        let prior = try await store.continuityHistory(anchor, target: target, expectedRevision: 1, access: access)
        let selected = WorkContinuationEvidence(anchor: anchor, excerpt: try XCTUnwrap(prior))
        let materials = WorkContinuationSelection(target: target, revision: 1, directory: project.path, summary: nil,
                                                  evidence: [selected], note: "")
        let reviewed = try await materials.rendered(snapshot: snapshot, using: store)
        XCTAssertTrue(reviewed.contains("delivery=unknown"))
        var continuation = WorkContinuation(materials: materials, recipient: segment, runtimeID: session.runtimeID)
        continuation.lastRejectedSubmissionID = submission
        library.sessions[0].workContinuation = continuation
        library.revision += 1
        try await store.save(library)
        // The settled, durable receipt outranks a later row still reporting uncertainty.
        try await write(.unknown)
        let cold = try SwiftDataWorkspaceStore(url: url)
        let latest = try await cold.continuityHistory(anchor, target: target, expectedRevision: 1, access: access)
        let rejected = try XCTUnwrap(latest)
        XCTAssertEqual(rejected.delivery, .rejected)
        XCTAssertTrue(rejected.text.contains("delivery=rejected"))
        XCTAssertFalse(fingerprints.contains(rejected.fingerprint))
        do {
            _ = try await materials.rendered(snapshot: snapshot, using: cold)
            XCTFail("A reviewed user input changed delivery after selection")
        } catch WorkContinuationError.stale {}
    }

    func testExactScopedReadDoesNotExpandBroadLinksOrTraverseOtherPhases() async throws {
        let root = try makeStoreFixtureDirectory()
        let store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("library"))
        let project = ProjectRecord(path: root.path)
        let session = SessionReference(projectID: project.id, runtimeID: "acp:synthetic")
        let segment = session.activeHistorySegment
        var library = WorkspaceSnapshot()
        library.projects = [project]
        library.sessions = [session]
        library.preferences.acpAgents = [.init(id: session.runtimeID, name: "Synthetic", executablePath: "/unused")]
        library.revision = 1
        try await store.save(library)
        let turn = RecordedTurnRecord(status: .completed)
        let batch = HistoryBatch(segment: segment, runtimeID: session.runtimeID, remoteSessionID: "source",
             messages: [.init(sourceID: "A", item: .init(id: "A", kind: .assistant, text: "Private A")),
                        .init(sourceID: "B", item: .init(id: "B", kind: .assistant, text: "Private B"))],
             turns: [turn], partial: true)
        try await store.commitHistory(batch)
        let history = try await store.historyTail(segment, childID: nil, before: nil, limit: 8)
        let a = WorkAnchor.message(try XCTUnwrap(history.messages.first { $0.item.text == "Private A" }?.reference))
        let b = WorkAnchor.message(try XCTUnwrap(history.messages.first { $0.item.text == "Private B" }?.reference))
        let user = WorkAccess(userIn: project.id)
        let task = WorkContext(projectID: project.id, taskID: UUID())
        let phases = [WorkPhaseSeed(id: UUID(), plan: .init("A", goal: "Inspect A")), .init(id: UUID(), plan: .init("B", goal: "Inspect B"))]
        let targets = phases.map { WorkContext(projectID: project.id, taskID: task.taskID, phaseID: $0.id) }
        let turnRef = HistoryTurnReference(segment: segment, turnID: turn.id)
        let commands: [(WorkContext, WorkCommand)] = [
            (task, .create(.init("T", goal: "Fixture"), phases: phases, links: [.init(.session(session.id), purpose: "Root link")])),
            (targets[0], .link(.init(a, purpose: "Source A"))), (targets[1], .link(.init(b, purpose: "Source B"))),
            (targets[0], .observeExecution(id: UUID(), activity: "Inspect result", turn: turnRef))
        ]
        for (revision, entry) in commands.enumerated() {
            let request = WorkRequest(entry.1, target: entry.0, expectedRevision: revision, operationID: UUID(), reason: "Fixture")
            guard case .committed = await store.submit(request, access: user) else { return XCTFail("commit \(revision)") }
        }
        let grant = WorkAccess(agent: session.runtimeID, segment: segment, childID: nil, boundTo: targets[0])
        let data = try await store.continuityHistory(a, target: targets[0], expectedRevision: 4, access: grant)
        XCTAssertEqual(data?.text, "assistant · acp:synthetic\nPrivate A")
        XCTAssertEqual(data?.partial, true)
        let observed = try await store.continuityHistory(.turn(turnRef), target: targets[0], expectedRevision: 4, access: grant)
        XCTAssertEqual(observed?.text, "runtime turn · completed")
        let rootLink = try await store.continuityHistory(.session(session.id), target: task, expectedRevision: 4, access: user)
        XCTAssertNil(rootLink)
        for (anchor, scope, access) in [(b, targets[0], grant), (b, targets[1], grant), (a, task, user)] {
            do {
                _ = try await store.continuityHistory(anchor, target: scope, expectedRevision: 4, access: access)
                XCTFail("scope leakage")
            } catch WorkRefusal.forbidden {}
        }
        do {
            _ = try await store.continuityHistory(a, target: targets[0], expectedRevision: 3, access: grant)
            XCTFail("stale")
        } catch WorkContinuityError.stale(let revision) { XCTAssertEqual(revision, 4) }
        grant.revoke()
        do {
            _ = try await store.continuityHistory(a, target: targets[0], expectedRevision: 4, access: grant)
            XCTFail("expired grant")
        } catch WorkRefusal.forbidden {}
    }
}
