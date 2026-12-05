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
    var phaseExpansion: [WorkContext: Bool] = [:]
    var detailPositions: [UUID: CGFloat] = [:]
    var phaseJump: (id: UUID, context: WorkContext)?
    var historyExpanded: Set<UUID> = []
    struct ExecutionLocation: Hashable {
        let context: WorkContext
        let id: UUID
    }
    var expandedExecutions: Set<ExecutionLocation> = []

    func showExecution(_ location: ExecutionLocation) {
        guard let task = records.first(where: { $0.projectID == location.context.projectID && $0.id == location.context.taskID }) else { return }
        let facts: WorkFacts?
        if let phase = location.context.phaseID { facts = task.phases.first { $0.id == phase }?.facts }
        else { facts = task.facts }
        guard facts?.executions.contains(where: { $0.id == location.id }) == true else { return }
        if selectedTask?.id != task.id { reveal(location.context) }
        if location.context.phaseID != nil { phaseExpansion[location.context] = true }
        expandedExecutions.insert(location)
    }

    func reveal(_ target: WorkContext, restoring: Bool = false) {
        guard let task = records.first(where: { $0.projectID == target.projectID && $0.id == target.taskID }),
              target.phaseID == nil || task.phases.contains(where: { $0.id == target.phaseID }) else { return }
        selectedContext = target
        phaseJump = nil
        if target.phaseID != nil && !restoring {
            phaseExpansion[target] = true
            phaseJump = (UUID(), target)
        }
        outcome = nil
    }

    struct Relation: Identifiable {
        let id: WorkContext
        let label: String
        let current: Bool
    }

    func relations(projectID: UUID, anchor: WorkAnchor, current: WorkContext?, ancestors: [WorkAnchor] = []) -> [Relation] {
        var result: [Relation] = []
        let wholeRoot = anchor == .session(anchor.sessionID)
        let parentScopes = Set(ancestors)
        for task in records where task.projectID == projectID {
            func append(_ phase: WorkPhase?) {
                let context = WorkContext(projectID: projectID, taskID: task.id, phaseID: phase?.id)
                let facts = phase?.facts ?? task.facts
                let anchors = facts.links.map(\.anchor) + facts.executions.compactMap(\.sourceAnchor) +
                    (facts.assessment?.evidence.map(\.anchor) ?? [])
                let matches = anchors.filter { saved in
                    guard !task.unavailable.contains(saved), saved.sessionID == anchor.sessionID else { return false }
                    if wholeRoot { return true }
                    guard saved.segment == nil || saved.segment == anchor.segment else { return false }
                    if saved.childID == anchor.childID { return true }
                    guard let segment = anchor.segment else { return false }
                    return parentScopes.contains(saved.childID.map { .child(segment, $0) } ?? .segment(segment))
                }
                guard !matches.isEmpty || context == current else { return }
                var label = [task.facts.plan.title, phase?.facts.plan.title].compactMap { $0 }.joined(separator: " · ")
                if !matches.isEmpty, !matches.contains(where: { $0.childID == anchor.childID }) {
                    label = wholeRoot ? String(localized: "子会话关联 · \(label)") : String(localized: "上级会话关联 · \(label)")
                }
                result.append(.init(id: context, label: label, current: context == current))
            }
            append(nil)
            for phase in task.phases { append(phase) }
        }
        return result
    }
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
        phaseJump = nil
        selectedContext = .init(projectID: task.projectID, taskID: task.id)
        outcome = nil
    }
    func back() {
        phaseJump = nil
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
