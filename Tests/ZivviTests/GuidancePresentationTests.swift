import AppKit
import AgentRuntimeCore
import WorkspacePersistence
import CryptoKit
import OrchestrationCore
import SwiftUI
import XCTest
@testable import Zivvi

@MainActor final class GuidancePresentationTests: XCTestCase {
    private let segment = HistorySegment(sessionID: UUID(), segmentID: UUID())
    private let taskTarget = WorkContext(projectID: WorkTaskFixtures.projectID, taskID: WorkTaskFixtures.taskID)

    private func apply(_ command: WorkCommand, _ task: WorkTask, phaseID: UUID? = nil) throws -> WorkTask {
        let target = WorkContext(projectID: task.projectID, taskID: task.id, phaseID: phaseID)
        return try WorkTask.applying(.init(command, target: target, expectedRevision: task.revision,
                                           operationID: UUID(), reason: "Fixture"), to: task, author: .localUser, date: .distantPast)
    }
    private func advice(_ task: WorkTask, phaseID: UUID? = nil, handoff: [String] = []) -> GuidancePresentation? {
        GuidancePresentation.derive(task: task, context: .init(projectID: task.projectID, taskID: task.id, phaseID: phaseID),
                                    segment: segment, handoffAgents: handoff)
    }

    func testDomainEligibilityAndMeaningfulDismissalIdentity() throws {
        let task = try WorkTaskFixtures.snapshot(parallel: false)
        let first = try XCTUnwrap(advice(task))
        XCTAssertEqual(first.item.action, .start)
        let note = try apply(.decide("Unrelated note"), task)
        XCTAssertEqual(advice(note)?.item.key, first.item.key)
        XCTAssertNotEqual(advice(note)?.item.revision, first.item.revision)
        let active = try apply(.start, note)
        XCTAssertEqual(advice(active)?.item.action, .complete)
        XCTAssertEqual(advice(active, handoff: ["b"])?.item.action, .handoff)
        XCTAssertNil(advice(try apply(.pause, active)))
        XCTAssertNil(advice(try apply(.cancel, active)))
        XCTAssertNil(advice(try apply(.archive, active)))
        XCTAssertNil(advice(try apply(.block(id: UUID(), issue: "Blocked"), active)))
        for state in [WorkExecutionState.queued, .running, .unknown, .failed, .interrupted] {
            XCTAssertNil(advice(try apply(.reportExecution(id: UUID(), activity: "Check", state: state), active)))
        }
        let reopened = try apply(.reopen, try apply(.complete, active))
        XCTAssertNotEqual(advice(active)?.item.key, advice(reopened)?.item.key)
    }

    func testParallelChoiceEvidenceAndExplicitPhaseCompletion() throws {
        let task = try WorkTaskFixtures.snapshot(parallel: true)
        XCTAssertEqual(advice(task)?.item.action, .choosePhase)
        XCTAssertEqual(advice(task, phaseID: WorkTaskFixtures.firstPhaseID)?.item.action, .review)
        XCTAssertEqual(advice(task, phaseID: WorkTaskFixtures.secondPhaseID)?.item.action, .complete)
        let reviewed = try apply(.assess(passed: true, coverage: "User verified", evidence: []), task, phaseID: WorkTaskFixtures.firstPhaseID)
        XCTAssertEqual(advice(reviewed, phaseID: WorkTaskFixtures.firstPhaseID)?.item.action, .complete)
        let invalidated = try apply(.invalidate, reviewed, phaseID: WorkTaskFixtures.firstPhaseID)
        XCTAssertEqual(advice(invalidated, phaseID: WorkTaskFixtures.firstPhaseID)?.item.action, .review)
        let done = try apply(.complete, reviewed, phaseID: WorkTaskFixtures.firstPhaseID)
        XCTAssertEqual(advice(done)?.item.target.phaseID, WorkTaskFixtures.secondPhaseID)
        let allDone = try apply(.complete, done, phaseID: WorkTaskFixtures.secondPhaseID)
        XCTAssertEqual(advice(allDone)?.item.action, .complete)
        XCTAssertNil(advice(allDone)?.item.target.phaseID)
        XCTAssertNil(advice(try apply(.complete, allDone)))
    }

    func testVisibilityDeduplicatesAndHandlesOriginalUnknownBeforeNewSuggestions() throws {
        let task = try WorkTaskFixtures.snapshot(parallel: false)
        let ref = SessionReference(projectID: task.projectID, runtimeID: "fixture")
        let rule = try XCTUnwrap(GuidancePresentation.derive(task: task, context: taskTarget,
                                                             segment: ref.activeHistorySegment))
        func select(_ entries: [GuidanceEntry]) -> (GuidancePresentation, GuidanceState)? {
            GuidancePresentation.select(derived: rule, entries: Dictionary(uniqueKeysWithValues: entries.map { ($0.item.key, $0) }),
                                        session: ref, canCreate: { _ in false })
        }
        let item = rule.item
        XCTAssertEqual(select([])?.0.item, item)
        for state in [GuidanceState.succeeded, .dismissed, .invalidated] {
            XCTAssertNil(select([.init(item: item, operationID: UUID(), state: state)]))
        }
        for state in [GuidanceState.processing, .failed, .unknown] {
            XCTAssertEqual(select([.init(item: item, operationID: UUID(), state: state)])?.1, state)
        }
        let source = HistoryMessageReference(segment: ref.activeHistorySegment, childID: nil, messageID: UUID())
        let semantic = GuidanceItem(key: "source", segment: ref.activeHistorySegment, target: taskTarget,
                                    revision: 0, action: .create(source: source, fingerprint: "hash", agent: ref.runtimeID, instance: UUID()))
        XCTAssertEqual(select([.init(item: semantic, operationID: UUID(), state: .available)])?.0.item, item)
        XCTAssertEqual(select([.init(item: semantic, operationID: UUID(), state: .unknown)])?.0.item, semantic)
        let available = GuidanceEntry(item: semantic, operationID: UUID(), state: .available)
        var entries = [semantic.key: available]
        XCTAssertEqual(GuidancePresentation.select(derived: rule, entries: entries, session: ref, canCreate: { _ in true })?.0.item, item)
        entries[item.key] = .init(item: item, operationID: UUID(), state: .dismissed)
        XCTAssertEqual(GuidancePresentation.select(derived: rule, entries: entries, session: ref, canCreate: { _ in true })?.0.item, semantic)
        entries[semantic.key]?.state = .invalidated
        XCTAssertNil(GuidancePresentation.select(derived: rule, entries: entries, session: ref, canCreate: { _ in true }))
    }

    func testLowHeightRetainsHigherPriorityNoticesAndIndependentRelationChoice() throws {
        let task = try WorkTaskFixtures.snapshot(parallel: true)
        let suggestion = try XCTUnwrap(advice(task))
        let relation = TaskDashboardModel.Relation(id: taskTarget, label: "Root", current: false)
        let phase = TaskDashboardModel.Relation(id: .init(projectID: task.projectID, taskID: task.id, phaseID: task.phases[0].id),
                                                label: "Phase", current: false)
        var selected: WorkContext?
        let related = ComposerNoticeItem.taskRelations([relation, phase], guidanceOptions: [phase], chooseGuidance: { selected = $0 }) { _ in }
        guard case .choices(let options) = related.first?.interaction else { return XCTFail() }
        XCTAssertEqual(options.count, 3)
        options[0].select()
        XCTAssertNil(selected)
        options[2].select()
        XCTAssertEqual(selected, phase.id)
        let notice = suggestion.notice(state: .available, actionable: true, act: {}, dismiss: {})
        let critical = ComposerNoticeItem(id: "approve", priority: 12, severity: .warning, text: "Permission", interaction: .informational)
        let all = [notice, critical] + related
        XCTAssertEqual(ComposerNoticesStack.visibleItems(all, maxHeight: 72).map(\.id), [critical.id, related[0].id])
        XCTAssertEqual(ComposerNoticesStack.visibleItems(all, maxHeight: 180).map(\.id), [critical.id, related[0].id, notice.id])
    }

    func testOnlyMatchingCommittedPlanIsPreviewedAndInspectingSourceDoesNotCreate() throws {
        let text = "Plan\n" + String(repeating: "Detail ", count: 30)
        let hash = Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
        let excerpt = try XCTUnwrap(GuidancePresentation.planExcerpt(text, matching: hash))
        XCTAssertFalse(excerpt.contains("\n"))
        XCTAssertLessThanOrEqual(excerpt.count, 57)
        XCTAssertNil(GuidancePresentation.planExcerpt(text + " edited", matching: hash))
        let source = HistoryMessageReference(segment: segment, childID: nil, messageID: UUID())
        let item = GuidanceItem(key: "proposal", segment: segment, target: taskTarget, revision: 0,
                                action: .create(source: source, fingerprint: hash, agent: "fixture", instance: UUID()))
        var created = 0
        var inspected = 0
        let notice = GuidancePresentation(item: item, title: "").notice(state: .available, actionable: true, plan: excerpt,
                                                                        inspectSource: { inspected += 1 }, act: { created += 1 }, dismiss: {})
        notice.inspectSource?()
        XCTAssertEqual(inspected, 1)
        XCTAssertEqual(created, 0)
        XCTAssertTrue(notice.text.contains(excerpt))
    }

    func testHandoffAcknowledgesPreparedChoiceForExactRouteOnly() {
        let ref = SessionReference(projectID: taskTarget.projectID, runtimeID: "removed")
        let origin = ref.activeHistorySegment
        let navigation = UUID()
        let item = GuidanceItem(key: "handoff", segment: origin, target: taskTarget, revision: 3, action: .handoff)
        let entry = GuidanceEntry(item: item, operationID: UUID(), state: .processing)
        let route = GuidanceHandoffRoute(operation: entry.operationID, segment: origin, navigation: navigation)
        XCTAssertFalse(route.displaysAlternatives(for: ref, prepared: false, editing: false, displayed: ["alternative"]))
        XCTAssertFalse(route.displaysAlternatives(for: ref, prepared: true, editing: true, displayed: ["alternative"]))
        XCTAssertFalse(route.displaysAlternatives(for: ref, prepared: true, editing: false, displayed: [ref.runtimeID]))
        XCTAssertTrue(route.displaysAlternatives(for: ref, prepared: true, editing: false, displayed: [ref.runtimeID, "alternative"]))
        XCTAssertTrue(route.matches(entry, destination: .session(ref.id), navigation: navigation))
        XCTAssertFalse(route.matches(entry, destination: .tasks, navigation: navigation))
        XCTAssertFalse(route.matches(entry, destination: .session(ref.id), navigation: UUID()))
        let another = GuidanceEntry(item: item, operationID: UUID(), state: .processing)
        XCTAssertFalse(route.matches(another, destination: .session(ref.id), navigation: navigation))
    }

    func testGuidedAgentPickerActuallyPreparesSavedHistoryAndPresentsAlternatives() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("guidance.store"))
        let project = ProjectRecord(path: root.path)
        var session = SessionReference(projectID: project.id, runtimeID: "acp:removed", title: "Saved work")
        session.runtimeSessionID = "archived-runtime-id"
        var snapshot = WorkspaceSnapshot()
        snapshot.revision = 1
        snapshot.projects = [project]
        snapshot.sessions = [session]
        snapshot.preferences.acpAgents = [.init(id: "acp:replacement", name: "Replacement", executablePath: "/unused")]
        try await store.save(snapshot)
        try await store.commitHistory(.init(segment: session.activeHistorySegment, runtimeID: session.runtimeID,
                                           remoteSessionID: session.runtimeSessionID,
                                           messages: [.init(sourceID: "result", item: .init(id: "result", kind: .assistant, text: "Saved history"))]))
        var runtimeOpens = 0
        let workspace = WorkspaceController(store: store) { _, _, _ in runtimeOpens += 1; return FakeRuntime() }
        await workspace.start()
        await workspace.select(session.id)
        XCTAssertNil(workspace.handoffBlockReason(for: session.id))
        let route = GuidanceHandoffRoute(operation: UUID(), segment: session.activeHistorySegment, navigation: UUID())
        var shown: [(GuidanceHandoffRoute, Bool)] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 580), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: ModelConfigurationPanel(workspace: workspace, reference: session, saving: .constant(false),
                                                                   width: 440, guidedHandoff: route,
                                                                   handoffPresentation: { shown.append(($0, $1)) }, close: {}))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while shown.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(shown.map { $0.0 }, [route])
        XCTAssertEqual(shown.map { $0.1 }, [true])

        // The session is still selected but the delayed request names an obsolete segment.
        let stale = GuidanceHandoffRoute(operation: UUID(), segment: .init(sessionID: session.id, segmentID: UUID()),
                                         navigation: route.navigation)
        host.rootView = ModelConfigurationPanel(workspace: workspace, reference: session, saving: .constant(false), width: 440,
                                                guidedHandoff: stale, handoffPresentation: { shown.append(($0, $1)) }, close: {})
        host.layoutSubtreeIfNeeded()
        let expiry = ContinuousClock.now.advanced(by: .seconds(3))
        while shown.count == 1, ContinuousClock.now < expiry { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(shown.map { $0.0 }, [route, stale])
        XCTAssertEqual(shown.map { $0.1 }, [true, false])
        XCTAssertEqual(workspace.selected?.runtimeID, session.runtimeID)
        XCTAssertEqual(runtimeOpens, 0)
    }

    #if DEBUG
    func testProductionNoticePreviewsRenderOffscreen() async throws {
        for (scenario, narrow) in [(GuidanceScenario.crowded, true), (.plan, false), (.unknown, false), (.nextPhase, true)] {
            let size = NSSize(width: narrow ? 310 : 560, height: narrow ? 100 : 156)
            let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: narrow ? .aqua : .darkAqua)
            let host = NSHostingView(rootView: GuidancePreview(scenario: scenario, narrow: narrow).environment(\.colorScheme, narrow ? .light : .dark)
                .frame(width: size.width, height: size.height).background(ZivviTheme.pageBackground))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(70))
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = "Guidance-\(scenario.rawValue)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
    #endif
}
