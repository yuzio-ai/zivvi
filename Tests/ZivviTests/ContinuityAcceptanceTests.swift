import AgentRuntimeCore
import Foundation
@testable import OrchestrationCore
@testable import WorkspacePersistence
import XCTest
@testable import Zivvi

@MainActor final class ContinuityAcceptanceTests: XCTestCase {
    private func submit(_ command: WorkCommand, to target: WorkContext, at revision: Int,
                        in store: SwiftDataWorkspaceStore, as access: WorkAccess) async throws -> Int {
        let request = WorkRequest(command, target: target, expectedRevision: revision, operationID: UUID(),
                                  reason: "Synthetic workspace acceptance")
        let result = await store.submit(request, access: access)
        guard case .committed(let receipt) = result else {
            XCTFail("Expected commit of \(command) at \(revision), got \(result)")
            throw WorkRefusal.invalidTransition
        }
        XCTAssertEqual(receipt.operationID, request.operationID)
        return receipt.revision
    }

    func testDevelopmentModesUseOneStoreAndPreserveIndependentSources() async throws {
        let root = try makeStoreFixtureDirectory()
        let store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("workspace.store"))
        let project = ProjectRecord(path: root.path)
        let stages = ["Code", "Review", "Fix", "Validate"].map {
            WorkPhaseSeed(id: UUID(), plan: .init($0, goal: "Verify local history", requirement: $0 == "Validate" ? "Recorded result" : nil))
        }
        let sessions = (0...stages.count).map { index in
            var session = SessionReference(projectID: project.id, runtimeID: "acp:fixture")
            session.runtimeSessionID = "root-\(index)"
            return session
        }
        let primary = sessions[0]
        let user = WorkAccess(userIn: project.id)
        var snapshot = WorkspaceSnapshot()
        snapshot.projects = [project]
        snapshot.sessions = sessions
        snapshot.preferences.acpAgents = [.init(id: primary.runtimeID, name: "Fixture", executablePath: "/unused")]
        snapshot.revision = 1
        try await store.save(snapshot)
        let before = try await store.tasks(access: user)
        XCTAssertTrue(before.isEmpty)
        let small = WorkContext(projectID: project.id, taskID: UUID())
        let large = WorkContext(projectID: project.id, taskID: UUID())
        let rootLink = WorkLink(.segment(primary.activeHistorySegment), purpose: "Primary discussion")
        let smallRevision = try await submit(.create(.init("History label", goal: "Clarify the label"), phases: [], links: [rootLink]),
                                             to: small, at: 0, in: store, as: user)
        var revision = try await submit(.create(.init("History verification", goal: "Recover saved work"), phases: stages, links: [rootLink]),
                                        to: large, at: 0, in: store, as: user)
        revision = try await submit(.start, to: large, at: revision, in: store, as: user)
        for (index, stage) in stages.enumerated() {
            let phase = WorkContext(projectID: project.id, taskID: large.taskID, phaseID: stage.id)
            let session = sessions[index + 1]
            revision = try await submit(.link(.init(.segment(session.activeHistorySegment), purpose: "Stage discussion")),
                                        to: phase, at: revision, in: store, as: user)
            revision = try await submit(.link(rootLink), to: phase, at: revision, in: store, as: user)
            revision = try await submit(.start, to: phase, at: revision, in: store, as: user)
            let label = stage.plan.title
            let tool = RuntimeTool(id: "same-tool", name: "inspect", output: label, state: .completed)
            let write = HistoryWrite(sourceID: "result", item: .init(id: "result", kind: .tool, tool: tool))
            try await store.commitHistory(.init(segment: primary.activeHistorySegment, runtimeID: primary.runtimeID,
                    remoteSessionID: primary.runtimeSessionID, child: .init(id: label, parentID: "root-0", title: label), messages: [write]))
            let children = try await store.historyChildren(primary.activeHistorySegment)
            let child = try XCTUnwrap(children.first { $0.source.id == label })
            let reports = try await store.historyTail(primary.activeHistorySegment, childID: child.id, before: nil, limit: 1)
            let result = try XCTUnwrap(reports.messages.first)
            XCTAssertEqual(result.item.tool?.output, label)
            let agent = WorkAccess(agent: primary.runtimeID, segment: primary.activeHistorySegment, childID: child.id, boundTo: phase)
            revision = try await submit(.link(.init(.message(result.reference), purpose: "Observed child output")),
                                        to: phase, at: revision, in: store, as: agent)
            if index == stages.count - 1 {
                // Tool results remain available as history. Acceptance references the
                // exact saved report and records the reviewer's separate judgement.
                let report = HistoryWrite(sourceID: "report", item: .init(id: "report", kind: .assistant,
                                            text: "Verified the four local history streams on the fixture."))
                try await store.commitHistory(.init(segment: primary.activeHistorySegment, runtimeID: primary.runtimeID,
                        remoteSessionID: primary.runtimeSessionID, child: child.source, messages: [report]))
                let latest = try await store.historyTail(primary.activeHistorySegment, childID: child.id, before: nil, limit: 1)
                let reference = try XCTUnwrap(latest.messages.first?.reference)
                revision = try await submit(.assess(passed: true, coverage: "Human reviewed the saved report", evidence: [.message(reference)]),
                                            to: phase, at: revision, in: store, as: user)
            }
        }
        let parallel = try await store.task(large, access: user)
        XCTAssertEqual(parallel?.activePhases.count, 4)
        _ = try await submit(.complete, to: small, at: smallRevision, in: store, as: user)
        for stage in stages {
            let phase = WorkContext(projectID: project.id, taskID: large.taskID, phaseID: stage.id)
            revision = try await submit(.complete, to: phase, at: revision, in: store, as: user)
        }
        revision = try await submit(.complete, to: large, at: revision, in: store, as: user)
        let last = WorkContext(projectID: project.id, taskID: large.taskID, phaseID: stages[3].id)
        _ = try await submit(.invalidate, to: last, at: revision, in: store, as: user)
        let cold = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("workspace.store"))
        let task = try await cold.task(large, access: user)
        XCTAssertEqual(task?.state, .active)
        XCTAssertEqual(task?.phases.last?.facts.acceptance, .invalidated)
        XCTAssertTrue(task?.changes.contains { $0.kind == .command(.complete) && $0.phaseID == nil } == true)
        let single = try await cold.task(small, access: user)
        XCTAssertNil(single?.progress)
        XCTAssertEqual(single?.state, .completed)
        XCTAssertEqual(single?.facts.links, [rootLink])
    }

    func testDashboardAndGuidanceUnderConcurrentHistoryWrites() async throws {
        let root = try makeStoreFixtureDirectory()
        let store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("workspace.store"))
        let projects = try (0..<4).map { index in
            let directory = root.appendingPathComponent("Project-\(index)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return ProjectRecord(path: directory.path)
        }
        let sessions = projects.map { SessionReference(projectID: $0.id, runtimeID: "acp:fixture") }
        var snapshot = WorkspaceSnapshot()
        snapshot.revision = 1
        snapshot.projects = projects
        snapshot.sessions = sessions
        snapshot.preferences.acpAgents = [.init(id: "acp:fixture", name: "Synthetic", executablePath: "/unused")]
        try await store.save(snapshot)
        var primary: [WorkContext] = []
        for i in 0..<512 {
            let slot = i % projects.count
            let scope = WorkContext(projectID: projects[slot].id, taskID: UUID())
            let title = i.isMultiple(of: 8) ? "Review persistent history" : "Inspect projection \(i)"
            let links = i < projects.count ? [WorkLink(.segment(sessions[slot].activeHistorySegment), purpose: "Owned discussion")] : []
            _ = try await submit(.create(.init(title, goal: "Recover saved work"), phases: [], links: links),
                                 to: scope, at: 0, in: store, as: .init(userIn: scope.projectID))
            if !links.isEmpty { primary.append(scope) }
        }
        let workspace = WorkspaceController(store: store) { _, _ in FakeRuntime() }
        await workspace.start()
        for session in sessions {
            await workspace.select(session.id)
            await workspace.send(session.id, submitted: .init(text: "Inspect this project"))
        }
        let running = sessions.filter { workspace.execution(for: $0.id)?.phase == .running }.count
        XCTAssertGreaterThanOrEqual(running, 2)
        let dashboard = TaskDashboardModel()
        let clock = ContinuousClock()
        func ms(_ start: ContinuousClock.Instant) -> Double {
            let elapsed = start.duration(to: clock.now).components
            return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
        }
        var revision = 1
        for sample in 1...5 {
            let start = clock.now
            revision = try await submit(.decide("Check \(sample)"), to: primary[0], at: revision, in: store,
                                        as: .init(userIn: projects[0].id))
            let write = ms(start)
            let read = clock.now
            await dashboard.reload(projects: projects, domain: store)
            let reload = ms(read)
            XCTAssertEqual(dashboard.records.count, 512)
            let grouping = clock.now
            dashboard.search = "Review"
            for mode in [TaskDashboardGrouping.status, .project] {
                dashboard.grouping = mode
                XCTAssertEqual(dashboard.groups.reduce(0) { $0 + $1.tasks.count }, 64)
            }
            let search = ms(grouping)
            let notices = clock.now
            for (i, session) in sessions.enumerated() {
                let relations = dashboard.relations(projectID: session.projectID, anchor: .segment(session.activeHistorySegment), current: nil)
                XCTAssertEqual(relations.map(\.id), [primary[i]])
                let task = try XCTUnwrap(dashboard.records.first { $0.id == primary[i].taskID })
                let guidance = try XCTUnwrap(GuidancePresentation.derive(task: task, context: primary[i], segment: session.activeHistorySegment))
                XCTAssertEqual(guidance.item.revision, task.revision)
            }
            print(String(format: "ZIVVI_CONTINUITY_SCALE tasks=512 projects=4 sessions=4 running_at_start=%d sample=%d write_ms=%.3f reload_ms=%.3f groups_ms=%.3f notices_ms=%.3f",
                         running, sample, write, reload, search, ms(notices)))
            try await Task.sleep(for: .milliseconds(180))
        }
        let closed = await workspace.disconnectAll(force: true)
        XCTAssertTrue(closed)
        for session in sessions {
            let page = try await store.historyTail(session.activeHistorySegment, childID: nil, before: nil, limit: 8)
            XCTAssertFalse(page.messages.isEmpty)
        }
    }
}
