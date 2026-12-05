import CryptoKit
import Foundation
import SwiftUI
import OrchestrationCore

/// A suggestion is a projection. Only the journal's confirmed action may change the underlying task.
struct GuidancePresentation: Equatable {
    let item: GuidanceItem
    let title: String

    static func derive(task: WorkTask, context: WorkContext, segment: HistorySegment, handoffAgents: [String] = []) -> Self? {
        guard context.taskID == task.id, context.projectID == task.projectID,
              !task.archived, task.state == .active || task.state == .planned else { return nil }
        let scoped = context.phaseID.flatMap { id in task.phases.first { $0.id == id } }
        guard context.phaseID == nil || scoped?.inPlan == true else { return nil }
        func blocked(_ facts: WorkFacts) -> Bool {
            facts.blockers.contains { !$0.resolved } ||
            facts.executions.contains { [.queued, .running, .unknown].contains($0.state) }
        }
        guard !blocked(task.facts), scoped.map({ !blocked($0.facts) }) ?? true else { return nil }
        let inPlan = task.phases.filter(\.inPlan)
        func make(_ action: GuidanceAction, _ phase: WorkPhase?, extra: [String] = []) -> Self? {
            let target = WorkContext(projectID: task.projectID, taskID: task.id, phaseID: phase?.id)
            if let command = action.command {
                let request = WorkRequest(command, target: target, expectedRevision: task.revision,
                                          operationID: task.id, reason: "Guidance eligibility")
                guard (try? WorkTask.applying(request, to: task, author: .localUser, date: .distantPast)) != nil else { return nil }
            }
            let scope = phase?.facts ?? task.facts
            // Unrelated notes, sorting, titles and new transcript messages never reset a dismissal.
            let epoch = task.changes.last { change in
                guard change.phaseID == phase?.id else { return false }
                switch change.kind {
                case .command(.start), .command(.complete), .command(.reopen), .command(.cancel),
                     .command(.skip), .command(.resume), .command(.assess), .command(.invalidate): return true
                default: return false
                }
            }?.stamp.revision ?? 0
            var parts = [segment.sessionID.uuidString, segment.segmentID.uuidString, task.projectID.uuidString,
                         task.id.uuidString, phase?.id.uuidString ?? "", String(describing: action), String(epoch),
                         task.state.rawValue, phase?.state.rawValue ?? "", scope.acceptance.rawValue]
            parts += [scope.plan.requirement ?? "", scope.plan.candidate ?? ""] + extra
            let key = "rules-" + SHA256.hash(data: Data(parts.map { "\($0.utf8.count):\($0)" }.joined().utf8))
                .map { String(format: "%02x", $0) }.joined()
            return .init(item: .init(key: key, segment: segment, target: target, revision: task.revision, action: action),
                         title: scope.plan.title)
        }
        if !handoffAgents.isEmpty { return make(.handoff, scoped, extra: handoffAgents.sorted()) }
        func needsReview(_ facts: WorkFacts) -> Bool { facts.plan.requirement != nil && facts.acceptance != .passed }
        func phaseAction(_ phase: WorkPhase) -> GuidanceAction? {
            guard !blocked(phase.facts), phase.state != .completed else { return nil }
            if phase.facts.acceptance == .invalidated { return .review }
            if phase.state == .planned { return .start }
            if needsReview(phase.facts) { return .review }
            if phase.facts.acceptance != .passed, let last = phase.facts.executions.last, [.failed, .interrupted].contains(last.state) { return nil }
            return .complete
        }
        if let scoped, scoped.state != .completed { return phaseAction(scoped).flatMap { make($0, scoped) } }
        if task.state == .planned { return make(.start, nil) }
        let unfinished = inPlan.filter { $0.state != .completed }
        if !unfinished.isEmpty {
            let viable = unfinished.filter { phaseAction($0) != nil }
            if viable.count == 1, let only = viable.first, let action = phaseAction(only) { return make(action, only) }
            if viable.count > 1 { return make(.choosePhase, nil, extra: viable.map { $0.id.uuidString + $0.state.rawValue }.sorted()) }
            return nil
        }
        guard !inPlan.contains(where: { blocked($0.facts) }) else { return nil }
        if needsReview(task.facts) { return make(.review, nil) }
        if task.facts.acceptance != .passed, let last = task.facts.executions.last, [.failed, .interrupted].contains(last.state) { return nil }
        return make(.complete, nil, extra: inPlan.map { $0.id.uuidString }.sorted())
    }

    static func select(derived: Self?, entries: [String: GuidanceEntry], session: SessionReference,
                       canCreate: (GuidanceEntry) -> Bool) -> (Self, GuidanceState)? {
        let scoped = entries.values.filter {
            $0.item.segment == session.activeHistorySegment && $0.item.target.projectID == session.projectID
        }.sorted { $0.item.key < $1.item.key }
        for state in [GuidanceState.unknown, .processing, .failed] {
            for entry in scoped where entry.state == state {
                if case .create = entry.item.action { return (.init(item: entry.item, title: ""), state) }
                if state != .failed { return (.init(item: entry.item, title: ""), state) }
                if let derived, derived.item.key == entry.item.key { return (derived, state) }
            }
        }
        // Committed work takes precedence over optional agent proposals.
        if let derived, entries[derived.item.key] == nil { return (derived, .available) }
        for entry in scoped where entry.state == .available {
            if case .create = entry.item.action, canCreate(entry) { return (.init(item: entry.item, title: ""), .available) }
        }
        return nil
    }

    static func planExcerpt(_ text: String, matching fingerprint: String) -> String? {
        guard Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString() == fingerprint else { return nil }
        let preview = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(preview.prefix(56)) + (preview.count > 56 ? "…" : "")
    }

    func notice(state: GuidanceState, actionable: Bool, manual: Bool = false, plan: String? = nil, inspectSource: (() -> Void)? = nil, act: @escaping () -> Void, dismiss: @escaping () -> Void) -> ComposerNoticeItem {
        var text: String
        var label: String
        switch item.action {
        case .start:
            text = String(localized: "可开始「\(title)」"); label = String(localized: "开始工作")
        case .complete:
            text = String(localized: "可确认「\(title)」是否完成"); label = String(localized: "确认完成")
        case .review:
            text = String(localized: "「\(title)」的验收待核对"); label = String(localized: "查看验收")
        case .choosePhase:
            text = String(localized: "「\(title)」有多个阶段可处理"); label = String(localized: "选择阶段")
        case .handoff:
            text = String(localized: "原智能体不可用，可从已保存的工作接力"); label = String(localized: "选择智能体")
        case .create:
            if let plan { text = String(localized: "将方案「\(plan)」创建为任务？") }
            else { text = String(localized: "智能体建议把已保存的方案创建为任务") }
            label = String(localized: "创建任务")
        }
        switch state {
        case .processing: text = String(localized: "正在核对建议操作"); label = String(localized: "处理中")
        case .unknown: text = String(localized: "建议操作的结果尚未确认"); label = String(localized: "核对原操作")
        case .failed:
            text = actionable ? String(localized: "上次建议操作未完成") : String(localized: "原操作未完成，可在任务页手动处理")
            label = manual ? String(localized: "打开任务页") : String(localized: "重试")
        default: break
        }
        return .init(id: "guidance-" + item.key, priority: 110,
                     severity: state == .failed || state == .unknown ? .warning : state == .processing ? .progress : .information,
                     text: text, interaction: actionable || manual || state == .processing ?
                        .withAction(label: label, isBusy: state == .processing, action: act) : .informational,
                     dismiss: state == .available || state == .failed ? dismiss : nil, accessibilityID: "work-guidance", inspectSource: inspectSource)
    }
}



/// Acknowledged by the mounted, selectable handoff-agent control after preparation succeeds.
struct GuidanceHandoffRoute: Hashable {
    let operation: UUID
    let segment: HistorySegment
    let navigation: UUID

    func displaysAlternatives(for reference: SessionReference, prepared: Bool, editing: Bool, displayed: [String]) -> Bool {
        prepared && !editing && reference.activeHistorySegment == segment &&
            displayed.contains { $0 != reference.runtimeID }
    }

    func matches(_ entry: GuidanceEntry?, destination: WorkbenchTabsModel.Destination?, navigation: UUID) -> Bool {
        entry?.operationID == operation && entry?.item.action == .handoff && entry?.item.segment == segment &&
            destination == .session(segment.sessionID) && self.navigation == navigation
    }
}
