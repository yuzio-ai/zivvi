import Foundation
import SwiftUI
import OrchestrationCore

extension WorkTaskState {
    var dashboardLabel: LocalizedStringKey {
        switch self {
        case .planned: "待开始"
        case .active: "进行中"
        case .paused: "已暂停"
        case .completed: "已完成"
        case .cancelled: "已取消"
        }
    }
}
extension WorkPhaseState {
    var dashboardLabel: LocalizedStringKey {
        switch self {
        case .planned: "待开始"
        case .active: "进行中"
        case .completed: "已完成"
        case .skipped: "已跳过"
        case .cancelled: "已取消"
        }
    }
    var dashboardSymbol: String {
        switch self {
        case .planned: "circle"
        case .active: "circle.inset.filled"
        case .completed: "checkmark.circle"
        case .skipped: "arrow.forward.circle"
        case .cancelled: "minus.circle"
        }
    }
}
extension WorkExecutionState {
    var dashboardLabel: LocalizedStringKey {
        switch self {
        case .queued: "已排队"
        case .running: "执行中"
        case .succeeded: "执行成功"
        case .failed: "执行失败"
        case .interrupted: "已中断"
        case .unknown: "执行结果未知"
        }
    }
}
extension WorkAcceptanceState {
    var dashboardLabel: LocalizedStringKey {
        switch self {
        case .unverified: "待验收"
        case .passed: "验收通过"
        case .failed: "验收未通过"
        case .invalidated: "验收已失效"
        }
    }
}
extension WorkAttention {
    var dashboardLabel: LocalizedStringKey {
        switch self {
        case .blocked: "有阻塞项"
        case .needsAcceptance: "需要验收"
        case .running: "执行中"
        case .uncertainExecution: "执行结果未知"
        }
    }
}
extension WorkAuthor {
    var dashboardLabel: String {
        switch self {
        case .localUser: String(localized: "用户")
        case .agent(let runtime, _, _): String(localized: "Agent 自报 · \(runtime)")
        case .historyStore: String(localized: "本地历史")
        }
    }
}

extension WorkExecution {
    var sourceAnchor: WorkAnchor? {
        if let turn { return .turn(turn) }
        guard case .agent(_, let segment, let child) = reportedBy else { return nil }
        return child.map { .child(segment, $0) } ?? .segment(segment)
    }
}

/// The task context is the return address; the complete anchor identifies the saved work.
struct TaskHistoryDestination: Hashable {
    let context: WorkContext
    let anchor: WorkAnchor
    let unavailable: Bool

    init(context: WorkContext, anchor: WorkAnchor, task: WorkTask) {
        self.context = context
        self.anchor = anchor
        unavailable = task.unavailable.contains(anchor)
    }

    var kind: LocalizedStringKey { anchor.dashboardKind }
    var localID: UUID { anchor.dashboardLocalID }
}

extension WorkAnchor {
    var dashboardKind: LocalizedStringKey {
        switch self {
        case .session: "会话"
        case .segment: "会话段"
        case .child: "子会话"
        case .turn: "轮次"
        case .message: "消息"
        }
    }

    var dashboardLocalID: UUID {
        switch self {
        case .session(let id), .child(_, let id): id
        case .segment(let segment): segment.segmentID
        case .turn(let reference): reference.turnID
        case .message(let reference): reference.messageID
        }
    }
}

enum TaskDashboardAction: CaseIterable {
    case start, pause, resume, reopen, complete, pass, fail, invalidate, archive, unarchive
    var title: LocalizedStringKey {
        switch self {
        case .start: "开始工作"
        case .pause: "暂停任务"
        case .resume: "恢复任务"
        case .reopen: "重新打开"
        case .complete: "确认完成"
        case .pass: "验收通过"
        case .fail: "验收未通过"
        case .invalidate: "标记验收失效"
        case .archive: "归档任务"
        case .unarchive: "移出归档"
        }
    }

    func command(reason: String, evidence: [WorkAnchor]) -> WorkCommand {
        switch self {
        case .start: .start
        case .pause: .pause
        case .resume: .resume
        case .reopen: .reopen
        case .complete: .complete
        case .pass, .fail: .assess(passed: self == .pass, coverage: reason, evidence: evidence)
        case .invalidate: .invalidate
        case .archive: .archive
        case .unarchive: .unarchive
        }
    }

    static func suggestions(task: WorkTask, phase: WorkPhase?) -> [Self] {
        if task.archived { return phase == nil ? [.unarchive] : [] }
        var items: [Self] = []
        if let phase {
            switch phase.state {
            case .planned where task.state == .planned || task.state == .active: items += [.start, .complete]
            case .active where task.state == .planned || task.state == .active: items += [.complete]
            case .completed, .cancelled, .skipped:
                if task.state != .cancelled { items.append(.reopen) }
            default: break
            }
        } else {
            switch task.state {
            case .planned: items += [.start, .complete]
            case .active: items += [.pause, .complete]
            case .paused: items += [.resume]
            case .cancelled, .completed: items += [.reopen]
            }
        }
        let facts = phase?.facts ?? task.facts
        if facts.plan.requirement != nil && [.planned, .active, .paused].contains(task.state) &&
            (phase?.inPlan ?? true) { items += [.pass, .fail] }
        if [.passed, .failed].contains(facts.acceptance) { items.append(.invalidate) }
        if phase == nil { items.append(.archive) }
        return items
    }
}

struct TaskDashboardIntent: Identifiable {
    let id = UUID()
    let target: WorkContext
    let plan: WorkPlan
    let revision: Int
    let action: TaskDashboardAction
    let links: [WorkLink]
    init(_ action: TaskDashboardAction, task: WorkTask, phase: WorkPhase?) {
        self.action = action
        target = .init(projectID: task.projectID, taskID: task.id, phaseID: phase?.id)
        let facts = phase?.facts ?? task.facts
        plan = facts.plan
        revision = task.revision
        var seen = Set<WorkAnchor>()
        let observations = facts.executions.compactMap { execution in
            execution.turn.map { WorkLink(.turn($0), purpose: execution.activity) }
        }
        let previous = facts.assessment?.evidence.map { WorkLink($0.anchor, purpose: String(localized: "验收证据")) } ?? []
        links = (facts.links + observations + previous).filter { link in
            // The store can fingerprint a message or a turn. A conversation link alone has no witness.
            switch link.anchor {
            case .turn, .message: !task.unavailable.contains(link.anchor) && seen.insert(link.anchor).inserted
            default: false
            }
        }
    }
    func request(reason: String, evidence: [WorkAnchor]) -> WorkRequest {
        .init(action.command(reason: reason, evidence: evidence), target: target, expectedRevision: revision,
              operationID: id, reason: reason)
    }
}
