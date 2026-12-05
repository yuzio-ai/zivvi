import SwiftUI
import OrchestrationCore

/// Explicit consent couples the selected conversation to exactly one task or phase.
struct TaskGrantBar: View {
    let workspace: WorkspaceController
    let settings: AppSettings
    let task: WorkTask?

    var body: some View {
        if let session = workspace.selected, session.archivedAt == nil {
            let grant = settings.taskTools.grants[session.id]
            VStack(spacing: 0) {
                ZivviDivider(color: ZivviTheme.subtleDivider)
                HStack(spacing: 8) {
                    LightningBrandIconView(.tools, size: 13)
                    Text(verbatim: session.displayTitle).lineLimit(1)
                    Spacer(minLength: 4)
                    if let grant, grant.segment == session.activeHistorySegment {
                        if grant.server == nil, !grant.unavailable, workspace.execution(for: session.id) != nil {
                            releaseButton(session)
                        } else {
                            Text(status(grant)).foregroundStyle(ZivviTheme.secondaryText)
                                .help(grant.target.phaseID.map { String(localized: "授权阶段 · \($0.uuidString)") }
                                      ?? String(localized: "授权任务 · \(grant.target.taskID.uuidString)"))
                        }
                        Button("撤销授权") { settings.taskTools.revoke(session.id) }
                    } else if settings.fake || workspace.tasks == nil ||
                                !settings.acpAgents.contains(where: { $0.id == session.runtimeID && $0.enabled }) {
                        Text("当前会话无任务工具").foregroundStyle(ZivviTheme.secondaryText)
                    } else if workspace.execution(for: session.id) != nil {
                        releaseButton(session)
                    } else {
                        Menu("授权当前会话") {
                            Button("创建一个新任务") {
                                authorize(.init(projectID: session.projectID, taskID: UUID()), session)
                            }
                            if let task, task.projectID == session.projectID {
                                Button(String(localized: "管理任务「\(task.facts.plan.title)」")) {
                                    authorize(.init(projectID: task.projectID, taskID: task.id), session)
                                }
                                ForEach(task.phases) { phase in
                                    Button(String(localized: "管理阶段「\(phase.facts.plan.title)」")) {
                                        authorize(.init(projectID: task.projectID, taskID: task.id, phaseID: phase.id), session)
                                    }
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .disabled(workspace.isOperating(on: session.id))
                    }
                }
                .zivviFont(.caption)
                .buttonStyle(FlatControlButtonStyle())
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
            }
        }
    }

    private func releaseButton(_ session: SessionReference) -> some View {
        Button("释放空闲连接以授权") {
            Task {
                guard workspace.selected?.activeHistorySegment == session.activeHistorySegment,
                      workspace.canReleaseForTaskTools(session) else { return }
                _ = await workspace.disconnect(session.id)
            }
        }
        .disabled(!workspace.canReleaseForTaskTools(session))
    }

    private func authorize(_ target: WorkContext, _ session: SessionReference) {
        guard workspace.selected?.activeHistorySegment == session.activeHistorySegment,
              workspace.execution(for: session.id) == nil, !workspace.isOperating(on: session.id) else { return }
        settings.taskTools.authorize(target, for: session)
    }

    private func status(_ grant: TaskToolGrants.Grant) -> LocalizedStringKey {
        if grant.unavailable { return "任务工具连接已失效" }
        if grant.events.contains(.committed) { return "已确认领域提交" }
        if grant.events.contains(.invoked) { return "已观察到工具调用" }
        if grant.events.contains(.skillRead) { return "已读取任务 Skill" }
        if grant.events.contains(.discovered) { return "已发现任务工具" }
        if grant.openConfirmed { return "已配置，尚未发现工具" }
        return "等待下次会话执行"
    }
}
