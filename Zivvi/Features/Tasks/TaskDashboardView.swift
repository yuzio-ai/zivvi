import SwiftUI
import OrchestrationCore

struct TaskDashboardView: View {
    let workspace: WorkspaceController
    let model: TaskDashboardModel

    var revealContinuation: ((UUID) -> Void)?
    @State private var route: WorkContinuationRoute?
    var openHistory: ((TaskHistoryDestination) -> Void)?

    var body: some View {
        TaskDashboardPage(model: model, sessions: workspace.state.sessions, domain: workspace.tasks, openHistory: openHistory,
                          continueWork: { target, same in
            if same {
                guard let source = workspace.selected, source.projectID == target.projectID else { return }
                route = .init(target: target, destination: .handoff(source.activeHistorySegment))
            } else {
                route = .init(target: target, destination: .new)
            }
        }, canSwitchForContinuation: workspace.selected.map { source in
            source.projectID == model.selectedTask?.projectID && workspace.handoffBlockReason(for: source.id) == nil &&
            workspace.availableRuntimeIDs.contains { $0 != source.runtimeID }
        } ?? false) {
            await model.reload(projects: workspace.state.projects, domain: workspace.tasks)
        }
        .sheet(item: $route) { route in
            WorkContinuationView(workspace: workspace, route: route) { id in revealContinuation?(id) }
        }
    }
}

struct TaskDashboardPage: View {
    @Bindable var model: TaskDashboardModel
    let sessions: [SessionReference]
    let domain: (any TaskWorkspace)?
    var openHistory: ((TaskHistoryDestination) -> Void)? = nil
    var continueWork: ((WorkContext, Bool) -> Void)? = nil
    var canSwitchForContinuation = false
    let retry: () async -> Void
    @State private var intent: TaskDashboardIntent?
    @State private var creating = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.uncertainRequest != nil || model.outcome != nil {
                feedback
            }
            switch model.state {
            case .loading:
                ProgressView("正在读取任务").frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed:
                FlatEmptyState("无法读取任务", systemImage: "exclamationmark.triangle", description: Text("重新读取已保存的任务状态。")) {
                    Button("重新读取") { Task { await retry() } }
                }
            case .ready:
                if let task = model.selectedTask {
                    TaskExecutionRail(model: model, openHistory: openHistory, continueWork: continueWork, canSwitchForContinuation: canSwitchForContinuation, task: task, project: model.projectName(task.projectID), sessions: sessions, actionsEnabled: domain != nil && !model.inFlight && model.uncertainRequest == nil, back: model.back) {
                        intent = $0
                    }
                    .id(task.id)
                } else {
                    overview
                }
            }
        }
        .background(ZivviTheme.pageBackground)
        .foregroundStyle(ZivviTheme.primaryText)
        .sheet(item: $intent) { target in
            TaskDashboardConfirmation(intent: target) { reason, evidence in
                intent = nil
                guard let domain else { return }
                let request = target.request(reason: reason, evidence: evidence)
                Task { await model.submit(request, domain: domain); await retry() }
            }
        }
        .sheet(isPresented: $creating) {
            TaskDashboardCreate(projects: model.projects) { request in
                creating = false
                guard let domain else { return }
                Task { await model.submit(request, domain: domain); await retry() }
            }
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            HStack {
                Text("任务").zivviFont(.title2, weight: .semibold).accessibilityAddTraits(.isHeader)
                Spacer()
                Menu {
                    Button("新建任务") { creating = true }
                        .disabled(domain == nil || model.projects.isEmpty || model.inFlight || model.uncertainRequest != nil)
                    Toggle("仅看归档", isOn: $model.showingArchived)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("任务选项")
            }
            ViewThatFits(in: .horizontal) {
                HStack { grouping; Spacer(minLength: 15); searchField.frame(width: 165) }
                VStack(alignment: .leading, spacing: 6) { grouping; searchField }
            }
            if model.showingArchived { Text("已归档").zivviFont(.caption, weight: .semibold) }
            let groups = model.groups
            if groups.isEmpty {
                if model.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    FlatEmptyState(model.showingArchived ? "没有归档任务" : "还没有任务", systemImage: "checklist",
                                   description: Text(model.showingArchived ? "归档的任务会显示在这里。" : "可在会话中请 Agent 创建任务，也可通过任务选项新建。"))
                } else {
                    FlatEmptyState("没有匹配的任务", systemImage: "magnifyingglass", description: Text("尝试其他任务或项目名称。"))
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(groups) { group in
                            DisclosureGroup(isExpanded: Binding(
                                get: { !model.collapsed.contains(group.id) },
                                set: { expanded in
                                    if expanded { model.collapsed.remove(group.id) } else { model.collapsed.insert(group.id) }
                                })) {
                                ForEach(group.tasks) { task in
                                    Button { model.open(task) } label: {
                                        TaskDashboardRow(task: task, project: model.grouping == .status ? model.projectName(task.projectID) : nil)
                                    }
                                    .buttonStyle(FlatControlButtonStyle(inset: false))
                                    .id(task.id)
                                }.scrollTargetLayout()
                            } label: {
                                HStack {
                                    switch group.id {
                                    case .status(let state): Text(state.dashboardLabel)
                                    case .project(let id): Text(verbatim: model.projectName(id))
                                    }
                                    Text(group.tasks.count, format: .number).foregroundStyle(ZivviTheme.secondaryText)
                                }
                                .zivviFont(.headline).accessibilityAddTraits(.isHeader)
                                .padding(.vertical, 6)
                            }
                            .disclosureGroupStyle(FlatDisclosureStyle(chevronEdge: .leading))
                            .padding(.bottom, ZivviSpacing.dialogItemGap)
                        }
                    }
                }
                .scrollPosition(id: $model.topRow, anchor: .top)
            }
        }
        .padding(ZivviSpacing.dialogSectionGap)
        .frame(maxWidth: WorkbenchReadingColumn.maximumWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var grouping: some View {
        FlatSegmentedControl(title: "任务分组", values: TaskDashboardGrouping.allCases, selection: $model.grouping) { value in
            Text(value == .status ? "任务视图" : "项目视图").zivviFont(.callout, weight: .medium)
        }
        .fixedSize()
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").accessibilityHidden(true)
            TextField("搜索任务或项目", text: $model.search).textFieldStyle(.plain)
        }
        .foregroundStyle(ZivviTheme.secondaryText)
        .padding(6)
        .flatSurface(ZivviTheme.mutedSurface, radius: 6)
    }

    @ViewBuilder private var feedback: some View {
        switch model.outcome {
        case .unknown, .none:
            HStack {
                Text("提交结果未知")
                Button("核对原操作") { if let domain { Task { await model.recover(domain: domain); await retry() } } }
                    .disabled(model.inFlight)
            }.padding(ZivviSpacing.contentInset)
        case .conflict:
            Text("任务已更新。请核对最新状态后重新操作。").padding(ZivviSpacing.contentInset)
        case .rejected(let refusal):
            Text(refusal.dashboardMessage).padding(ZivviSpacing.contentInset)
        default: EmptyView()
        }
    }
}

private struct TaskDashboardRow: View {
    let task: WorkTask
    let project: String?

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: task.facts.plan.title).zivviFont(.body, weight: .medium)
                    .lineLimit(2).multilineTextAlignment(.leading)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { metadata }
                    VStack(alignment: .leading, spacing: 3) { metadata }
                }.zivviFont(.caption).foregroundStyle(ZivviTheme.secondaryText)
                if !task.attention.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach([WorkAttention.blocked, .uncertainExecution, .needsAcceptance, .running].filter(task.attention.contains), id: \.self) {
                            Text($0.dashboardLabel)
                        }
                    }.zivviFont(.caption, weight: .medium)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.forward").zivviFont(.caption).foregroundStyle(ZivviTheme.tertiaryText)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7).padding(.horizontal, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var metadata: some View {
        if let project { Text(verbatim: project).lineLimit(1) } else { Text(task.state.dashboardLabel) }
        if let progress = task.progress { Text("\(progress.completed)/\(progress.required) 个阶段") }
        if !task.activePhases.isEmpty {
            Text(verbatim: task.activePhases.map(\.facts.plan.title).formatted(.list(type: .and))).lineLimit(1)
        }
    }
}

private extension WorkRefusal {
    var dashboardMessage: LocalizedStringKey {
        switch self {
        case .forbidden: "当前工作范围没有操作权限。"
        case .missing: "任务或阶段已移除。"
        case .identityInUse, .operationMismatch: "操作身份已被使用。请重新核对目标。"
        case .invalidInput: "请核对输入内容。"
        case .invalidTransition: "当前状态不允许此操作。"
        case .historyUnavailable: "引用的历史已不可用。"
        case .acceptanceRequired: "请先确认所需验收。"
        case .unfinishedPhases: "仍有必需阶段尚未完成。"
        }
    }
}
