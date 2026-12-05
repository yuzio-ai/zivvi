import Foundation
import Observation
import OrchestrationCore

enum TaskDashboardGrouping: CaseIterable { case status, project }
enum TaskDashboardLoadState { case loading, ready, failed }
enum TaskDashboardGroupID: Hashable { case status(WorkTaskState), project(UUID) }

struct TaskDashboardGroup: Identifiable {
    let id: TaskDashboardGroupID
    let tasks: [WorkTask]
}

/// One committed snapshot feeds every group, count and detail in the window.
@MainActor @Observable final class TaskDashboardModel {
    private(set) var records: [WorkTask] = []
    private(set) var projects: [ProjectRecord] = []
    private(set) var state: TaskDashboardLoadState = .loading
    var grouping = TaskDashboardGrouping.status
    var search = ""
    var showingArchived = false
    var collapsed: Set<TaskDashboardGroupID> = []
    var topRow: UUID?
    private(set) var selectedContext: WorkContext?
    private(set) var inFlight = false
    private(set) var uncertainRequest: WorkRequest?
    private(set) var outcome: WorkOutcome?
    @ObservationIgnored private var generation: UInt = 0

    var selectedTask: WorkTask? {
        guard let selectedContext else { return nil }
        return records.first { $0.id == selectedContext.taskID && $0.projectID == selectedContext.projectID }
    }

    var groups: [TaskDashboardGroup] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = records.filter {
            $0.archived == showingArchived &&
            (query.isEmpty || $0.facts.plan.title.localizedCaseInsensitiveContains(query) ||
             projectName($0.projectID).localizedCaseInsensitiveContains(query))
        }
        switch grouping {
        case .status:
            let buckets = Dictionary(grouping: visible, by: \.state)
            return [WorkTaskState.active, .planned, .paused, .completed, .cancelled].compactMap { state in
                buckets[state].map { TaskDashboardGroup(id: .status(state), tasks: $0) }
            }
        case .project:
            let buckets = Dictionary(grouping: visible, by: \.projectID)
            return projects.compactMap { project in
                buckets[project.id].map { TaskDashboardGroup(id: .project(project.id), tasks: $0) }
            }
        }
    }

    func projectName(_ id: UUID) -> String { projects.first { $0.id == id }?.displayName ?? id.uuidString }
    func open(_ task: WorkTask) {
        selectedContext = .init(projectID: task.projectID, taskID: task.id)
        outcome = nil
    }
    func back() {
        selectedContext = nil
        outcome = nil
    }

    /// Register before the first read so a commit racing initial presentation is reread.
    func watch(projects: [ProjectRecord], domain: (any TaskWorkspace)?) async {
        let commits = NotificationCenter.default.notifications(named: .workTasksDidCommit)
        await reload(projects: projects, domain: domain)
        for await _ in commits {
            if Task.isCancelled { return }
            await reload(projects: projects, domain: domain)
        }
    }

    func reload(projects: [ProjectRecord], domain: (any TaskWorkspace)?) async {
        generation &+= 1
        let started = generation
        do {
            guard let domain else { throw WorkRefusal.missing }
            var tasks: [WorkTask] = []
            for project in projects {
                try Task.checkCancellation()
                tasks += try await domain.tasks(access: .init(userIn: project.id))
            }
            guard started == generation, !Task.isCancelled else { return }
            self.projects = projects
            records = tasks.sorted {
                let a = $0.changes.last?.stamp.date ?? .distantPast
                let b = $1.changes.last?.stamp.date ?? .distantPast
                return a != b ? a > b : $0.id.uuidString < $1.id.uuidString
            }
            state = .ready
            if selectedTask == nil { selectedContext = nil }
        } catch {
            guard started == generation, !Task.isCancelled else { return }
            records = []
            state = .failed
        }
    }

    /// The sheet captures target and revision when opened. A newer snapshot cannot retarget the intent.
    func submit(_ request: WorkRequest, domain: any TaskWorkspace) async {
        guard !inFlight, uncertainRequest == nil else { return }
        inFlight = true
        defer { inFlight = false }
        let access = WorkAccess(userIn: request.target.projectID)
        let result = await domain.submit(request, access: access)
        uncertainRequest = result == .unknown ? request : nil
        outcome = result
    }

    func recover(domain: any TaskWorkspace) async {
        guard !inFlight, let request = uncertainRequest else { return }
        inFlight = true
        defer { inFlight = false }
        let access = WorkAccess(userIn: request.target.projectID)
        do {
            // An authoritative absence permits replay of this exact request and operation ID.
            let stored = try await domain.outcome(for: request.operationID, target: request.target, access: access)
            let result: WorkOutcome
            if let stored { result = stored } else { result = await domain.submit(request, access: access) }
            uncertainRequest = result == .unknown ? request : nil
            outcome = result
        } catch { outcome = .unknown }
    }

    #if DEBUG
    func installPreview(projects: [ProjectRecord], tasks: [WorkTask], state: TaskDashboardLoadState) {
        self.projects = projects
        records = tasks
        self.state = state
    }
    #endif
}
