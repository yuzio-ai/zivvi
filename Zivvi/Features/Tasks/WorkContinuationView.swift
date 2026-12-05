import OrchestrationCore
import SwiftUI

/// Capture the origin and destination at the click that opened the review.
struct WorkContinuationRoute: Identifiable {
    enum Destination {
        case new
        case handoff(HistorySegment)
        case revise(WorkContinuation)
    }
    let id = UUID()
    let target: WorkContext
    let destination: Destination
    var owner: HistorySegment? {
        switch destination {
        case .new: nil
        case .handoff(let owner): owner
        case .revise(let original): original.recipient
        }
    }
}

struct WorkContinuationView: View {
    let workspace: WorkspaceController
    let route: WorkContinuationRoute
    let completed: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var live = false
    @State private var snapshot: WorkContinuitySnapshot?
    @State private var handoff: SessionHandoffPreview?
    @State private var directory = ""
    @State private var directorySource: UUID?
    @State private var recipient = ""
    @State private var head: String?
    @State private var candidate: String?
    @State private var candidateTruncated = false
    @State private var checkedRegistration = false
    @State private var includeSummary = false
    @State private var selected: [WorkAnchor: WorkContinuityExcerpt] = [:]
    @State private var note = ""
    @State private var busy = false
    @State private var error: String?
    @State private var refresh = UUID()

    private var agents: [String] {
        switch route.destination {
        case .new: workspace.availableRuntimeIDs
        case .handoff(let s): workspace.availableRuntimeIDs.filter { $0 != workspace.state.sessions.first(where: { $0.id == s.sessionID })?.runtimeID }
        case .revise(let binding): workspace.availableRuntimeIDs.filter { $0 == binding.runtimeID }
        }
    }

    private var current: Bool {
        guard live, !Task.isCancelled else { return false }
        guard let owner = route.owner else { return workspace.isTaskPageVisible }
        let exists = workspace.selected?.activeHistorySegment == owner && workspace.selected?.projectID == route.target.projectID
        if case .revise = route.destination { return exists && !workspace.isTaskPageVisible }
        return exists && workspace.isTaskPageVisible
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
            Text("审阅接续上下文").zivviFont(.title3)
            ScrollView {
                VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                    LabeledContent("目的会话") { Text(destinationLabel) }
                    if agents.isEmpty {
                        Text("没有可用的接收智能体").foregroundStyle(ZivviTheme.secondaryText)
                    } else {
                        Picker("接收智能体", selection: $recipient) {
                            ForEach(agents, id: \.self) { Text(verbatim: workspace.runtimeDisplayName(for: $0)).tag($0) }
                        }
                    }
                    if case .new = route.destination, !worktrees.isEmpty {
                        Picker("接续目录", selection: $directorySource) {
                            Text("项目目录").tag(nil as UUID?)
                            ForEach(worktrees) { item in Text(verbatim: item.worktreePath ?? "").tag(Optional(item.id)) }
                        }.onChange(of: directorySource) { refresh = UUID() }
                    }
                    if !directory.isEmpty { LabeledContent("工作目录") { Text(verbatim: directory).lineLimit(2).truncationMode(.middle).help(directory).textSelection(.enabled) } }
                    if let handoff, handoff.coverage != .available { Text("旧段的本地历史不完整。").foregroundStyle(ZivviTheme.secondaryText) }
                    if let head { LabeledContent("已核对 Git HEAD") { Text(verbatim: head).textSelection(.enabled) } }
                    else if let candidate {
                        LabeledContent("登记的候选（未核验）") { Text(verbatim: candidate).textSelection(.enabled) }
                        if candidateTruncated { Text("登记值已截断").foregroundStyle(ZivviTheme.secondaryText) }
                    } else if checkedRegistration {
                        Text("未登记候选").foregroundStyle(ZivviTheme.secondaryText)
                    }
                    if let snapshot {
                        ZivviDivider()
                        Text(verbatim: snapshot.title).lineLimit(3).textSelection(.enabled)
                        DisclosureGroup("工作引用") {
                            Text(verbatim: scopeText(snapshot)).zivviFont(.caption).textSelection(.enabled)
                        }.disclosureGroupStyle(FlatDisclosureStyle(chevronEdge: .leading))
                        Toggle("附上已提交的工作概览", isOn: $includeSummary)
                        if includeSummary {
                            if snapshot.truncated { Text("工作概览已截断").foregroundStyle(ZivviTheme.warningText) }
                            material(snapshot.text)
                        }
                        ForEach(readable(snapshot), id: \.anchor) { reference in
                            let excerpt = selected[reference.anchor]
                            Button {
                                if excerpt != nil { selected[reference.anchor] = nil }
                                else { Task { await add(reference, from: snapshot) } }
                            } label: {
                                Text(excerpt == nil ? "附上摘录：\(reference.label)" : "移除摘录：\(reference.label)")
                            }
                            .buttonStyle(FlatControlButtonStyle())
                            .disabled(reference.unavailable)
                            if reference.unavailable { Text("历史不可用").foregroundStyle(ZivviTheme.secondaryText) }
                            if let excerpt {
                                if excerpt.partial { Text("历史来源不完整").foregroundStyle(ZivviTheme.warningText) }
                                if excerpt.truncated { Text("摘录已截断").foregroundStyle(ZivviTheme.secondaryText) }
                                material(excerpt.text)
                            }
                        }
                        TextField("给接收智能体的附注（可选）", text: $note, axis: .vertical)
                            .textFieldStyle(.roundedBorder).lineLimit(2...5)
                    }
                    if let error {
                        Text(verbatim: error).foregroundStyle(ZivviTheme.warningText)
                        Button("重新读取") { refresh = UUID() }
                    }
                }
                .disabled(busy)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if case .revise(let original) = route.destination {
                    Button("移除接续上下文") { Task { await discard(original) } }
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存到会话") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || snapshot == nil || !agents.contains(recipient))
            }
            .disabled(busy)
        }
        .padding(ZivviSpacing.dialogSectionGap)
        .frame(minWidth: 390, idealWidth: 540, minHeight: 320, idealHeight: 470)
        .interactiveDismissDisabled(busy)
        .onAppear { live = true }
        .onDisappear { live = false }
        .task(id: refresh) { await load() }
    }

    private var worktrees: [SessionReference] {
        var seen = Set<String>()
        return workspace.state.sessions.filter { ref in
            guard ref.projectID == route.target.projectID, ref.archivedAt == nil, let path = ref.worktreePath else { return false }
            return seen.insert(path).inserted
        }
    }

    private var destinationLabel: String {
        switch route.destination {
        case .new: String(localized: "新的本地会话")
        case .handoff, .revise: workspace.state.sessions.first(where: { $0.id == route.owner?.sessionID })?.title ?? String(localized: "会话不可用")
        }
    }

    private func material(_ text: String) -> some View {
        Text(verbatim: text).zivviFont(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func scopeText(_ snapshot: WorkContinuitySnapshot) -> String {
        var ids = ["ProjectID \(snapshot.target.projectID)", "TaskID \(snapshot.target.taskID)"]
        if let phase = snapshot.target.phaseID { ids.append("PhaseID \(phase)") }
        ids.append("Revision \(snapshot.revision)")
        return ids.joined(separator: "\n")
    }

    private func readable(_ snapshot: WorkContinuitySnapshot) -> [WorkContinuityReference] {
        snapshot.references.filter {
            switch $0.anchor { case .message, .turn: true; default: false }
        }
    }

    private func load() async {
        guard !busy, let domain = workspace.tasks else { return }
        busy = true
        defer { busy = false }
        if !agents.contains(recipient) { recipient = agents.first ?? "" }
        snapshot = nil
        handoff = nil
        head = nil
        candidate = nil
        checkedRegistration = false
        candidateTruncated = false
        selected = [:]
        includeSummary = false
        do {
            if case .revise(let original) = route.destination { note = original.materials.note }
            let path = try await workspace.continuationDirectory(projectID: route.target.projectID, sessionID: route.owner?.sessionID ?? directorySource)
            guard current, let result = try await domain.continuitySnapshot(route.target, directory: path, access: .init(userIn: route.target.projectID)) else {
                throw WorkContinuationError.missing
            }
            directory = path
            candidate = result.candidatePreview
            candidateTruncated = result.candidateTruncated
            checkedRegistration = true
            head = try await workspace.confirmedWorkHead(result.candidate, in: path)
            if case .handoff(let owner) = route.destination {
                handoff = try await workspace.prepareHandoff(for: owner.sessionID, localOnly: true)
            }
            guard current else { throw WorkContinuationError.stale }
            var omitted = false
            if case .revise(let original) = route.destination {
                let materials = original.materials
                includeSummary = materials.summaryFingerprint == WorkContinuationSelection.fingerprint(result.text)
                omitted = materials.includeSummary && !includeSummary
                if let reader = domain as? any WorkContinuityReading {
                    for item in materials.evidence {
                        if let excerpt = try await reader.continuityHistory(item.anchor, target: route.target, expectedRevision: result.revision,
                                                                           access: .init(userIn: route.target.projectID)),
                           WorkContinuationEvidence(anchor: item.anchor, excerpt: excerpt) == item {
                            selected[item.anchor] = excerpt
                        } else { omitted = true }
                    }
                }
            }
            guard current else { throw WorkContinuationError.stale }
            snapshot = result
            error = omitted ? String(localized: "此前选中的部分材料已变化，请重新选择。") : nil
        } catch { self.error = error.localizedDescription }
    }

    private func add(_ reference: WorkContinuityReference, from snapshot: WorkContinuitySnapshot) async {
        guard !busy, let reader = workspace.tasks as? any WorkContinuityReading else { return }
        busy = true
        defer { busy = false }
        do {
            guard let excerpt = try await reader.continuityHistory(reference.anchor, target: route.target, expectedRevision: snapshot.revision,
                                                                  access: .init(userIn: route.target.projectID)), current else { throw WorkContinuationError.missing }
            selected[reference.anchor] = excerpt
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func save() async {
        guard !busy, current, let snapshot, agents.contains(recipient) else { return }
        busy = true
        defer { busy = false }
        let evidence = snapshot.references.compactMap { ref in
            selected[ref.anchor].map { WorkContinuationEvidence(anchor: ref.anchor, excerpt: $0) }
        }
        let selection = WorkContinuationSelection(target: route.target, revision: snapshot.revision, directory: directory,
                                                  confirmedHead: head, summary: includeSummary ? snapshot.text : nil, evidence: evidence, note: note)
        do {
            let id: UUID
            switch route.destination {
            case .new:
                id = try await workspace.createContinuationSession(selection, runtimeID: recipient, isCurrent: { current })
            case .handoff(let owner):
                guard let handoff, try await workspace.commitHandoff(handoff, to: recipient, selection: nil, modelName: nil,
                    context: "", continuation: selection, isCurrent: { current }, for: owner.sessionID) else { throw WorkContinuationError.storage }
                id = owner.sessionID
            case .revise(let original):
                try await workspace.updateContinuation(selection, replacing: original, isCurrent: { current })
                id = original.recipient.sessionID
            }
            guard live else { return }
            completed(id)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private func discard(_ original: WorkContinuation) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await workspace.updateContinuation(nil, replacing: original, isCurrent: { current })
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
