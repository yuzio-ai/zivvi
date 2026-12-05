#if DEBUG
import SwiftUI
import OrchestrationCore

enum GuidanceScenario: String, CaseIterable {
    case plan, review, handoff, completePhase, nextPhase, parallel, processing, failed, unknown, invalidated, dismissed, crowded
}

/// Fixtures use domain-approved snapshots; transient and terminal journal states are isolated presentation inputs.
@MainActor struct GuidancePreview: View {
    let scenario: GuidanceScenario
    let narrow: Bool

    private func notices() throws -> [ComposerNoticeItem] {
        let session = SessionReference(id: WorkTaskFixtures.taskID, projectID: WorkTaskFixtures.projectID,
                                      runtimeID: "preview-agent", title: "合成方案")
        let seg = session.activeHistorySegment
        let task = try WorkTaskFixtures.snapshot(parallel: true)
        let root = WorkContext(projectID: task.projectID, taskID: task.id)
        let first = WorkContext(projectID: task.projectID, taskID: task.id, phaseID: task.phases[0].id)
        let second = WorkContext(projectID: task.projectID, taskID: task.id, phaseID: task.phases[1].id)
        var suggestion = GuidancePresentation.derive(task: task, context: root, segment: seg)
        var state = GuidanceState.available
        switch scenario {
        case .review:
            var checked = try apply(.assess(passed: true, coverage: "Preview", evidence: []), to: task, target: first)
            checked = try apply(.invalidate, to: checked, target: first)
            suggestion = GuidancePresentation.derive(task: checked, context: first, segment: seg)
        case .handoff: suggestion = GuidancePresentation.derive(task: task, context: root, segment: seg, handoffAgents: ["alternative"])
        case .completePhase: suggestion = GuidancePresentation.derive(task: task, context: second, segment: seg)
        case .nextPhase:
            let simple = try WorkTaskFixtures.snapshot(parallel: false)
            let seed = WorkPhaseSeed(id: WorkTaskFixtures.secondPhaseID, plan: .init("核对长期保存历史与执行证据的完整可读性", goal: "检查本地引用"))
            let started = try apply(.start, to: simple, target: root)
            let planned = try apply(.addPhase(seed), to: started, target: root)
            suggestion = GuidancePresentation.derive(task: planned, context: root, segment: seg)
        case .plan, .processing, .failed, .unknown, .dismissed:
            let source = HistoryMessageReference(segment: seg, childID: nil, messageID: WorkTaskFixtures.secondPhaseID)
            let create = GuidanceItem(key: "plan", segment: seg, target: root, revision: 0,
                                      action: .create(source: source, fingerprint: "preview", agent: session.runtimeID, instance: session.id))
            suggestion = .init(item: create, title: "")
            state = [.processing: GuidanceState.processing, .failed: .failed, .unknown: .unknown, .dismissed: .dismissed][scenario] ?? .available
        default: break
        }
        guard let suggestion else { return [] }
        let relation = ComposerNoticeItem(id: "related", priority: 90, severity: .information, text: String(localized: "关联任务 · \(task.facts.plan.title)"),
                                         interaction: .actionableRow(hint: "", action: {}))
        if scenario == .dismissed {
            let entry = GuidanceEntry(item: suggestion.item, operationID: session.id, state: .dismissed)
            let selected = GuidancePresentation.select(derived: nil, entries: [entry.item.key: entry], session: session, canCreate: { _ in true })
            return [relation] + [selected?.0.notice(state: .available, actionable: true, act: {}, dismiss: {})].compactMap { $0 }
        }
        if scenario == .invalidated {
            return [relation, .init(id: "guidance-feedback", priority: 110, severity: .warning,
                                    text: String(localized: "工作条件已变更，请核对最新状态。"), interaction: .informational, dismiss: {})]
        }
        var notices: [ComposerNoticeItem] = [relation]
        if scenario == .crowded {
            notices += [
                .init(id: "error", priority: 10, severity: .error, text: String(localized: "执行失败"), interaction: .informational),
                .init(id: "login", priority: 20, severity: .warning, text: String(localized: "需要登录"), interaction: .informational),
                .init(id: "approval", priority: 15, severity: .warning, text: String(localized: "审批请求"), interaction: .informational),
                .init(id: "parent", priority: 95, severity: .information, text: String(localized: "返回父会话"), interaction: .actionableRow(hint: "", action: {}))
            ]
        }
        let hint = suggestion.notice(state: state, actionable: state != .failed, manual: state == .failed,
                                     plan: scenario == .plan ? "恢复本地历史并核对验收证据" : nil, inspectSource: scenario == .plan ? {} : nil, act: {}, dismiss: {})
        return notices + [hint]
    }

    private func apply(_ command: WorkCommand, to task: WorkTask, target: WorkContext) throws -> WorkTask {
        try WorkTask.applying(.init(command, target: target, expectedRevision: task.revision, operationID: UUID(), reason: "Preview"),
                              to: task, author: .localUser, date: .distantPast)
    }

    var body: some View {
        ComposerNoticesStack(items: (try? notices()) ?? [], maxHeight: narrow ? 80 : 180)
            .padding().frame(width: narrow ? 310 : 560).background(ZivviTheme.pageBackground)
    }
}

@MainActor private struct GuidanceGallery: View {
    @State private var scene = GuidanceScenario.plan
    @State private var narrow = false
    var body: some View {
        VStack {
            Picker("Scenario", selection: $scene) {
                ForEach(GuidanceScenario.allCases, id: \.self) { value in Text(verbatim: value.rawValue).tag(value) }
            }
            Toggle("Compact", isOn: $narrow)
            GuidancePreview(scenario: scene, narrow: narrow)
        }.padding()
    }
}
#Preview("Guidance scenarios") { GuidanceGallery() }
#Preview("Guidance · compact") { GuidancePreview(scenario: .nextPhase, narrow: true) }
#Preview("Guidance · dark") { GuidancePreview(scenario: .plan, narrow: false).preferredColorScheme(.dark) }
#endif
