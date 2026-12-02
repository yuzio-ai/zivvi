import SwiftUI
import AgentRuntimeCore
import OrchestrationCore

struct ACPHistoryImportView: View {
    let workspace: WorkspaceController
    let settings: AppSettings
    let projectID: UUID
    let directory: String
    let imported: () -> Void
    let openAgentSettings: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var agentID: String?
    @State private var authentication: RuntimeAgentAuthentication?
    @State private var control: (any RuntimeAgentControl)?
    @State private var page: RuntimeRemoteSessionPage?
    @State private var sessions: [RuntimeRemoteSession] = []
    @State private var error: String?
    @State private var loading = false
    @State private var authenticating = false
    @State private var needsLogin = false
    @State private var blockedCursor: String?
    @State private var interactions: [RuntimeInteraction] = []
    @State private var replying = false
    @State private var nextPage: Task<Void, Never>?
    @State private var replyTask: Task<Void, Never>?
    @State private var activeQuery: ActiveQuery?
    @State private var loadGeneration = 0
    @State private var connectedHostID: UUID?
    @State private var disconnectedHostID: UUID?
    @State private var importReview: ImportReview?
    @State private var importTask: Task<Void, Never>?

    private var importing: Bool { importTask != nil }

    private struct ImportReview {
        enum DirectoryStatus {
            case checking
            case ready([String])
            case unavailable
        }

        let id = UUID()
        let session: RuntimeRemoteSession
        var status: DirectoryStatus = .checking
    }

    private struct Query: Equatable {
        let agent: String?
        let generation: Int
    }

    private struct ActiveQuery: Equatable {
        let query: Query
        let id = UUID()
    }

    enum HistoryRecovery: Equatable {
        case waiting, reload, loginInSettings, failed(String)
    }

    private var agents: [RuntimeAgentProfile] { settings.acpAgents.filter(\.enabled) }
    private var connectionStatus: ACPPoolStatus? { agentID.flatMap { settings.acpPoolStatuses[$0] } }
    private var query: Query { .init(agent: agentID, generation: loadGeneration) }
    private var historyRecovery: HistoryRecovery { Self.recovery(after: disconnectedHostID, status: connectionStatus) }
    private var offersSettingsLogin: Bool {
        historyRecovery == .loginInSettings || (needsLogin && authentication?.methods.isEmpty != false)
    }
    private var visibleError: String? {
        switch historyRecovery {
        case .failed(let detail): return detail
        case .loginInSettings: return String(localized: "请先在智能体设置中登录，再重新读取历史。")
        default: return error
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
            VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                Text("从 Agent 导入会话").zivviFont(.title3, weight: .semibold)
                Text(verbatim: directory).zivviFont(.caption).textSelection(.enabled)
            }
            Picker("Agent", selection: $agentID) {
                Text("请选择").tag(nil as String?)
                ForEach(agents) { agent in Text(agent.name).tag(Optional(agent.id)) }
            }
            .disabled(importReview != nil || importing)
            if let request = interactions.first, let elicitation = request.elicitation {
                ACPElicitationView(request: request, elicitation: elicitation, submitting: replying, reply: reply)
                    .id(request.id)
            } else if needsLogin, let control, let authentication, !authentication.methods.isEmpty {
                VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                    ForEach(authentication.methods, id: \.identity) { method in
                        Button(method.displayName(in: authentication.methods)) {
                            guard let agentID, let activeQuery, isCurrent(activeQuery), nextPage == nil else { return }
                            let cursor = blockedCursor
                            let previousConnection = authentication.connectionID
                            authenticating = true
                            nextPage = Task {
                                defer { finishPageAction(activeQuery) }
                                do {
                                    try await settings.performACPAuthentication(for: agentID) {
                                        try await control.authenticate(methodID: method.id)
                                    }
                                    let updated = await control.authentication
                                    let hostID = await control.sharedConnectionID
                                    guard isCurrent(activeQuery) else { return }
                                    self.authentication = updated
                                    connectedHostID = hostID
                                    let resume = updated.connectionID == previousConnection
                                    if !resume {
                                        page = nil
                                        sessions = []
                                        blockedCursor = nil
                                    }
                                    await load(control, cursor: resume ? cursor : nil, for: activeQuery)
                                } catch where isCurrent(activeQuery) { errorMessage(error) }
                                  catch {}
                            }
                        }
                        .disabled(authenticating || loading)
                    }
                }
            }
            if let visibleError {
                VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                    Text(visibleError).foregroundStyle(ZivviTheme.errorText)
                    if !loading, importReview == nil, !importing, !needsLogin || offersSettingsLogin {
                        Button("重新读取") { loadGeneration += 1 }
                    }
                    if !loading, offersSettingsLogin, let agentID {
                        Button("在设置中登录") { openAgentSettings(agentID) }
                    }
                }
            }
            if loading || importing { FlatProgressView() }
            if let importReview {
                reviewContent(importReview)
            } else if !sessions.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: ZivviSpacing.menuItemGap) {
                        ForEach(sessions, id: \.idBytes) { session in
                            Button {
                                guard let agentID, let page, !importing else { return }
                                error = nil
                                if page.canRestore, !session.additionalDirectories.isEmpty,
                                   !workspace.hasImportedRemoteSession(session.id, agentID: agentID) {
                                    importReview = ImportReview(session: session)
                                } else {
                                    importSession(session)
                                }
                            } label: {
                                HStack(spacing: ZivviSpacing.dialogItemGap) {
                                    FlatMenuRow(title: Text(verbatim: session.title ?? session.id))
                                    if let updatedAt = session.updatedAt {
                                        Text(updatedAt, format: .dateTime.year().month().day().hour().minute())
                                            .zivviFont(.caption)
                                            .foregroundStyle(ZivviTheme.secondaryText)
                                            .layoutPriority(1)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 330)
                .disabled(loading || authenticating || importing || !interactions.isEmpty)
            } else if page != nil && !loading {
                Text("此工作目录没有可导入的会话。")
            }
            HStack {
                if importReview == nil, let cursor = page?.nextCursor, let control {
                    Button("加载更多") {
                        guard let activeQuery, isCurrent(activeQuery), nextPage == nil else { return }
                        nextPage = Task {
                            defer { finishPageAction(activeQuery) }
                            await load(control, cursor: cursor, for: activeQuery)
                        }
                    }
                    .disabled(loading || importing)
                }
                Spacer()
                if importReview != nil {
                    Button("返回会话列表") {
                        importReview = nil
                        error = nil
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(importing)
                } else {
                    Button("关闭") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(importing)
                }
            }
        }
        .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
        .interactiveDismissDisabled(importing)
        .padding(22)
        .frame(width: 560)
        .onAppear { agentID = agents.first?.id }
        .onChange(of: agents.map(\.id)) { _, enabled in
            if let agentID, !enabled.contains(agentID) { self.agentID = nil }
        }
        .onChange(of: agentID) { _, _ in disconnectedHostID = nil }
        .onChange(of: connectionStatus) { _, _ in restartHistoryIfReady() }
        .task(id: query) { [query] in await readHistory(query) }
        .onDisappear { resetQuery() }
    }

    private func reviewContent(_ review: ImportReview) -> some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            Text("确认附加工作目录")
                .zivviFont(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: review.session.title ?? review.session.id)
            switch review.status {
            case .checking:
                FlatProgressView("正在检查附加目录…")
            case .ready(let directories):
                Text("恢复会话时，Agent 可在已启用的权限范围内访问下列目录。")
                    .foregroundStyle(ZivviTheme.secondaryText)
                ScrollView {
                    VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                        ForEach(Array(directories.enumerated()), id: \.offset) { _, path in
                            Text(verbatim: Self.directoryLabel(path))
                                .zivviFont(.caption)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 160)
                .fixedSize(horizontal: false, vertical: true)
            case .unavailable:
                Text("无法确认这组附加目录。可以仅使用主目录导入。")
                    .foregroundStyle(ZivviTheme.errorText)
            }
            HStack {
                Button("仅使用主目录导入") { importSession(review.session, confirmedDirectories: []) }
                if case .ready(let directories) = review.status {
                    Button("允许目录并导入") { importSession(review.session, confirmedDirectories: directories) }
                }
            }
            .disabled(importing || loading || !interactions.isEmpty)
        }
        .task(id: review.id) { await checkDirectories(review) }
    }

    private func checkDirectories(_ review: ImportReview) async {
        guard case .checking = review.status, let activeQuery, isCurrent(activeQuery) else { return }
        let directories = await WorkspaceController.reviewableACPDirectories(review.session.additionalDirectories)
        guard isCurrent(activeQuery), importReview?.id == review.id, sessions.contains(review.session) else { return }
        importReview?.status = directories.map(ImportReview.DirectoryStatus.ready) ?? .unavailable
    }

    private static func directoryLabel(_ path: String) -> String {
        var label = ""
        for scalar in path.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                label += "\\u{" + String(scalar.value, radix: 16) + "}"
            default:
                label.unicodeScalars.append(scalar)
            }
        }
        return label
    }

    private func importSession(_ session: RuntimeRemoteSession, confirmedDirectories: [String]? = nil) {
        guard let agentID, let page, let activeQuery, isCurrent(activeQuery),
              !importing, sessions.contains(session) else { return }
        error = nil
        importTask = Task {
            let importedID = await workspace.importRemoteSession(
                session, projectID: projectID, agentID: agentID,
                canRestore: page.canRestore, canDelete: page.canDelete,
                confirmedAdditionalDirectories: confirmedDirectories
            )
            guard isCurrent(activeQuery) else { return }
            importTask = nil
            if importedID != nil {
                imported()
                dismiss()
            } else if importReview != nil {
                importReview = ImportReview(session: session)
                error = String(localized: "无法导入会话，请检查目录后重试。")
            } else {
                error = String(localized: "无法导入会话，请重试。")
            }
        }
    }

    private func readHistory(_ query: Query) async {
        guard !Task.isCancelled, query == self.query else { return }
        resetQuery()
        error = nil
        guard let agentID = query.agent else { return }
        let active = ActiveQuery(query: query)
        activeQuery = active
        loading = true
        do {
            let opened = try await settings.openACPControl(agentID: agentID, directory: URL(fileURLWithPath: directory))
            let methods = await opened.authentication
            let hostID = await opened.sharedConnectionID
            if isCurrent(active) {
                connectedHostID = hostID
                disconnectedHostID = nil
                authentication = methods
                control = opened
                let events = Task {
                    for await envelope in opened.events {
                        guard isCurrent(active) else { return }
                        consume(envelope.event)
                        guard isCurrent(active) else { return }
                    }
                }
                await withTaskCancellationHandler {
                    await load(opened, cursor: nil, for: active)
                    await events.value
                } onCancel: { events.cancel() }
            }
            try await settings.closeACPHistoryControl(opened)
            if isCurrent(active) {
                resetQuery()
                error = String(localized: "尚未连接运行时。")
            }
        } catch where isCurrent(active) {
            loading = false
            errorMessage(error)
            restartHistoryIfReady()
        } catch {}
    }

    private func isCurrent(_ active: ActiveQuery) -> Bool {
        !Task.isCancelled && activeQuery == active && active.query == query
    }

    private func resetQuery() {
        activeQuery = nil
        nextPage?.cancel()
        nextPage = nil
        replyTask?.cancel()
        replyTask = nil
        control = nil
        connectedHostID = nil
        authentication = nil
        page = nil
        sessions = []
        blockedCursor = nil
        interactions = []
        needsLogin = false
        loading = false
        authenticating = false
        replying = false
        importReview = nil
        importTask?.cancel()
        importTask = nil
    }

    private func finishPageAction(_ active: ActiveQuery) {
        guard isCurrent(active) else { return }
        authenticating = false
        nextPage = nil
    }

    private func load(_ connection: any RuntimeAgentControl, cursor: String?, for active: ActiveQuery) async {
        guard isCurrent(active) else { return }
        loading = true
        needsLogin = false
        error = nil
        do {
            let result = try await connection.list(cursor: cursor)
            guard isCurrent(active) else { return }
            sessions = Self.appendingHistoryPage(result.sessions, to: sessions)
            page = result
        } catch where isCurrent(active) {
            needsLogin = (error as? RuntimeFailure)?.kind == .authentication
            blockedCursor = cursor
            errorMessage(error)
        } catch { return }
        if isCurrent(active) { loading = false }
    }

    static func appendingHistoryPage(_ incoming: [RuntimeRemoteSession],
                                     to existing: [RuntimeRemoteSession]) -> [RuntimeRemoteSession] {
        var seen = Set(existing.map(\.idBytes))
        return existing + incoming.filter { seen.insert($0.idBytes).inserted }
    }

    static func recovery(after previous: UUID?, status: ACPPoolStatus?) -> HistoryRecovery {
        switch status {
        case .ready(let host), .needsLogin(let host?):
            return previous.map { $0 != host } == true ? .reload : .waiting
        case .dedicated:
            return previous != nil ? .reload : .waiting
        case .needsLogin(nil):
            return .loginInSettings
        case .failed(let detail) where previous != nil:
            return .failed(detail)
        default:
            return .waiting
        }
    }

    private func restartHistoryIfReady() {
        guard !loading, historyRecovery == .reload else { return }
        disconnectedHostID = nil
        loadGeneration += 1
    }

    private func consume(_ event: AgentEvent) {
        switch event {
        case .batch(let events):
            for event in events {
                guard activeQuery != nil else { return }
                consume(event)
            }
        case .interaction(let request): interactions.append(request)
        case .interactionEnded(let id, _): interactions.removeAll { $0.id == id }
        case .failure(let failure): errorMessage(failure)
        case .disconnected:
            disconnectedHostID = connectedHostID
            resetQuery()
            restartHistoryIfReady()
        default: break
        }
    }

    private func reply(_ answer: InteractionResponse) {
        guard let request = interactions.first, let control, let activeQuery, isCurrent(activeQuery), replyTask == nil else { return }
        replying = true
        replyTask = Task {
            defer {
                if isCurrent(activeQuery) {
                    replying = false
                    replyTask = nil
                }
            }
            do { try await control.respond(to: request, with: answer) }
            catch where isCurrent(activeQuery) { errorMessage(error) }
            catch {}
        }
    }

    private func errorMessage(_ failure: Error) {
        error = (failure as? RuntimeFailure)?.detail ?? failure.localizedDescription
    }
}
