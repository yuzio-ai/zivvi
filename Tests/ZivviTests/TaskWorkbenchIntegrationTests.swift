@testable import ACPRuntimeAdapter
import AgentRuntimeCore
import Foundation
import OrchestrationCore
import WorkspacePersistence
import XCTest
@testable import Zivvi

@MainActor final class TaskWorkbenchIntegrationTests: XCTestCase {
    func testTypedTabPreservesSelectedConversationAndEditors() {
        let tabs = WorkbenchTabsModel()
        let first = UUID(), second = UUID()
        tabs.openConversation(first)
        tabs.openTasks()
        tabs.openTasks()
        tabs.syncActiveConversation(second)
        XCTAssertEqual(tabs.centralTabs, [.session(first), .tasks])
        XCTAssertEqual(tabs.activeDestination, .tasks)
        XCTAssertNil(tabs.activeConversationID)
        tabs.openConversation(second)
        tabs.openTasks()
        tabs.closeConversation(first)
        XCTAssertEqual(tabs.activeDestination, .tasks)
        tabs.closeTasks()
        XCTAssertEqual(tabs.activeConversationID, second)
        tabs.pruneConversations(validIDs: [])
        XCTAssertTrue(tabs.centralTabs.isEmpty)
        XCTAssertTrue(tabs.editorTabs.isEmpty)
    }

    func testBackgroundFakeTurnAndDraftSurviveClosingTaskTab() async throws {
        let root = try makeStoreFixtureDirectory()
        let store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("workspace.store"))
        let project = ProjectRecord(path: root.path)
        let session = SessionReference(projectID: project.id, runtimeID: "acp:fixture")
        var state = WorkspaceSnapshot()
        state.projects = [project]
        state.sessions = [session]
        state.preferences.acpAgents = [.init(id: session.runtimeID, name: "Fake", executablePath: "/unused")]
        state.revision = 1
        try await store.save(state)
        let workspace = WorkspaceController(store: store) { _, _ in FakeRuntime() }
        await workspace.start()
        await workspace.select(session.id)
        await workspace.send(session.id, submitted: .init(text: "处理工作"))
        let controller = try XCTUnwrap(workspace.execution(for: session.id))
        controller.draft = "保留的草稿"
        controller.draftFiles = [root.appendingPathComponent("pending.txt")]
        let tabs = WorkbenchTabsModel()
        tabs.openConversation(session.id)
        tabs.openTasks()
        workspace.isTaskPageVisible = true
        let dashboard = TaskDashboardModel()
        await dashboard.reload(projects: [project], domain: workspace.tasks)
        XCTAssertTrue(dashboard.records.isEmpty)
        XCTAssertEqual(tabs.backgroundRuns(in: workspace), [session.id])
        tabs.toggleStatistics(in: workspace)
        XCTAssertEqual(tabs.activeDestination, .session(session.id))
        XCTAssertTrue(workspace.usageExpanded)
        tabs.openTasks()
        tabs.openHistory(.init(projectID: project.id, anchor: .segment(session.activeHistorySegment)))
        XCTAssertTrue(tabs.browsingSavedWork)
        XCTAssertEqual(tabs.backgroundRuns(in: workspace), [session.id])
        XCTAssertEqual(controller.draftFiles.map(\.lastPathComponent), ["pending.txt"])
        XCTAssertEqual(workspace.executionIDs, [session.id])
        let obsolete = tabs.reveal(session.id, in: workspace)
        tabs.openTasks()
        await obsolete.value
        XCTAssertEqual(tabs.activeDestination, .tasks)
        await tabs.reveal(session.id, in: workspace).value
        XCTAssertEqual(tabs.activeDestination, .session(session.id))
        XCTAssertTrue(tabs.backgroundRuns(in: workspace).isEmpty)
        tabs.closeTasks()
        workspace.isTaskPageVisible = false
        XCTAssertEqual(workspace.selected?.id, tabs.activeConversationID)
        XCTAssertEqual(workspace.executionIDs, [session.id])
        XCTAssertEqual(controller.draft, "保留的草稿")
        XCTAssertNotEqual(controller.phase, .stopping)
        let result = await workspace.disconnectAll(force: true)
        XCTAssertTrue(result)
    }

    func testSharedTransportLossRevokesLiveRelaysBeforeProcessCleanup() async throws {
        let root = try makeStoreFixtureDirectory()
        let store = try SwiftDataWorkspaceStore(url: root.appendingPathComponent("workspace.store"))
        let project = ProjectRecord(path: root.path)
        let sessions = (0..<2).map { _ in SessionReference(projectID: project.id, runtimeID: "acp:fixture") }
        var state = WorkspaceSnapshot()
        state.projects = [project]
        state.sessions = sessions
        state.preferences.acpAgents = [.init(id: "acp:fixture", name: "Synthetic", executablePath: "/usr/bin/python3")]
        state.revision = 1
        try await store.save(state)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Verification/Fixtures/fake-acp.py")
        let gate = root.appendingPathComponent("release")
        let receipt = root.appendingPathComponent("events")
        let config = ACPConfiguration(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                      arguments: ["-u", fixture.path, "--v1-extended", "--task-eof-gate", gate.path,
                                                  "--receipt-path", receipt.path], workspace: root, runtimeID: "acp:fixture")
        for force in [false, true] {
            let pool = ACPConnectionPool()
            addTeardownBlock {
                try? Data().write(to: gate)
                _ = await pool.shutdown(force: true)
            }
            await pool.configure([config], receipts: root, sequence: 1)
            var peers: [ACPRuntime] = []
            var scopes: [WorkAccess] = []
            var relays: [TaskMCPTestClient] = []
            var servers: [TaskMCPServer] = []
            for session in sessions {
                let target = WorkContext(projectID: project.id, taskID: UUID())
                let access = WorkAccess(agent: session.runtimeID, segment: session.activeHistorySegment,
                                        childID: nil, boundTo: target)
                let server = try TaskMCPServer(domain: store, access: access) { _ in }
                let endpoint = ACPWorkToolsEndpoint(socketPath: server.socketPath, revoke: { server.revoke() })
                let runtime = ACPRuntime(configuration: config, pool: pool, workTools: endpoint)
                _ = try await runtime.connect()
                server.activate()
                let client = try TaskMCPTestClient(server)
                try client.initialize()
                XCTAssertEqual(try client.value("task_context")["revision"] as? Int, 0)
                peers.append(runtime)
                relays.append(client)
                scopes.append(access)
                servers.append(server)
            }
            let impact = await peers[0].sharedConnectionImpact()
            XCTAssertEqual(impact?.runtimeIDs.count, 2)
            if force {
                let acquired = try await pool.connection(for: config)
                let host = try XCTUnwrap(acquired)
                XCTAssertFalse(host.authorizeForce(matching: [peers[0].instanceID]))
                XCTAssertTrue(host.authorizeForce(matching: Set(peers.map(\.instanceID))))
                // Check before beginning process termination.
            } else {
                let beforeFailure = ContinuousClock.now
                _ = try await peers[0].send(.init(text: "End synthetic ACP stream"))
                try await wait("revoke both leases on ACP EOF", receipt) {
                    servers.allSatisfy { !FileManager.default.fileExists(atPath: $0.socketPath) }
                }
                XCTAssertLessThan(beforeFailure.duration(to: .now), .seconds(5), "The fixture cleanup gate waits ten seconds")
                try Data().write(to: gate)
            }
            for access in scopes { XCTAssertThrowsError(try access.whileAuthorized {}) }
            XCTAssertTrue(servers.allSatisfy { !FileManager.default.fileExists(atPath: $0.socketPath) })
            withExtendedLifetime(relays) {}
            _ = await pool.shutdown(force: true)
        }
    }

    func testSyntheticACPThroughHostAndCommittedDashboard() async throws {
        let root = try makeStoreFixtureDirectory()
        let settings = AppSettings(arguments: ["--state-dir", root.path], applicationSupport: root)
        XCTAssertFalse(settings.fake, "Run with an isolated diagnostic directory and a synthetic ACP process")
        let store = try SwiftDataWorkspaceStore(url: settings.stateURL)
        let project = ProjectRecord(path: root.path)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Verification/Fixtures/fake-acp.py")
        let receiptFile = root.appendingPathComponent("observations.jsonl")
        let profile = RuntimeAgentProfile(id: "acp:task-fixture", name: "Synthetic", executablePath: "/usr/bin/python3",
                                         arguments: [fixture.path, "--v1-extended", "--task-workspace", "--receipt-path", receiptFile.path])
        let session = SessionReference(projectID: project.id, runtimeID: profile.id)
        let ordinary = SessionReference(projectID: project.id, runtimeID: profile.id)
        var snapshot = WorkspaceSnapshot()
        snapshot.projects = [project]
        snapshot.sessions = [session, ordinary]
        snapshot.preferences.acpAgents = [profile]
        snapshot.revision = 1
        try await store.save(snapshot)
        guard case .acquired(let lock) = try WorkspaceLaunchLock.acquire(for: settings.stateURL) else {
            return XCTFail("isolated launch lock")
        }
        let workspace = try await settings.bootstrap(with: lock, store: store)
        addTeardownBlock { @MainActor in
            _ = await workspace.disconnectAll(force: true)
            _ = await settings.stopACPConnections(force: true)
        }
        let dashboard = TaskDashboardModel()
        let updates = Task { await dashboard.watch(projects: [project], domain: workspace.tasks) }
        defer { updates.cancel() }
        let target = WorkContext(projectID: project.id, taskID: UUID())
        await workspace.select(session.id)
        settings.taskTools.authorize(target, for: session)
        await workspace.send(session.id, submitted: .init(text: "创建任务并关联本会话"))
        try await wait("committed create", receiptFile) { dashboard.records.first?.revision == 1 }
        let task = try XCTUnwrap(dashboard.records.first)
        XCTAssertEqual(task.id, target.taskID)
        XCTAssertEqual(task.facts.links.count, 1)
        dashboard.open(task)
        for grouping in TaskDashboardGrouping.allCases {
            dashboard.grouping = grouping
            XCTAssertEqual(dashboard.groups.flatMap(\.tasks), [task])
        }
        try await wait("turn idle", receiptFile) { workspace.execution(for: session.id)?.phase == .idle }
        await workspace.send(session.id, submitted: .init(text: "开始任务"))
        try await wait("active detail", receiptFile) { dashboard.selectedTask?.state == .active }
        XCTAssertEqual(dashboard.selectedTask?.revision, 2)
        try await wait("second turn idle", receiptFile) { workspace.execution(for: session.id)?.phase == .idle }
        await workspace.send(session.id, submitted: .init(text: "仅回复已完成"))
        try await wait("unsubmitted claim", receiptFile) {
            self.contains("任务已完成", in: receiptFile) && workspace.execution(for: session.id)?.phase == .idle
        }
        XCTAssertEqual(dashboard.selectedTask?.state, .active)
        XCTAssertEqual(settings.taskTools.grants[session.id]?.events, [.discovered, .skillRead, .invoked, .committed])
        await workspace.send(ordinary.id, submitted: .init(text: "创建任务并关联本会话"))
        try await wait("second session received no grant", receiptFile) {
            self.contains("未获创建授权", in: receiptFile) && workspace.execution(for: ordinary.id)?.phase == .idle
        }
        XCTAssertEqual(dashboard.records.count, 1)
        let tabs = WorkbenchTabsModel()
        let grant = try XCTUnwrap(settings.taskTools.grants[session.id])
        let instance = try XCTUnwrap(workspace.execution(for: session.id)?.runtimeInstanceID)
        let selectedBefore = workspace.selected?.id
        tabs.openHistory(.init(projectID: project.id, anchor: .segment(ordinary.activeHistorySegment)))
        let foreign = try XCTUnwrap(tabs.activeHistory)
        _ = try await WorkHistorySlice.read(foreign, session: ordinary, reader: workspace.history)
        XCTAssertEqual(workspace.selected?.id, selectedBefore)
        XCTAssertEqual(settings.taskTools.confirmedContext(for: session, instance: instance), target)
        XCTAssertEqual(settings.taskTools.grants[session.id]?.id, grant.id)
        XCTAssertNil(settings.taskTools.confirmedContext(for: ordinary, instance: instance))
        XCTAssertNil(settings.taskTools.confirmedContext(for: session, instance: UUID()))
        // The ordinary session can offer concrete plans, but has no task grant.
        await workspace.select(ordinary.id)
        func ask(_ text: String, reply: String) async throws {
            let before = (try? Data(contentsOf: receiptFile).count) ?? 0
            await workspace.send(ordinary.id, submitted: .init(text: text))
            try await wait(reply, receiptFile) {
                guard workspace.execution(for: ordinary.id)?.phase == .idle,
                      let data = try? Data(contentsOf: receiptFile), data.count > before else { return false }
                return data.dropFirst(before).split(separator: 10).contains {
                    let observation = try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
                    return (observation?["detail"] as? [String: Any])?["reply"] as? String == reply
                }
            }
        }
        try await ask("发布待忽略方案", reply: "方案：为合成项目编写检查并验收。 发布待忽略方案")
        try await ask("提出未读指引建议", reply: "方案建议：available")
        let unproven = try XCTUnwrap(settings.guidance.entries.values.first)
        XCTAssertFalse(settings.semanticGuidance.canCreate(unproven, workspace: workspace))
        try await ask("提出语义建议", reply: "方案建议：available")
        let ignored = try XCTUnwrap(settings.guidance.entries.values.first)
        try settings.guidance.dismiss(ignored.item)
        try await ask("发布待忽略方案", reply: "方案：为合成项目编写检查并验收。 发布待忽略方案")
        try await ask("提出语义建议", reply: "方案建议：dismissed")
        XCTAssertEqual(settings.guidance.entries.count, 1)
        XCTAssertEqual(settings.guidance.entries[ignored.item.key]?.operationID, ignored.operationID)
        try await ask("发布具体方案", reply: "方案：为合成项目编写检查并验收。 发布具体方案")
        try await ask("提出语义建议", reply: "方案建议：available")
        let proposed = try XCTUnwrap(settings.guidance.entries.values.first { $0.state == .available })
        XCTAssertEqual(dashboard.records.count, 1)
        XCTAssertTrue(settings.semanticGuidance.canCreate(proposed, workspace: workspace))
        let execution = try XCTUnwrap(workspace.execution(for: ordinary.id))
        execution.draft = "保留已有草稿"
        execution.draftFiles = [receiptFile]
        try await settings.semanticGuidance.create(proposed, workspace: workspace)
        try await wait("confirmed scoped create", receiptFile) {
            settings.guidance.entries[proposed.item.key]?.state == .succeeded && dashboard.records.count == 2 && execution.phase == .idle
        }
        XCTAssertEqual(execution.draft, "保留已有草稿")
        XCTAssertEqual(execution.draftFiles, [receiptFile])
        let created = try XCTUnwrap(dashboard.records.first { $0.id == proposed.item.target.taskID })
        guard case let .create(source, _, _, _) = proposed.item.action else { return XCTFail("Expected plan") }
        XCTAssertEqual(created.facts.links.map(\.anchor), [.message(source)])
        XCTAssertEqual(created.changes.first?.operationID, proposed.operationID)
        XCTAssertNil(settings.taskTools.grants[ordinary.id])

        try await ask("发布不调用工具的方案", reply: "方案：为合成项目编写检查并验收。 发布不调用工具的方案")
        try await ask("提出语义建议", reply: "方案建议：available")
        let skipped = try XCTUnwrap(settings.guidance.entries.values.first { $0.state == .available })
        try await settings.semanticGuidance.create(skipped, workspace: workspace)
        try await wait("ended without writing", receiptFile) {
            settings.guidance.entries[skipped.item.key]?.state == .failed && execution.phase == .idle
        }
        try await ask("创建任务并关联本会话", reply: "未获创建授权")
        XCTAssertEqual(dashboard.records.count, 2)
        let impact = await workspace.execution(for: session.id)?.sharedConnectionImpact()
        XCTAssertEqual(impact?.runtimeIDs.count, 2)
        let server = try XCTUnwrap(settings.taskTools.grants[session.id]?.server)
        let closed = await workspace.disconnectAll()
        XCTAssertTrue(closed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.socketPath))
        let removed = await settings.removeACPAgent(id: profile.id)
        XCTAssertTrue(removed)
        let stopped = await settings.stopACPConnections(force: true)
        XCTAssertTrue(stopped)
        let reopened = try SwiftDataWorkspaceStore(url: settings.stateURL)
        let saved = try await reopened.load()
        XCTAssertFalse((saved.preferences.acpAgents ?? []).contains { $0.id == profile.id })
        let restarted = TaskDashboardModel()
        await restarted.reload(projects: saved.projects, domain: reopened)
        XCTAssertEqual(restarted.records, dashboard.records)
        let history = try await reopened.historyTail(session.activeHistorySegment, childID: nil, before: nil, limit: 40)
        let last = try XCTUnwrap(history.messages.last)
        let offline = WorkHistoryLocation(projectID: project.id, anchor: .message(last.reference), origin: target)
        let local = try await WorkHistorySlice.read(offline, session: saved.sessions.first { $0.id == session.id }, reader: reopened)
        XCTAssertEqual(local.page.messages.first?.reference, last.reference)
    }

    func testDistinctACPAgentsResumeSamePhaseThroughFreshToolsAndExactPriorHistory() async throws {
        let root = try makeStoreFixtureDirectory()
        let settings = AppSettings(arguments: ["--state-dir", root.path], applicationSupport: root)
        let store = try SwiftDataWorkspaceStore(url: settings.stateURL)
        let project = ProjectRecord(path: root.path)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Verification/Fixtures/fake-acp.py")
        let receiptFile = root.appendingPathComponent("observations.jsonl")
        let profiles = ["first", "second"].map {
            RuntimeAgentProfile(id: "acp:continuity-" + $0, name: $0, executablePath: "/usr/bin/python3",
                                arguments: [fixture.path, "--v1-extended", "--task-workspace", "--receipt-path", receiptFile.path])
        }
        let first = SessionReference(projectID: project.id, runtimeID: profiles[0].id)
        var state = WorkspaceSnapshot()
        state.projects = [project]
        state.sessions = [first]
        state.preferences.acpAgents = profiles
        state.revision = 1
        try await store.save(state)
        let target = WorkContext(projectID: project.id, taskID: UUID())
        let phase = WorkPhaseSeed(id: UUID(), plan: .init("持续工作", goal: "合成阶段目标"))
        let sibling = WorkPhaseSeed(id: UUID(), plan: .init("单独工作", goal: "兄弟阶段私有内容"))
        let scope = WorkContext(projectID: project.id, taskID: target.taskID, phaseID: phase.id)
        let user = WorkAccess(userIn: project.id)
        let create = WorkRequest(.create(.init("工程", goal: "交付"), phases: [phase, sibling], links: []),
                                 target: target, expectedRevision: 0, operationID: UUID(), reason: "fixture")
        guard case .committed = await store.submit(create, access: user) else { return XCTFail("seed task") }
        guard case .acquired(let lock) = try WorkspaceLaunchLock.acquire(for: settings.stateURL) else {
            return XCTFail("isolated launch lock")
        }
        let workspace = try await settings.bootstrap(with: lock, store: store)
        addTeardownBlock { @MainActor in
            _ = await workspace.disconnectAll(force: true)
            _ = await settings.stopACPConnections(force: true)
        }
        await workspace.select(first.id)
        settings.taskTools.authorize(scope, for: first)
        await workspace.send(first.id, submitted: .init(text: "接续验收：原智能体"))
        try await wait("first ACP committed", receiptFile) {
            guard let execution = workspace.execution(for: first.id), execution.phase == .idle else { return false }
            return self.contains("原智能体决策已提交", in: receiptFile) &&
                execution.transcript.contains { $0.kind == .assistant && $0.text.contains("原智能体决策已提交") }
        }
        let savedHistory = await workspace.flush()
        XCTAssertTrue(savedHistory)
        let old = try XCTUnwrap(settings.taskTools.grants[first.id]?.server)
        let closed = await workspace.disconnectAll()
        XCTAssertTrue(closed)
        XCTAssertFalse(old.isActive)
        let history = try await store.historyTail(first.activeHistorySegment, childID: nil, before: nil, limit: 8)
        let source = try XCTUnwrap(history.messages.first { $0.item.kind == .assistant && $0.item.text.contains("原智能体决策已提交") })
        let link = WorkRequest(.link(.init(.message(source.reference), purpose: "前置结果")),
                               target: scope, expectedRevision: 2, operationID: UUID(), reason: "Share one reviewed source")
        guard case .committed = await store.submit(link, access: user) else { return XCTFail("link source") }
        let removed = await settings.removeACPAgent(id: first.runtimeID)
        XCTAssertTrue(removed)
        let directory = WorkspaceController.canonicalPath(project.path)
        let read = try await store.continuitySnapshot(scope, directory: directory, access: user)
        let reviewed = try XCTUnwrap(read)
        let material = WorkContinuationSelection(target: scope, revision: reviewed.revision, directory: directory,
                                                  summary: reviewed.text, evidence: [], note: "Read the predecessor result on demand.")
        let secondID = try await workspace.createContinuationSession(material, runtimeID: profiles[1].id)
        let savedLibrary = try await store.load()
        let second = try XCTUnwrap(savedLibrary.sessions.first { $0.id == secondID })
        XCTAssertEqual(second.workContinuation?.materials, material)
        XCTAssertNil(second.runtimeSessionID)
        XCTAssertNil(workspace.execution(for: secondID))
        XCTAssertNil(settings.taskTools.grants[second.id])
        await workspace.select(second.id)
        settings.taskTools.authorize(scope, for: second)
        await workspace.send(second.id, submitted: .init(text: "接续验收：新智能体"))
        try await wait("new ACP committed after reading prior Agent's exact evidence", receiptFile) {
            self.contains("新智能体接续已提交", in: receiptFile) && workspace.execution(for: second.id)?.phase == .idle
        }
        let fresh = try XCTUnwrap(settings.taskTools.grants[second.id]?.server)
        XCTAssertNotEqual(old.socketPath, fresh.socketPath)
        let saved = try await store.phase(scope, access: user)
        XCTAssertEqual(saved?.revision, 4)
        let authors = saved?.changes.compactMap { change -> WorkAuthor? in
            guard case .command(.decide) = change.kind else { return nil }
            return change.stamp.author
        }
        XCTAssertEqual(authors, [first, second].map { .agent(runtimeID: $0.runtimeID, segment: $0.activeHistorySegment, childID: nil) })
    }

    func testMCPIncompatibleAgentCanReopenOrdinaryDiscussionAfterExplicitOptOut() async throws {
        let root = try makeStoreFixtureDirectory()
        let suite = "test.zivvi.guidance." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, arguments: ["--state-dir", root.path], applicationSupport: root)
        let store = try SwiftDataWorkspaceStore(url: settings.stateURL)
        let project = ProjectRecord(path: root.path)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Verification/Fixtures/fake-acp.py")
        let receiptFile = root.appendingPathComponent("observations.jsonl")
        let profile = RuntimeAgentProfile(id: "acp:mcp-incompatible-fixture", name: "Synthetic", executablePath: "/usr/bin/python3",
                arguments: [fixture.path, "--task-workspace", "--reject-mcp-setup", "--receipt-path", receiptFile.path])
        let session = SessionReference(projectID: project.id, runtimeID: profile.id)
        let explicit = SessionReference(projectID: project.id, runtimeID: profile.id)
        var snapshot = WorkspaceSnapshot()
        snapshot.projects = [project]
        snapshot.sessions = [session, explicit]
        snapshot.preferences.acpAgents = [profile]
        snapshot.revision = 1
        try await store.save(snapshot)
        guard case .acquired(let lock) = try WorkspaceLaunchLock.acquire(for: settings.stateURL) else {
            return XCTFail("isolated launch lock")
        }
        let workspace = try await settings.bootstrap(with: lock, store: store)
        addTeardownBlock { @MainActor in
            _ = await workspace.disconnectAll(force: true)
            _ = await settings.stopACPConnections(force: true)
        }
        func count(_ event: String) -> Int {
            let data = (try? Data(contentsOf: receiptFile)) ?? Data()
            return data.split(separator: 10).filter { line in
                let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
                return object?["event"] as? String == event
            }.count
        }

        await workspace.select(session.id)
        XCTAssertTrue(settings.planSuggestionsEnabled(for: profile.id))
        await workspace.send(session.id, submitted: .init(text: "仅普通讨论"))
        XCTAssertEqual(count("reject MCP setup"), 1)
        XCTAssertEqual(count("session/prompt"), 0)
        settings.setPlanSuggestionsEnabled(false, for: profile.id)
        let cold = AppSettings(defaults: defaults, arguments: ["--state-dir", root.path], applicationSupport: root)
        XCTAssertFalse(cold.planSuggestionsEnabled(for: profile.id))
        XCTAssertTrue(cold.planSuggestionsEnabled(for: "acp:other"))
        XCTAssertEqual(count("session/prompt"), 0)
        await workspace.send(session.id, submitted: .init(text: "仅普通讨论"))
        try await wait("ordinary conversation with no MCP descriptors", receiptFile) {
            self.contains("普通讨论已收到", in: receiptFile)
        }
        XCTAssertEqual(count("reject MCP setup"), 1)
        XCTAssertEqual(count("session/prompt"), 1)

        // The ordinary-conversation preference leaves the old explicit grant intact.
        await workspace.select(explicit.id)
        settings.taskTools.authorize(.init(projectID: project.id, taskID: UUID()), for: explicit)
        await workspace.send(explicit.id, submitted: .init(text: "请求任务操作"))
        XCTAssertEqual(count("reject MCP setup"), 2)
        XCTAssertEqual(count("session/prompt"), 1)
        let tasks = try await store.tasks(access: .init(userIn: project.id))
        XCTAssertTrue(tasks.isEmpty)
    }

    private func contains(_ reply: String, in file: URL) -> Bool {
        let raw = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return raw.split(separator: "\n").contains { line in
            let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            return (json?["detail"] as? [String: Any])?["reply"] as? String == reply
        }
    }

    private func wait(_ detail: String, _ receiptFile: URL, until condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let limit = clock.now + .seconds(12)
        while clock.now < limit {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        let observations = (try? String(contentsOf: receiptFile, encoding: .utf8)) ?? ""
        XCTFail("\(detail): \(observations)")
        throw WorkRefusal.missing
    }
}
