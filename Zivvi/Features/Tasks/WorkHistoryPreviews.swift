#if DEBUG
import SwiftUI
import AgentRuntimeCore
import OrchestrationCore

/// Read-only fixture. Shares the production resolver and view; never opens a database.
struct WorkHistoryPreviewReader: HistoryReader {
    let children: [HistoryChild]
    let row: HistoryMessage

    init(session: SessionReference) {
        let segment = session.activeHistorySegment
        let labels = ["调查依赖与调用范围", "验证较长标题下的多级子会话历史与本地证据"]
        children = labels.enumerated().map { index, title in
            .init(segment: segment, id: UUID(), source: .init(id: "child-\(index)", parentID: index == 0 ? "root" : "child-0",
                                                              title: title, state: "completed"),
                  runtimeID: session.runtimeID, remoteSessionID: "root")
        }
        row = .init(reference: .init(segment: segment, childID: children[1].id, messageID: UUID()),
                    ordinal: 1, runtimeID: session.runtimeID, remoteSessionID: "root",
                    write: .init(sourceID: "result", item: .init(id: "result", kind: .assistant, text: "已记录读取结果，等待验收。")),
                    files: [], missingFiles: [])
    }

    func historyPage(_ segment: HistorySegment, childID: UUID?, after: Int64?, limit: Int) async throws -> HistoryPage {
        .init(messages: row.reference.segment == segment && row.reference.childID == childID && (after ?? -1) < row.ordinal ? [row] : [], hasMore: false, partial: false)
    }
    func historyTail(_ segment: HistorySegment, childID: UUID?, before: Int64?, limit: Int) async throws -> HistoryPage {
        .init(messages: row.reference.segment == segment && row.reference.childID == childID && row.ordinal < (before ?? .max) ? [row] : [], hasMore: false, partial: false)
    }
    func historyChildren(_ segment: HistorySegment) async throws -> [HistoryChild] { children.filter { $0.segment == segment } }
    func historyMessage(_ ref: HistoryMessageReference) async throws -> HistoryMessage? { ref == row.reference ? row : nil }
    func historyTool(_ source: RuntimeHistoryTool) async throws -> HistoryMessage? { nil }
    func historyTurn(_ ref: HistoryTurnReference) async throws -> HistoryTurn? { nil }
    func historyTurns(_ segment: HistorySegment, childID: UUID?, after: Int64?, limit: Int) async throws -> [HistoryTurn] { [] }
}

@MainActor struct WorkHistoryPreview: View {
    let missing: Bool
    private let session: SessionReference
    private let missingID = UUID()
    private let secondTask = UUID()
    private let reader: WorkHistoryPreviewReader
    @State private var position = WorkHistoryReadingPosition()

    init(missing: Bool = false) {
        self.missing = missing
        session = TaskDashboardScenario.session
        reader = .init(session: session)
    }

    var body: some View {
        let first = WorkContext(projectID: session.projectID, taskID: WorkTaskFixtures.taskID)
        let ref = reader.row.reference
        let anchor = WorkAnchor.message(missing ? .init(segment: ref.segment, childID: ref.childID, messageID: missingID) : ref)
        WorkHistoryView(location: .init(projectID: session.projectID, anchor: anchor, origin: first),
                        session: session, invalidated: false, reader: reader,
                        relations: { _ in [.init(id: first, label: "历史读取 · 调查", current: false),
                                    .init(id: .init(projectID: session.projectID, taskID: secondTask), label: "恢复验证", current: false)] },
                        originLabel: "历史读取 · 调查", position: position, open: { _ in }, openTask: { _, _ in }, live: nil)
    }
}

@MainActor struct WorkRelationNoticePreview: View {
    var body: some View {
        let session = TaskDashboardScenario.session
        if let model = try? TaskDashboardScenario.parallel.model() {
            let target = WorkContext(projectID: session.projectID, taskID: WorkTaskFixtures.taskID,
                                     phaseID: WorkTaskFixtures.firstPhaseID)
            let links = model.relations(projectID: session.projectID, anchor: .session(session.id), current: target)
            let approval = ComposerNoticeItem(id: "approval", priority: 10, severity: .warning,
                                             text: String(localized: "有 \(1) 项操作等待审批"),
                                             interaction: .actionableRow(hint: String(localized: "打开审批面板"), action: {}))
            ComposerNoticesStack(items: [approval] + ComposerNoticeItem.taskRelations(links) { _ in }, maxHeight: 84)
                .padding(ZivviSpacing.contentInset)
        }
    }
}

#Preview("多重关联与审批") { WorkRelationNoticePreview().frame(width: 320).preferredColorScheme(.light) }
#Preview("多级子会话 · 暗色窄窗") { WorkHistoryPreview().frame(width: 340, height: 440).preferredColorScheme(.dark) }
#Preview("精确锚点缺失") { WorkHistoryPreview(missing: true).frame(width: 540, height: 420).preferredColorScheme(.light) }
#endif
