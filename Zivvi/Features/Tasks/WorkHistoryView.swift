import SwiftUI
import AgentRuntimeCore
import OrchestrationCore

@MainActor @Observable final class WorkHistoryReadingPosition {
    var cursor: WorkHistorySlice.Cursor = .target
    var top: UUID?
}

struct WorkHistoryView: View {
    let location: WorkHistoryLocation
    let session: SessionReference?
    let invalidated: Bool
    let reader: (any HistoryReader)?
    let relations: ([WorkAnchor]) -> [TaskDashboardModel.Relation]
    let originLabel: String?
    let position: WorkHistoryReadingPosition
    let open: (WorkAnchor) -> Void
    let openTask: (WorkContext, Bool) -> Void
    let live: (() -> Void)?
    @State private var slice: WorkHistorySlice?
    @State private var issue: WorkHistoryIssue?
    @State private var request = UUID()
    @State private var findingParent = false

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            HStack {
                if let origin = location.origin, let originLabel {
                    Button { openTask(origin, true) } label: { Label(originLabel, systemImage: "chevron.backward") }
                        .lineLimit(1)
                }
                Spacer()
                if let live { Button("返回会话", action: live) }
            }
            if session == nil || invalidated {
                Text(session == nil ? "本地历史已删除" : "历史引用已失效")
            } else if let issue {
                switch issue {
                case .missing: Text("目标不存在")
                case .exactMissing: Text("无法定位精确锚点")
                case .failed: Text("历史读取失败")
                }
                Button("重新读取") { request = UUID() }
            } else if let slice {
                navigation(slice)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                        Text(verbatim: slice.child?.source.title ?? (slice.child == nil ? session?.displayTitle : nil) ?? String(localized: "子会话"))
                            .zivviFont(.title2, weight: .semibold)
                        Text(session?.archivedAt == nil ? "只读历史" : "已归档 · 只读历史")
                            .zivviFont(.caption).foregroundStyle(ZivviTheme.secondaryText)
                        if let child = slice.child, let state = child.source.state { Text("已记录状态 · \(state)") }
                        if let turn = slice.turn {
                            Text("轮次").zivviFont(.headline)
                            Text(verbatim: turn.record.id.uuidString)
                            switch turn.record.status {
                            case .running: Text("执行中")
                            case .completed: Text("执行成功")
                            case .stopped: Text("已中断")
                            case .failed: Text("执行失败")
                            case .uncertain: Text("执行结果未知")
                            }
                            if let end = turn.record.endedAt { Text(verbatim: end.formatted()) }
                        }
                        if slice.page.messages.isEmpty && slice.turn == nil { Text("尚无已保存内容") }
                        if slice.page.partial && !slice.page.messages.isEmpty { Text("仅显示已保存的部分历史。") }
                        ForEach(slice.page.messages, id: \.reference) { row in
                            historyRow(row, slice: slice)
                                .id(row.reference.messageID)
                        }
                    }
                    .scrollTargetLayout()
                    .textSelection(.enabled)
                    .frame(maxWidth: WorkbenchReadingColumn.maximumWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .scrollPosition(id: Binding(get: { position.top }, set: { if let id = $0 { position.top = id } }), anchor: .top)
                HStack {
                    if slice.earlier, let first = slice.page.messages.first {
                        Button("上一页") { page(.before(first.ordinal)) }
                    }
                    Spacer()
                    if slice.later, let last = slice.page.messages.last {
                        Button("下一页") { page(.after(last.ordinal)) }
                    }
                }
            } else { ProgressView("正在读取历史") }
            Spacer(minLength: 0)
        }
        .padding(ZivviSpacing.contentInset)
        .buttonStyle(FlatControlButtonStyle())
        .background(ZivviTheme.pageBackground)
        .task(id: request) { await load() }
    }

    private func page(_ cursor: WorkHistorySlice.Cursor) {
        position.cursor = cursor
        position.top = nil
        slice = nil
        request = UUID()
    }

    private func load() async {
        guard session != nil, !invalidated else { slice = nil; return }
        let requested = request
        do {
            if findingParent, let slice, let reader {
                let parent = try await slice.delegation(in: reader)
                guard !Task.isCancelled, requested == request else { return }
                findingParent = false
                if let parent { open(parent) }
            } else {
                let result = try await WorkHistorySlice.read(location, session: session, reader: reader, cursor: position.cursor)
                guard !Task.isCancelled, requested == request else { return }
                slice = result
                issue = nil
            }
        } catch {
            guard !Task.isCancelled, requested == request else { return }
            findingParent = false
            slice = nil
            issue = error as? WorkHistoryIssue ?? .failed
        }
    }

    @ViewBuilder private func navigation(_ slice: WorkHistorySlice) -> some View {
        HStack {
            if let child = slice.child {
                if slice.family.parent(of: child.id) != nil {
                    Button("直接父会话") { findingParent = true; request = UUID() }.disabled(findingParent)
                }
                Button("根会话") { open(.segment(slice.segment)) }
            }
            if let session, session.historySegments.count > 1 {
                Menu("会话段") {
                    ForEach(session.historySegments.sorted { $0.segmentID.uuidString < $1.segmentID.uuidString }, id: \.self) { segment in
                        Button(segment == session.activeHistorySegment ? String(localized: "当前会话段") : segment.segmentID.uuidString) { open(.segment(segment)) }
                    }
                }.fixedSize()
            }
            let scope = slice.child.map { WorkAnchor.child(slice.segment, $0.id) } ?? .segment(slice.segment)
            let children = slice.family.descendants(of: scope)
            if !children.isEmpty {
                Menu("子会话") {
                    ForEach(children) { child in
                        Button(child.source.title ?? child.id.uuidString) { open(.child(slice.segment, child.id)) }
                    }
                }.fixedSize()
            }
            let links = relations(slice.child.map { slice.family.ancestors(of: $0.id) } ?? [])
            if !links.isEmpty {
                Menu("关联任务") {
                    ForEach(links) { relation in Button(relation.label) { openTask(relation.id, false) } }
                }.fixedSize()
            }
        }.zivviFont(.callout)
    }

    @ViewBuilder private func historyRow(_ row: HistoryMessage, slice: WorkHistorySlice) -> some View {
        let item = row.item
        VStack(alignment: .leading, spacing: 4) {
            ZivviDivider(color: ZivviTheme.subtleDivider)
            if location.anchor == .message(row.reference) { Label("目标消息", systemImage: "scope").zivviFont(.caption) }
            Group {
                switch item.kind {
                case .user: Text("用户")
                case .assistant: Text("智能体")
                case .tool: Text("工具调用")
                case .notice: Text("会话提示")
                }
            }.zivviFont(.caption, weight: .semibold)
            if let tool = item.tool {
                Text(verbatim: tool.name)
                Text(verbatim: tool.arguments)
                Text(verbatim: tool.historicalOutput.text)
                if tool.historicalOutput.truncated { Text("输出已截断").foregroundStyle(ZivviTheme.secondaryText) }
                let parent = slice.child.map { WorkAnchor.child(slice.segment, $0.id) } ?? .segment(slice.segment)
                ForEach(slice.family.descendants(of: parent).filter { child in
                    row.runtimeID.utf8.elementsEqual(child.runtimeID.utf8) &&
                    row.remoteSessionID.map { Data($0.utf8) } == child.remoteSessionID.map { Data($0.utf8) } &&
                    tool.sessionReferences?.contains(where: { $0.utf8.elementsEqual(child.source.id.utf8) }) == true
                }) { child in
                    Button(child.source.title ?? child.id.uuidString) { open(.child(slice.segment, child.id)) }
                }
            } else {
                Text(verbatim: item.sessionMessage?.text ?? item.compaction?.summary ?? item.text)
            }
            let images = item.sessionMessage?.images ?? item.tool?.outputImages ?? item.compaction?.images ?? item.images ?? []
            if !images.isEmpty {
                ProtocolTranscriptImages(data: images, width: 300, thumbnailSize: 110, onPreviewImage: nil, contentChanged: {})
            }
            if let audio = item.sessionMessage?.audio ?? item.tool?.outputAudio ?? item.compaction?.audio ?? item.audio { ProtocolTranscriptAudio(content: audio) }
            if let links = item.resources { ProtocolResourceLinks(links: links) }
            let files = row.files + row.missingFiles.filter { !row.files.contains($0) }
            ForEach(files, id: \.self) { file in
                if row.missingFiles.contains(file) { Text("附件不可用 · \(file.lastPathComponent)") }
                else { Text(verbatim: file.lastPathComponent) }
            }
        }
    }
}
