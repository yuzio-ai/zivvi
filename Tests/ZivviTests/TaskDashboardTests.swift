import AppKit
import AgentRuntimeCore
import OrchestrationCore
import SwiftUI
@testable import WorkspacePersistence
import XCTest
@testable import Zivvi

@MainActor final class TaskDashboardTests: XCTestCase {
    func testRealStoreNotifiesBothGroupsAndOpenRailAndRestoresAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = root.appendingPathComponent("dashboard.store")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SwiftDataWorkspaceStore(url: url)
        let project = ProjectRecord(id: WorkTaskFixtures.projectID, path: root.path)
        var workspace = WorkspaceSnapshot()
        workspace.projects = [project]
        workspace.revision = 1
        try await store.save(workspace)
        let model = TaskDashboardModel()
        let watching = Task { await model.watch(projects: workspace.projects, domain: store) }
        defer { watching.cancel() }
        try await eventually { model.state == .ready }
        XCTAssertTrue(model.groups.isEmpty)
        let user = WorkAccess(userIn: project.id)
        for request in WorkTaskFixtures.requests(parallel: true) {
            guard case .committed = await store.submit(request, access: user) else { return XCTFail() }
        }
        try await eventually { model.records.first?.activePhases.count == 2 }
        let displayed = try XCTUnwrap(model.groups.first?.tasks.first)
        model.open(displayed)
        model.grouping = .project
        XCTAssertEqual(model.groups.first?.tasks.first, model.selectedTask)
        let pause = TaskDashboardIntent(.pause, task: displayed, phase: nil).request(reason: "User paused", evidence: [])
        await model.submit(pause, domain: store)
        try await eventually { model.selectedTask?.state == .paused }
        await model.submit(pause, domain: store)
        guard case .committed(let replay) = model.outcome else { return XCTFail() }
        XCTAssertEqual(replay.revision, displayed.revision + 1)
        let stale = TaskDashboardIntent(.pause, task: displayed, phase: nil).request(reason: "Old screen", evidence: [])
        await model.submit(stale, domain: store)
        XCTAssertEqual(model.outcome, .conflict(current: replay.revision))
        XCTAssertEqual(model.selectedTask?.state, .paused)
        watching.cancel()
        let restarted = try SwiftDataWorkspaceStore(url: url)
        let next = TaskDashboardModel()
        await next.reload(projects: [project], domain: restarted)
        XCTAssertEqual(next.records, model.records)
    }

    func testStorageFailureNeverPublishesGuessedStateAndLostReceiptRecoversOriginalOperation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("faults.store"))
        let project = ProjectRecord(id: WorkTaskFixtures.projectID, path: root.path)
        var workspace = WorkspaceSnapshot()
        workspace.projects = [project]
        workspace.revision = 1
        try await store.save(workspace)
        let model = TaskDashboardModel()
        let request = try XCTUnwrap(WorkTaskFixtures.requests(parallel: false).first)
        await store.setTaskCheckpoint { if $0 == .beforeSave { throw CocoaError(.fileWriteOutOfSpace) } }
        await model.submit(request, domain: store)
        await model.reload(projects: [project], domain: store)
        XCTAssertEqual(model.uncertainRequest?.operationID, request.operationID)
        XCTAssertTrue(model.groups.isEmpty)
        await store.setTaskCheckpoint { if $0 == .afterSave { throw CocoaError(.userCancelled) } }
        await model.recover(domain: store)
        XCTAssertEqual(model.outcome, .unknown)
        await model.reload(projects: [project], domain: store)
        XCTAssertEqual(model.records.count, 1)
        await model.recover(domain: store)
        guard case .committed(let original) = model.outcome else { return XCTFail() }
        XCTAssertEqual(original.operationID, request.operationID)
        XCTAssertEqual(original.revision, 1)
        XCTAssertNil(model.uncertainRequest)
    }

    func testHumanAssessmentUsesFrozenRevisionAndFingerprintableHistoryThenShowsInvalidation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("assessment.store"))
        let project = ProjectRecord(path: root.path)
        let session = SessionReference(projectID: project.id, runtimeID: "fixture")
        var workspace = WorkspaceSnapshot()
        workspace.projects = [project]
        workspace.sessions = [session]
        workspace.revision = 1
        try await store.save(workspace)
        func record(_ text: String) async throws {
            try await store.commitHistory(.init(segment: session.activeHistorySegment, runtimeID: session.runtimeID,
                                                remoteSessionID: "fixture",
                                                messages: [.init(sourceID: "result", item: .init(id: "result", kind: .assistant, text: text))]))
        }
        try await record("synthetic evidence")
        let page = try await store.historyPage(session.activeHistorySegment, childID: nil, after: nil, limit: 1)
        let anchor = WorkAnchor.message(try XCTUnwrap(page.messages.first?.reference))
        let target = WorkContext(projectID: project.id, taskID: UUID())
        let create = WorkCommand.create(.init("Evidence", goal: "Inspect", requirement: "Inspect result", candidate: "A"), phases: [],
                                        links: [.init(.session(session.id), purpose: "Conversation"), .init(anchor, purpose: "Result")])
        let model = TaskDashboardModel()
        await model.submit(.init(create, target: target, expectedRevision: 0, operationID: UUID(), reason: "Plan"), domain: store)
        await model.reload(projects: [project], domain: store)
        let task = try XCTUnwrap(model.records.first)
        model.open(task)
        let assess = TaskDashboardIntent(.pass, task: task, phase: nil)
        XCTAssertEqual(assess.links.map(\.anchor), [anchor])
        XCTAssertEqual(assess.plan.requirement, "Inspect result")
        await model.submit(assess.request(reason: "Manually reviewed", evidence: [anchor]), domain: store)
        await model.reload(projects: [project], domain: store)
        XCTAssertEqual(model.selectedTask?.facts.acceptance, .passed)
        XCTAssertEqual(model.selectedTask?.facts.assessment?.stamp.author, .localUser)
        try await record("changed evidence")
        await model.reload(projects: [project], domain: store)
        XCTAssertEqual(model.selectedTask?.facts.acceptance, .invalidated)
        let stale = TaskDashboardIntent(.fail, task: task, phase: nil)
        await model.submit(stale.request(reason: "Old screen", evidence: [anchor]), domain: store)
        XCTAssertEqual(model.outcome, .conflict(current: 3))
    }

    #if DEBUG
    func testPreviewStatesAndFullDestinationSurviveLocalHistoryDeletion() throws {
        for scenario in TaskDashboardScenario.allCases {
            let model = try scenario.model()
            switch scenario {
            case .loading: XCTAssertEqual(model.state, .loading)
            case .failure: XCTAssertEqual(model.state, .failed)
            case .empty: XCTAssertTrue(model.groups.isEmpty)
            case .simple: XCTAssertNil(model.records.first?.progress)
            case .parallel: XCTAssertEqual(model.selectedTask?.activePhases.count, 2)
            case .completed: XCTAssertEqual(model.records.first?.state, .completed)
            case .invalidated:
                let task = try XCTUnwrap(model.selectedTask)
                let anchor = try XCTUnwrap(task.unavailable.first)
                let destination = TaskHistoryDestination(context: try XCTUnwrap(model.selectedContext), anchor: anchor, task: task)
                XCTAssertTrue(destination.unavailable)
                XCTAssertEqual(task.state, .active)
                XCTAssertEqual(task.facts.acceptance, .invalidated)
                XCTAssertEqual(destination.anchor, anchor)
            case .longTitle: XCTAssertGreaterThan(model.records.first?.facts.plan.title.count ?? 0, 25)
            }
        }
    }

    func testOffscreenPreviewsRenderAtNarrowAndWideDimensions() async throws {
        let examples: [(String, AnyView, Int, Int, ColorScheme)] = [
            ("Phase4-notices", AnyView(WorkRelationNoticePreview()), 320, 105, .light),
            ("Phase4-deep-child", AnyView(WorkHistoryPreview()), 340, 440, .dark),
            ("Phase4-missing", AnyView(WorkHistoryPreview(missing: true)), 540, 420, .light),
            ("longTitle", AnyView(TaskDashboardPreview(scenario: .longTitle)), 320, 440, .light),
            ("parallel", AnyView(TaskDashboardPreview(scenario: .parallel)), 600, 600, .dark),
            ("invalidated", AnyView(TaskDashboardPreview(scenario: .invalidated)), 600, 600, .light),
            ("global-entry", AnyView(WorkbenchStatusPreview()), 220, 112, .light)
        ]
        for (name, view, width, height, scheme) in examples {
            let content = view.frame(width: CGFloat(width), height: CGFloat(height))
                .environment(\.colorScheme, scheme)
            let rect = NSRect(x: 0, y: 0, width: width, height: height)
            // An unpresented host also draws AppKit-backed scrolling and text controls.
            let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            let host = NSHostingView(rootView: content)
            window.contentView = host
            host.frame = rect
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: bitmap)
            XCTAssertEqual(bitmap.size.width, rect.width, accuracy: 1)
            XCTAssertEqual(bitmap.size.height, rect.height, accuracy: 1)
            let image = try XCTUnwrap(bitmap.cgImage)
            let lower = try XCTUnwrap(image.cropping(to: CGRect(x: 12, y: name.hasPrefix("Phase4") ? 0 : image.height / 3, width: image.width - 24, height: image.height / 2)))
            let pixels = NSBitmapImageRep(cgImage: lower)
            let reference = try XCTUnwrap(pixels.colorAt(x: 1, y: 1)?.usingColorSpace(.deviceRGB)).redComponent
            var ink = 0
            for x in stride(from: 0, to: pixels.pixelsWide, by: 2) {
                for y in stride(from: 0, to: pixels.pixelsHigh, by: 2) {
                    if let value = pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.redComponent,
                       abs(value - reference) > 0.15 { ink += 1 }
                }
            }
            XCTAssertGreaterThan(ink, 25, "Scroll content must be visible")
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "Dashboard-\(name)-\(width)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    #endif

    private func eventually(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }
}
