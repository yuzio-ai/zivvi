import SwiftUI
import OrchestrationCore

struct TaskExecutionRail: View {
    let model: TaskDashboardModel
    var openHistory: ((TaskHistoryDestination) -> Void)?
    var continueWork: ((WorkContext, Bool) -> Void)?
    var canSwitchForContinuation = false
    let task: WorkTask
    let project: String
    let sessions: [SessionReference]
    let actionsEnabled: Bool
    let back: () -> Void
    let act: (TaskDashboardIntent) -> Void
    @State private var scroll = ScrollPosition(idType: UUID.self)
    @State private var restored = false


    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
                HStack {
                    Button(action: back) { Label("任务列表", systemImage: "chevron.backward") }
                        .buttonStyle(FlatControlButtonStyle())
                    Text(verbatim: project).lineLimit(1).foregroundStyle(ZivviTheme.secondaryText)
                    Spacer()
                    actions(phase: nil)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: task.facts.plan.title).zivviFont(.title2, weight: .semibold)
                        .accessibilityAddTraits(.isHeader)
                    HStack {
                        Text(task.state.dashboardLabel)
                        if let progress = task.progress { Text("\(progress.completed)/\(progress.required) 个阶段") }
                        if task.archived { Text("已归档") }
                    }.zivviFont(.callout).foregroundStyle(ZivviTheme.secondaryText)
                }
                facts(phase: nil)
                    .id(task.id)
                ForEach(task.phases) { phase in
                    ZivviDivider(color: ZivviTheme.subtleDivider)
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: phase.state.dashboardSymbol)
                            .foregroundStyle(phase.state == .active ? ZivviTheme.iconYellow : ZivviTheme.secondaryText)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Button { model.phaseExpansion[context(phase)] = !expanded(phase) } label: {
                                    HStack(spacing: 6) {
                                        Text(verbatim: phase.facts.plan.title).zivviFont(.headline)
                                            .multilineTextAlignment(.leading)
                                        FlatDisclosureChevron(expanded: expanded(phase))
                                    }
                                }
                                .buttonStyle(FlatControlButtonStyle(inset: false))
                                .accessibilityValue(expanded(phase) ? Text("已展开") : Text("已折叠"))
                                Spacer()
                                actions(phase: phase)
                            }
                            Text(phase.state.dashboardLabel).zivviFont(.caption).foregroundStyle(ZivviTheme.secondaryText)
                            if expanded(phase) { facts(phase: phase) }
                        }
                    }
                    .id(phase.id)
                }
                if !task.changes.isEmpty {
                    ZivviDivider(color: ZivviTheme.subtleDivider)
                    DisclosureGroup("变更历史", isExpanded: Binding(get: { model.historyExpanded.contains(task.id) }, set: { if $0 { model.historyExpanded.insert(task.id) } else { model.historyExpanded.remove(task.id) } })) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(task.changes.reversed(), id: \.stamp.revision) { change in
                                VStack(alignment: .leading, spacing: 3) {
                                    if let id = change.phaseID, let phase = task.phases.first(where: { $0.id == id }) {
                                        Text(verbatim: phase.facts.plan.title).zivviFont(.caption, weight: .semibold)
                                    }
                                    switch change.kind {
                                    case .historyChanged:
                                        Text("历史引用已变更")
                                    case .command(.decide(let decision)):
                                        Text(verbatim: decision)
                                    case .command(let command):
                                        Text(command.dashboardLabel)
                                    }
                                    if case .command = change.kind { Text(verbatim: change.stamp.reason) }
                                    Text(verbatim: "\(change.stamp.author.dashboardLabel) · \(change.stamp.date.formatted())")
                                        .foregroundStyle(ZivviTheme.secondaryText)
                                }
                                .zivviFont(.caption)
                            }
                        }.padding(.top, 6)
                    }
                    .disclosureGroupStyle(FlatDisclosureStyle(chevronEdge: .leading))
                }
            }
            .scrollTargetLayout()
            .textSelection(.enabled)
            .padding(ZivviSpacing.dialogSectionGap)
            .frame(maxWidth: WorkbenchReadingColumn.maximumWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollPosition($scroll)
        .onChange(of: model.phaseJump?.id, initial: true) { _, _ in
            if let jump = model.phaseJump, jump.context.taskID == task.id, let phase = jump.context.phaseID {
                scroll.scrollTo(id: phase, anchor: .top)
                model.phaseJump = nil
            } else if !restored, let y = model.detailPositions[task.id] { scroll.scrollTo(y: y) }
            restored = true
        }
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in
            if restored { model.detailPositions[task.id] = y }
        }
    }

    private func context(_ phase: WorkPhase) -> WorkContext {
        .init(projectID: task.projectID, taskID: task.id, phaseID: phase.id)
    }

    private func expanded(_ phase: WorkPhase) -> Bool {
        model.phaseExpansion[context(phase)] ?? (phase.state == .active || phase.facts.acceptance == .invalidated)
    }

    @ViewBuilder private func actions(phase: WorkPhase?) -> some View {
        let items = TaskDashboardAction.suggestions(task: task, phase: phase)
        if !items.isEmpty || continueWork != nil {
            Menu {
                if let continueWork {
                    let target = WorkContext(projectID: task.projectID, taskID: task.id, phaseID: phase?.id)
                    Button("在新会话中接续") { continueWork(target, false) }
                    Button("在选中会话切换智能体接续") { continueWork(target, true) }.disabled(!canSwitchForContinuation)
                    if !items.isEmpty { Divider() }
                }
                ForEach(items, id: \.self) { action in
                    Button(action.title) { act(.init(action, task: task, phase: phase)) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).fixedSize()
            .disabled(!actionsEnabled)
            .accessibilityLabel(phase == nil ? Text("任务操作") : Text("阶段操作"))
        }
    }

    private func facts(phase: WorkPhase?) -> some View {
        TaskWorkFactsView(model: model, context: .init(projectID: task.projectID, taskID: task.id, phaseID: phase?.id),
                          task: task, facts: phase?.facts ?? task.facts, sessions: sessions, openHistory: openHistory)
    }
}

private struct DashboardLinkIdentity: Hashable {
    let anchor: WorkAnchor
    let purpose: String
}

private extension WorkLink {
    var dashboardID: DashboardLinkIdentity { .init(anchor: anchor, purpose: purpose) }
}

private struct TaskWorkFactsView: View {
    let model: TaskDashboardModel
    let context: WorkContext
    let task: WorkTask
    let facts: WorkFacts
    let sessions: [SessionReference]
    var openHistory: ((TaskHistoryDestination) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            Text(verbatim: facts.plan.goal)
            if let requirement = facts.plan.requirement {
                section("验收条件") {
                    Text(verbatim: requirement)
                    Text(facts.acceptance.dashboardLabel).zivviFont(.callout, weight: .semibold)
                    if let candidate = facts.plan.candidate {
                        Text("候选 · \(candidate)")
                    }
                    if let assessment = facts.assessment {
                        Text(verbatim: assessment.coverage)
                        Text(verbatim: assessment.stamp.author.dashboardLabel)
                            .foregroundStyle(ZivviTheme.secondaryText)
                        ForEach(assessment.evidence, id: \.anchor) { evidence in
                            reference(evidence.anchor, purpose: String(localized: "验收证据"))
                        }
                    }
                }
            }
            if !facts.links.isEmpty {
                section("关联历史") {
                    ForEach(facts.links, id: \.dashboardID) { link in
                        reference(link.anchor, purpose: link.purpose)
                    }
                }
            }
            if !facts.executions.isEmpty {
                section("执行记录") {
                    ForEach(facts.executions, id: \.id) { execution in
                        let record = TaskDashboardModel.ExecutionLocation(context: context, id: execution.id)
                        VStack(alignment: .leading, spacing: 2) {
                            DisclosureGroup(isExpanded: Binding(get: { model.expandedExecutions.contains(record) }, set: { expanded in
                                if expanded { model.showExecution(record) }
                                else { model.expandedExecutions.remove(record) }
                            })) {
                                Text(verbatim: execution.lastUpdate.reason)
                                Text(verbatim: execution.lastUpdate.date.formatted())
                                Text(verbatim: execution.id.uuidString).textSelection(.enabled)
                            } label: {
                                Text(verbatim: execution.activity).zivviFont(.body, weight: .medium)
                            }.disclosureGroupStyle(FlatDisclosureStyle(chevronEdge: .leading))
                            Text(execution.state.dashboardLabel)
                            if let turn = execution.turn {
                                reference(.turn(turn), purpose: String(localized: "Runtime 观测"))
                            } else if let source = execution.sourceAnchor {
                                reference(source, purpose: execution.reportedBy.dashboardLabel)
                            } else {
                                Text(verbatim: execution.reportedBy.dashboardLabel)
                            }
                            if execution.lastUpdate.author != execution.reportedBy {
                                Text("更新来源 · \(execution.lastUpdate.author.dashboardLabel)")
                            }
                        }
                        .padding(.bottom, 3)
                    }
                }
            }
            ForEach(facts.blockers.filter { !$0.resolved }, id: \.id) { blocker in
                Label(blocker.issue, systemImage: "exclamationmark.circle")
            }
            if let next = facts.plan.nextStep { section("下一步") { Text(verbatim: next) } }
        }.zivviFont(.callout)
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).zivviFont(.caption, weight: .semibold).foregroundStyle(ZivviTheme.secondaryText)
                .accessibilityAddTraits(.isHeader)
            content()
        }.padding(.top, 3)
    }

    private func reference(_ anchor: WorkAnchor, purpose: String) -> some View {
        let item = TaskHistoryDestination(context: context, anchor: anchor, task: task)
        let session = sessions.first { $0.id == anchor.sessionID && $0.projectID == context.projectID }
        return Button { openHistory?(item) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: purpose)
                    if let session { Text(verbatim: session.displayTitle) }
                    HStack(spacing: 4) {
                        Text(item.kind)
                        Text(verbatim: String(item.localID.uuidString.prefix(8)))
                        if session == nil { Text("本地历史已删除") }
                        else if item.unavailable { Text("历史引用已失效") }
                    }.zivviFont(.caption).foregroundStyle(ZivviTheme.secondaryText)
                }
                Spacer()
                if !item.unavailable && session != nil { Image(systemName: "chevron.forward").accessibilityHidden(true) }
            }
        }
        .buttonStyle(FlatControlButtonStyle(inset: false))
        .disabled(openHistory == nil || item.unavailable || session == nil)
        .accessibilityElement(children: .combine)
    }
}

private extension WorkCommand {
    var dashboardLabel: LocalizedStringKey {
        switch self {
        case .create: "创建任务"
        case .start: "开始工作"
        case .pause: "暂停任务"
        case .resume: "恢复任务"
        case .complete: "确认完成"
        case .cancel: "取消工作"
        case .reopen: "重新打开"
        case .archive: "归档任务"
        case .unarchive: "移出归档"
        case .delete: "删除任务"
        case .edit: "调整计划"
        case .addPhase: "新增阶段"
        case .reorder: "调整阶段顺序"
        case .skip: "跳过阶段"
        case .link: "关联历史"
        case .reportExecution: "报告执行结果"
        case .reconcileExecution: "纠正执行结果"
        case .observeExecution: "记录轮次观测"
        case .assess(let passed, _, _): passed ? "验收通过" : "验收未通过"
        case .invalidate: "标记验收失效"
        case .decide: "决定"
        case .block: "记录阻塞"
        case .resolve: "解除阻塞"
        }
    }
}
