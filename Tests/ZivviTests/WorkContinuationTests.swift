import AgentRuntimeCore
import Foundation
import SwiftUI
import os
@testable import OrchestrationCore
import WorkspacePersistence
import XCTest
@testable import Zivvi

@MainActor final class WorkContinuationTests: XCTestCase {
    private let receiver = "acp:receiver"
    private let source = "acp:source"

    private struct Fixture {
        let project: ProjectRecord
        let source: SessionReference
        let target: WorkContext
        let store: SwiftDataWorkspaceStore
        let url: URL
    }

    private func fixture(candidate: String? = nil) async throws -> Fixture {
        let root = try makeStoreFixtureDirectory()
        let url = root.appendingPathComponent("workspace.store")
        let store = try SwiftDataWorkspaceStore(url: url)
        let project = ProjectRecord(path: root.path)
        var session = SessionReference(projectID: project.id, runtimeID: source)
        session.runtimeSessionID = "only-on-old-agent"
        session.resumableSession = true
        session.draft = "retained draft"
        var snapshot = WorkspaceSnapshot()
        snapshot.projects = [project]
        snapshot.sessions = [session]
        snapshot.selectedSessionID = session.id
        snapshot.preferences.acpAgents = [source, receiver].map { .init(id: $0, name: $0, executablePath: "/unused") }
        snapshot.revision = 1
        try await store.save(snapshot)
        let task = WorkContext(projectID: project.id, taskID: UUID())
        let command = WorkRequest(.create(.init("Review", goal: "Check ownership", candidate: candidate), phases: [], links: []),
                                  target: task, expectedRevision: 0, operationID: UUID(), reason: "user plan")
        guard case .committed = await store.submit(command, access: .init(userIn: project.id)) else { throw WorkRefusal.invalidTransition }
        return .init(project: project, source: session, target: task, store: store, url: url)
    }

    private func selection(_ fixture: Fixture, includeSummary: Bool = false, head: String? = nil) async throws -> WorkContinuationSelection {
        let path = WorkspaceController.canonicalPath(fixture.project.path)
        let result = try await fixture.store.continuitySnapshot(fixture.target, directory: path, access: .init(userIn: fixture.project.id))
        let snapshot = try XCTUnwrap(result)
        return .init(target: fixture.target, revision: snapshot.revision, directory: path, confirmedHead: head,
                     summary: includeSummary ? snapshot.text : nil, evidence: [], note: "Only this note")
    }

    func testNewSessionPersistsReviewedScopeAndFirstSendOnceAfterRestart() async throws {
        let f = try await fixture()
        var openings = 0
        let workspace = WorkspaceController(store: f.store) { _, _ in openings += 1; return FakeRuntime() }
        await workspace.start()
        let chosen = try await selection(f, includeSummary: true)
        let id = try await workspace.createContinuationSession(chosen, runtimeID: receiver)
        XCTAssertEqual(openings, 0)
        let stored = try await f.store.load()
        XCTAssertEqual(stored.sessions.first(where: { $0.id == id })?.workContinuation?.materials, chosen)
        XCTAssertEqual(stored.sessions.first(where: { $0.id == f.source.id })?.draft, "retained draft")
        XCTAssertNil(stored.sessions.first(where: { $0.id == id })?.runtimeSessionID)

        let runtime = HandoffRuntime(agent: receiver)
        let restarted = WorkspaceController(store: try SwiftDataWorkspaceStore(url: f.url)) { _, _ in runtime }
        await restarted.start()
        await restarted.select(id)
        let first = UserPrompt(text: "Please continue")
        await restarted.send(id, submitted: first)
        let submitted = await runtime.prompts
        XCTAssertEqual(submitted.map(\.id), [first.id])
        let text = try XCTUnwrap(submitted.first?.handoffContext)
        XCTAssertTrue(text.contains("Check ownership"))
        XCTAssertTrue(text.contains(f.target.taskID.uuidString))
        XCTAssertFalse(text.contains("only-on-old-agent"))
        XCTAssertEqual(restarted.selected?.workContinuation?.delivered, true)
        for _ in 0..<100 where restarted.execution(for: id)?.phase != .idle { try await Task.sleep(for: .milliseconds(10)) }
        await restarted.send(id, submitted: .init(text: "Next request"))
        let next = await runtime.prompts
        XCTAssertEqual(next.count, 2)
        XCTAssertNil(next.last?.handoffContext)
        _ = await restarted.disconnect(id)
    }

    func testSameSessionLocalPreparationRetainsDraftAndFreezesOldSegmentWithoutOpeningOldAgent() async throws {
        let f = try await fixture()
        let runtime = HandoffRuntime(agent: receiver)
        var openedAgents: [String] = []
        let workspace = WorkspaceController(store: f.store) { _, ref in openedAgents.append(ref.runtimeID); return runtime }
        await workspace.start()
        let before = try XCTUnwrap(workspace.selected)
        let preview = try await workspace.prepareHandoff(for: before.id, localOnly: true)
        XCTAssertEqual(preview.coverage, .unavailable)
        let chosen = try await selection(f)
        let switched = try await workspace.commitHandoff(preview, to: receiver, selection: nil, modelName: nil,
                                                        context: "", continuation: chosen, for: before.id)
        XCTAssertTrue(switched)
        let saved = try XCTUnwrap(workspace.selected)
        XCTAssertEqual(saved.draft, before.draft)
        XCTAssertEqual(saved.frozenSegments?.first?.id, before.segmentID)
        XCTAssertNotEqual(saved.segmentID, before.segmentID)
        XCTAssertEqual(saved.workContinuation?.recipient, saved.activeHistorySegment)
        XCTAssertNil(saved.runtimeSessionID)
        XCTAssertTrue(openedAgents.isEmpty)
        await workspace.send(before.id, submitted: .init(text: "Go"))
        let sent = await runtime.prompts
        XCTAssertEqual(openedAgents, [receiver])
        XCTAssertEqual(sent.count, 1)
        XCTAssertFalse(sent.first?.handoffContext?.contains("Check ownership") ?? true)
        _ = await workspace.disconnect(before.id)
    }

    func testLastCheckpointRejectsChangedHeadAfterSavingSubmissionAndPreservesDraft() async throws {
        let oid = String(repeating: "a", count: 40)
        let f = try await fixture(candidate: oid)
        let runtime = HandoffRuntime(agent: receiver, resumable: false)
        let workspace = WorkspaceController(store: f.store, inspectWorkHead: { _ in
            let saved = try? await f.store.load()
            let hasPrepared = saved?.sessions.contains { $0.workContinuation?.submissionID != nil } == true
            return hasPrepared ? String(repeating: "b", count: 40) : oid
        }, inspectRuntimeModels: { _, _ in .init(models: [], thinkingLevels: []) }) { _, _, _ in runtime }
        await workspace.start()
        let reviewed = try await selection(f, includeSummary: true, head: oid)
        let id = try await workspace.createContinuationSession(reviewed, runtimeID: receiver)
        await workspace.select(id)
        workspace.viewed?.controller.draft = "Retain this"
        await workspace.send(id)
        let prompts = await runtime.prompts
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertEqual(workspace.viewed?.controller.draft, "Retain this")
        XCTAssertEqual(workspace.selected?.workContinuation?.delivered, false)
        XCTAssertNil(workspace.selected?.workContinuation?.submissionID)
        XCTAssertEqual(workspace.viewed?.executionError, WorkContinuationError.candidate.localizedDescription)
        XCTAssertTrue(workspace.selected?.submissions.isEmpty == true)
        XCTAssertNotNil(workspace.selected?.handoffCleanupID)
        _ = await workspace.disconnect(id)
        XCTAssertNil(workspace.selected?.runtimeSessionID)
        XCTAssertNil(workspace.selected?.handoffCleanupID)
        let stored = try await f.store.load()
        XCTAssertNil(stored.sessions.first(where: { $0.id == id })?.runtimeSessionID)
    }

    func testExplicitRemoteRejectionNeedsMatchingCleanupBeforeColdRetry() async throws {
        let f = try await fixture()
        let rejecting = HandoffRuntime(agent: receiver, resumable: false, awaitsAcceptance: true)
        let workspace = WorkspaceController(store: f.store) { _, _ in rejecting }
        await workspace.start()
        let materials = try await selection(f)
        let id = try await workspace.createContinuationSession(materials, runtimeID: receiver)
        await workspace.select(id)
        let first = UserPrompt(text: "Proceed")
        await workspace.send(id, submitted: first)
        let controller = try XCTUnwrap(workspace.execution(for: id))
        controller.receive(.init(instanceID: rejecting.instanceID, event: .promptAcceptance(first.id, .rejected)))
        for _ in 0..<100 where workspace.selected?.workContinuation?.submissionID != nil { try await Task.sleep(for: .milliseconds(10)) }
        let flushed = await workspace.flush()
        XCTAssertTrue(flushed)
        let receipt = try XCTUnwrap(workspace.selected?.handoffCleanupID)
        XCTAssertNotNil(workspace.selected?.runtimeSessionID)
        let cold = try SwiftDataWorkspaceStore(url: f.url)
        let releases = OSAllocatedUnfairLock(initialState: Set<UUID>())
        var launches = 0
        let replacement = HandoffRuntime(agent: receiver)
        let restart = WorkspaceController(store: cold, verifyHandoffCleanup: { id in releases.withLock { $0.contains(id) } },
                                         inspectRuntimeModels: { _, _ in .init(models: [], thinkingLevels: []) }) { _, _, _ in
            launches += 1
            return replacement
        }
        await restart.start()
        await restart.select(id)
        let second = UserPrompt(text: "Retry after cleanup")
        await restart.send(id, submitted: second)
        XCTAssertEqual(launches, 0)
        XCTAssertTrue(restart.isHandoffCleanupPending(for: id))
        _ = releases.withLock { $0.insert(receipt) }
        await restart.send(id, submitted: second)
        let retried = await replacement.prompts
        XCTAssertEqual(retried.map(\.id), [second.id])
        XCTAssertEqual(restart.selected?.workContinuation?.delivered, true)
        _ = await restart.disconnect(id)
        _ = await workspace.disconnect(id)
    }

    func testStaleIntentStopsBeforeConnectAndCanBeReplacedOrDiscarded() async throws {
        let f = try await fixture()
        var opens = 0
        let workspace = WorkspaceController(store: f.store) { _, _ in opens += 1; return FakeRuntime() }
        await workspace.start()
        let chosen = try await selection(f, includeSummary: true)
        let id = try await workspace.createContinuationSession(chosen, runtimeID: receiver)
        let change = WorkRequest(.decide("New fact"), target: f.target, expectedRevision: chosen.revision, operationID: UUID(), reason: "user correction")
        guard case .committed = await f.store.submit(change, access: .init(userIn: f.project.id)) else { return XCTFail("change") }
        await workspace.select(id)
        await workspace.send(id, submitted: .init(text: "Continue"))
        XCTAssertEqual(opens, 0)
        XCTAssertFalse(workspace.selected?.workContinuation?.delivered ?? true)
        let original = try XCTUnwrap(workspace.selected?.workContinuation)
        let revised = try await selection(f)
        try await workspace.updateContinuation(revised, replacing: original)
        let updated = try XCTUnwrap(workspace.selected?.workContinuation)
        XCTAssertNotEqual(updated.materials.revision, chosen.revision)
        try await workspace.updateContinuation(nil, replacing: updated)
        XCTAssertNil(workspace.selected?.workContinuation)
    }

    func testReplacedHistoryAtSameTaskRevisionCannotBeSent() async throws {
        let f = try await fixture()
        func write(_ text: String) async throws {
            let message = HistoryWrite(sourceID: "user-plan", item: .init(id: "plan", kind: .assistant, text: text))
            try await f.store.commitHistory(.init(segment: f.source.activeHistorySegment, runtimeID: f.source.runtimeID,
                                                 remoteSessionID: f.source.runtimeSessionID, messages: [message]))
        }
        try await write("Original synthetic report")
        let history = try await f.store.historyTail(f.source.activeHistorySegment, childID: nil, before: nil, limit: 1)
        let anchor = WorkAnchor.message(try XCTUnwrap(history.messages.first?.reference))
        let user = WorkAccess(userIn: f.project.id)
        let link = WorkRequest(.link(.init(anchor, purpose: "Report")), target: f.target, expectedRevision: 1, operationID: UUID(), reason: "include source")
        guard case .committed(let receipt) = await f.store.submit(link, access: user) else { return XCTFail("link") }
        let read = try await f.store.continuityHistory(anchor, target: f.target, expectedRevision: receipt.revision, access: user)
        let source = try XCTUnwrap(read)
        var opens = 0
        let workspace = WorkspaceController(store: f.store) { _, _ in opens += 1; return FakeRuntime() }
        await workspace.start()
        let path = try await workspace.continuationDirectory(projectID: f.project.id)
        let chosen = WorkContinuationSelection(target: f.target, revision: receipt.revision, directory: path, summary: nil,
                                               evidence: [.init(anchor: anchor, excerpt: source)], note: "")
        let id = try await workspace.createContinuationSession(chosen, runtimeID: receiver)
        try await write("Replaced synthetic report")
        let latest = try await f.store.continuitySnapshot(f.target, directory: path, access: user)
        XCTAssertEqual(latest?.revision, receipt.revision)
        await workspace.select(id)
        await workspace.send(id, submitted: .init(text: "Proceed"))
        XCTAssertEqual(opens, 0)
        XCTAssertEqual(workspace.viewed?.executionError, WorkContinuationError.stale.localizedDescription)
    }

    func testNewSessionUsesExplicitRegisteredWorktreeAndRejectsUnrelatedDirectory() async throws {
        let f = try await fixture()
        let sibling = try makeStoreFixtureDirectory()
        let actual = WorkspaceController.canonicalPath(sibling.path)
        var saved = try await f.store.load()
        saved.sessions[0].worktreePath = actual
        saved.revision += 1
        try await f.store.save(saved)
        var validated: [String] = []
        let workspace = WorkspaceController(store: f.store, validateWorktree: { project, worktree in
            validated.append(worktree)
            return project == f.project.path && worktree == actual
        }) { _, _ in FakeRuntime() }
        await workspace.start()
        let directory = try await workspace.continuationDirectory(projectID: f.project.id, sessionID: f.source.id)
        XCTAssertEqual(directory, actual)
        let material = WorkContinuationSelection(target: f.target, revision: 1, directory: directory,
                                                summary: nil, evidence: [], note: "")
        let id = try await workspace.createContinuationSession(material, runtimeID: receiver)
        XCTAssertEqual(workspace.state.sessions.first(where: { $0.id == id })?.worktreePath, actual)
        XCTAssertGreaterThanOrEqual(validated.count, 2)
        let unrelated = WorkContinuationSelection(target: f.target, revision: 1, directory: "/unrelated", summary: nil, evidence: [], note: "")
        do {
            _ = try await workspace.createContinuationSession(unrelated, runtimeID: receiver)
            XCTFail("Unregistered directory accepted")
        } catch WorkContinuationError.directory {}
    }

    func testTruncatedTaskSummaryRemainsMarkedInReviewedMaterialAndSentPrompt() async throws {
        let f = try await fixture()
        let user = WorkAccess(userIn: f.project.id)
        let target = WorkContext(projectID: f.project.id, taskID: UUID())
        let phases = (0..<48).map { WorkPhaseSeed(id: UUID(), plan: .init("Phase \($0)", goal: "Review")) }
        let command = WorkRequest(.create(.init("Many phases", goal: "Review"), phases: phases, links: []),
                                  target: target, expectedRevision: 0, operationID: UUID(), reason: "Many phases")
        guard case .committed = await f.store.submit(command, access: user) else { return XCTFail("create") }
        let runtime = HandoffRuntime(agent: receiver)
        let workspace = WorkspaceController(store: f.store) { _, _ in runtime }
        await workspace.start()
        let directory = try await workspace.continuationDirectory(projectID: f.project.id)
        let result = try await f.store.continuitySnapshot(target, directory: directory, access: user)
        let snapshot = try XCTUnwrap(result)
        XCTAssertTrue(snapshot.truncated)
        let materials = WorkContinuationSelection(target: target, revision: snapshot.revision, directory: directory,
                                                  summary: snapshot.text, evidence: [], note: "")
        let expected = try await materials.rendered(snapshot: snapshot, using: f.store)
        XCTAssertTrue(expected.contains(String(localized: "工作概览已截断")))
        let id = try await workspace.createContinuationSession(materials, runtimeID: receiver)
        await workspace.select(id)
        await workspace.send(id, submitted: .init(text: "Continue"))
        let sent = await runtime.prompts
        XCTAssertEqual(sent.first?.handoffContext, expected)
        _ = await workspace.disconnect(id)
    }

    func testReviewRendersNarrowLongTitleAndUnavailableSourceOffscreen() async throws {
        let f = try await fixture()
        let title = String(repeating: "前端工作台交接范围 ", count: 14)
        let change = WorkRequest(.edit(.init(title, goal: "Read the saved project")), target: f.target, expectedRevision: 1, operationID: UUID(), reason: "describe review")
        guard case .committed = await f.store.submit(change, access: .init(userIn: f.project.id)) else { return XCTFail("title") }
        let workspace = WorkspaceController(store: f.store) { _, _ in XCTFail("Review opened runtime"); return FakeRuntime() }
        await workspace.start()
        workspace.isTaskPageVisible = true
        for missing in [false, true] {
            let target = missing ? WorkContext(projectID: f.project.id, taskID: UUID()) : f.target
            let size = NSSize(width: 400, height: 385)
            let rect = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: WorkContinuationView(workspace: workspace, route: .init(target: target, destination: .new)) { _ in }
                .environment(\.colorScheme, missing ? .dark : .light)
                .frame(width: size.width, height: size.height).background(ZivviTheme.pageBackground))
            window.appearance = NSAppearance(named: missing ? .darkAqua : .aqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(160))
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: bitmap)
            XCTAssertEqual(bitmap.size.width, size.width, accuracy: 1)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = missing ? "Continuation-unavailable" : "Continuation-narrow"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testUnknownNewSessionMarkedUndeliveredWritesExactRejectedHistoryReceipt() async throws {
        let f = try await fixture()
        let runtime = HandoffRuntime(agent: receiver, awaitsAcceptance: true)
        let workspace = WorkspaceController(store: f.store) { _, _ in runtime }
        await workspace.start()
        let materials = try await selection(f)
        let id = try await workspace.createContinuationSession(materials, runtimeID: receiver)
        await workspace.select(id)
        let first = UserPrompt(text: "Unknown")
        await workspace.send(id, submitted: first)
        let controller = try XCTUnwrap(workspace.execution(for: id))
        controller.receive(.init(instanceID: runtime.instanceID, event: .disconnected(cleanupConfirmed: true)))
        func record() -> SubmissionRecord? { workspace.selected?.submissions.first { $0.id == first.id } }
        for _ in 0..<100 where record()?.delivery != .unknown { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(record()?.needsReview, true)
        await workspace.reviewSubmission(first.id, in: id)
        XCTAssertEqual(record()?.needsReview, false)

        // The asynchronous settlement for the same disconnection can arrive after the user reviewed it.
        let resolve = try XCTUnwrap(controller.resolveSubmission)
        await resolve(first.id, .unknown)
        XCTAssertEqual(record()?.delivery, .unknown)
        XCTAssertEqual(record()?.needsReview, false)
        await workspace.restoreReviewedSubmission(first.id, in: id)
        let saved = try XCTUnwrap(workspace.selected)
        XCTAssertEqual(saved.workContinuation?.lastRejectedSubmissionID, first.id)
        XCTAssertNil(saved.workContinuation?.submissionID)
        XCTAssertEqual(saved.workContinuation?.delivered, false)
        let cold = try SwiftDataWorkspaceStore(url: f.url)
        let page = try await cold.historyTail(saved.activeHistorySegment, childID: nil, before: nil, limit: 16)
        let address = try XCTUnwrap(page.messages.first(where: { $0.submissionID == first.id })?.reference)
        let decided = try await cold.historyMessage(address)
        XCTAssertEqual(decided?.delivery, .rejected)
        let attempts = await runtime.prompts
        XCTAssertEqual(attempts.count, 1)
    }

    func testUnknownFirstSendSurvivesRestartAndRequiresExplicitDisposition() async throws {
        let f = try await fixture()
        let runtime = HandoffRuntime(agent: receiver, awaitsAcceptance: true)
        let workspace = WorkspaceController(store: f.store) { _, _ in runtime }
        await workspace.start()
        let chosen = try await selection(f)
        let id = try await workspace.createContinuationSession(chosen, runtimeID: receiver)
        await workspace.select(id)
        let first = UserPrompt(text: "Possibly received")
        await workspace.send(id, submitted: first)
        let cold = try SwiftDataWorkspaceStore(url: f.url)
        var reopened = 0
        let restarted = WorkspaceController(store: cold) { _, _ in reopened += 1; return FakeRuntime() }
        await restarted.start()
        await restarted.select(id)
        XCTAssertEqual(restarted.selected?.workContinuation?.submissionID, first.id)
        await restarted.send(id, submitted: .init(text: "Do not duplicate"))
        XCTAssertEqual(reopened, 0)
        await restarted.confirmHandoffDelivery(first.id, in: id)
        XCTAssertEqual(restarted.selected?.workContinuation?.delivered, true)
        let segment = try XCTUnwrap(restarted.selected?.activeHistorySegment)
        let page = try await cold.historyTail(segment, childID: nil, before: nil, limit: 16)
        let address = try XCTUnwrap(page.messages.first(where: { $0.submissionID == first.id })?.reference)
        let decided = try await cold.historyMessage(address)
        XCTAssertEqual(decided?.delivery, .accepted)
        let prompts = await runtime.prompts
        XCTAssertEqual(prompts.count, 1)
        _ = await workspace.disconnect(id, force: true)
    }
}
