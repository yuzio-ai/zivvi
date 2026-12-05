import SwiftUI
import OrchestrationCore

struct TaskDashboardConfirmation: View {
    let intent: TaskDashboardIntent
    let submit: (String, [WorkAnchor]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reason = ""
    @State private var evidence: Set<WorkAnchor> = []
    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
            Text(intent.action.title).zivviFont(.title3, weight: .semibold)
            Text(verbatim: intent.plan.title)
            if intent.action == .pass || intent.action == .fail, let requirement = intent.plan.requirement {
                Text(verbatim: requirement)
                if let candidate = intent.plan.candidate { Text("候选 · \(candidate)") }
            }
            TextField("记录理由或核验范围", text: $reason, axis: .vertical).lineLimit(2...4)
            if (intent.action == .pass || intent.action == .fail) && !intent.links.isEmpty {
                Text("附上历史证据").zivviFont(.caption, weight: .semibold)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(intent.links, id: \.anchor) { link in
                            Toggle(isOn: Binding(
                                get: { evidence.contains(link.anchor) },
                                set: { selected in
                                    if selected { evidence.insert(link.anchor) } else { evidence.remove(link.anchor) }
                                })) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: link.purpose)
                                        HStack {
                                            Text(link.anchor.dashboardKind)
                                            Text(verbatim: link.anchor.dashboardLocalID.uuidString)
                                        }.zivviFont(.caption).foregroundStyle(ZivviTheme.secondaryText)
                                    }
                                }
                        }
                    }
                }.frame(maxHeight: 150)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("提交") {
                    submit(reason, intent.links.map(\.anchor).filter(evidence.contains))
                }.keyboardShortcut(.defaultAction)
                .disabled(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 340)
    }
}

struct TaskDashboardCreate: View {
    let projects: [ProjectRecord]
    let submit: (WorkRequest) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var projectID: UUID?
    @State private var title = ""
    @State private var goal = ""

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
            Text("新建任务").zivviFont(.title3, weight: .semibold)
            Picker("项目", selection: $projectID) {
                ForEach(projects) { project in Text(verbatim: project.displayName).tag(Optional(project.id)) }
            }
            TextField("任务名称", text: $title)
            TextField("任务目标", text: $goal, axis: .vertical).lineLimit(2...4)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("创建任务") {
                    guard let projectID else { return }
                    submit(.init(.create(.init(title, goal: goal), phases: [], links: []),
                                 target: .init(projectID: projectID, taskID: UUID()), expectedRevision: 0,
                                 operationID: UUID(), reason: String(localized: "用户创建任务")))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(projectID == nil || [title, goal].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            }
        }
        .padding(20).frame(width: 340)
        .onAppear { projectID = projects.first?.id }
    }
}
