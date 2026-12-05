#if DEBUG
import SwiftUI
import OrchestrationCore

/// Preview data is built by the Phase 2 transition function. No store or runtime is opened.
enum TaskDashboardScenario: CaseIterable {
    case empty, loading, failure, simple, parallel, completed, invalidated, longTitle

    static let session = SessionReference(id: UUID(uuidString: "00000000-0000-4000-8000-000000000090")!,
                                          projectID: WorkTaskFixtures.projectID, runtimeID: "preview-agent", title: "历史恢复验证")

    @MainActor func model() throws -> TaskDashboardModel {
        let project = ProjectRecord(id: WorkTaskFixtures.projectID, path: "/preview/Zivvi")
        var tasks: [WorkTask] = []
        switch self {
        case .empty, .loading, .failure: break
        default:
            var task = try WorkTaskFixtures.snapshot(parallel: self == .parallel)
            let target = WorkContext(projectID: project.id, taskID: task.id)
            let anchor = WorkAnchor.message(.init(segment: Self.session.activeHistorySegment, childID: nil,
                                                 messageID: UUID(uuidString: "00000000-0000-4000-8000-000000000091")!))
            func apply(_ command: WorkCommand, phase: UUID? = nil, author: WorkAuthor = .localUser, evidence: [WorkEvidence] = []) throws {
                let context = WorkContext(projectID: target.projectID, taskID: target.taskID, phaseID: phase)
                let request = WorkRequest(command, target: context, expectedRevision: task.revision,
                                          operationID: UUID(), reason: "Preview")
                task = try WorkTask.applying(request, to: task, author: author,
                                            date: Date(timeIntervalSince1970: 0), evidence: evidence)
            }
            switch self {
            case .parallel:
                let session = Self.session
                let author = WorkAuthor.agent(runtimeID: session.runtimeID, segment: session.activeHistorySegment, childID: nil)
                for phase in task.phases {
                    try apply(.link(.init(.segment(session.activeHistorySegment), purpose: "验证会话")), phase: phase.id)
                }
                try apply(.reportExecution(id: UUID(), activity: "读取已保存的记录", state: .succeeded),
                          phase: WorkTaskFixtures.firstPhaseID, author: author)
                try apply(.reportExecution(id: UUID(), activity: "检查提交回执", state: .running),
                          phase: WorkTaskFixtures.secondPhaseID, author: author)
            case .completed: try apply(.complete)
            case .invalidated:
                try apply(.edit(.init("本地历史恢复", goal: "恢复项目工作", requirement: "核对保存的会话")))
                try apply(.link(.init(anchor, purpose: "验收记录")))
                try apply(.assess(passed: true, coverage: "已核对会话", evidence: [anchor]),
                          evidence: [.init(anchor, fingerprint: "fixture")])
                try apply(.complete)
                task.historyChanged(removed: [anchor], changed: [], date: Date(timeIntervalSince1970: 1))
            case .longTitle:
                try apply(.edit(.init("核对多个项目的离线会话、执行记录与历史证据，在相同的任务工作区验证恢复结果和长期保存的验收条件", goal: "恢复项目工作")))
            default: break
            }
            tasks = [task]
        }
        let model = TaskDashboardModel()
        model.installPreview(projects: [project], tasks: tasks, state: self == .loading ? .loading : self == .failure ? .failed : .ready)
        if self == .parallel || self == .invalidated, let task = tasks.first { model.open(task) }
        return model
    }
}

@MainActor struct TaskDashboardPreview: View {
    @State private var model: TaskDashboardModel?
    let sessions: [SessionReference]
    init(scenario: TaskDashboardScenario) {
        sessions = scenario == .parallel ? [TaskDashboardScenario.session] : []
        _model = State(initialValue: try? scenario.model())
    }
    var body: some View {
        if let model {
            TaskDashboardPage(model: model, sessions: sessions, domain: nil, retry: {})
        } else {
            Text(verbatim: "Invalid preview fixture")
        }
    }
}

#Preview("Empty") { TaskDashboardPreview(scenario: .empty).frame(width: 720, height: 420) }
#Preview("Loading") { TaskDashboardPreview(scenario: .loading).frame(width: 440, height: 350) }
#Preview("Failure") { TaskDashboardPreview(scenario: .failure).frame(width: 440, height: 350) }
#Preview("No phases") { TaskDashboardPreview(scenario: .simple).frame(width: 600, height: 420) }
#Preview("Parallel · dark") {
    TaskDashboardPreview(scenario: .parallel).frame(width: 600, height: 600).preferredColorScheme(.dark)
}
#Preview("Completed") { TaskDashboardPreview(scenario: .completed).frame(width: 600, height: 420) }
#Preview("Invalidated evidence") { TaskDashboardPreview(scenario: .invalidated).frame(width: 600, height: 600) }
#Preview("Long title · narrow") {
    TaskDashboardPreview(scenario: .longTitle).frame(width: 320, height: 440).zivviTypography(.extraLarge)
}
#endif
