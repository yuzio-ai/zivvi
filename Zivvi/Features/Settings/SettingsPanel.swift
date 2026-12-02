import SwiftUI
import UserNotifications
import AgentRuntimeCore
import OrchestrationCore

enum SettingsSection: String, CaseIterable, Identifiable {
    case general, projects, providers, archived
    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .general: "通用"
        case .projects: "项目"
        case .providers: LocalizedStringResource("settings.section.agents", defaultValue: "智能体",
                                                 comment: "Title of the settings section for managing agents")
        case .archived: "已归档"
        }
    }


}

struct ProviderConnectionRequest: Equatable {
    let runtimeID: String
    let sequence: Int

    static func hasDestination(for runtimeID: String, agents: [RuntimeAgentProfile]) -> Bool {
        agents.contains { $0.id == runtimeID }
    }
}

struct SettingsPanelNavigation {
    var section: SettingsSection {
        didSet { if section != oldValue { connectionRequest = nil } }
    }
    var selectedAgentID: String? {
        didSet { if selectedAgentID != oldValue { connectionRequest = nil } }
    }
    private(set) var connectionRequest: ProviderConnectionRequest?
    private var lastConnectionSequence = 0

    init(section: SettingsSection, connectionRequest: ProviderConnectionRequest?, agents: [RuntimeAgentProfile]) {
        self.section = section
        openConnection(connectionRequest, agents: agents)
    }

    mutating func openConnection(_ request: ProviderConnectionRequest?, agents: [RuntimeAgentProfile]) {
        guard let request, request.sequence > lastConnectionSequence,
              ProviderConnectionRequest.hasDestination(for: request.runtimeID, agents: agents) else { return }
        lastConnectionSequence = request.sequence
        section = .providers
        selectedAgentID = request.runtimeID
        connectionRequest = request
    }

    mutating func consumeConnection(_ request: ProviderConnectionRequest) -> Bool {
        guard connectionRequest == request else { return false }
        connectionRequest = nil
        return true
    }

    mutating func agentRemoved(_ agentID: String) {
        if selectedAgentID == agentID { selectedAgentID = nil }
    }
}

struct SettingsPanel: View {
    private enum ScrollAnchor { case top }

    let workspace: WorkspaceController
    let availableSize: CGSize
    let settings: AppSettings
    @Binding private var providerConnectionRequest: ProviderConnectionRequest?
    let worktreesForProject: @Sendable (String) async -> [GitWorktree]?
    let projectDeleted: (UUID) -> Void
    let openArchivedSession: (UUID) -> Void
    let close: () -> Void
    let restart: () -> Void
    @State private var navigation: SettingsPanelNavigation
    @State private var projects: SettingsProjectState
    @State private var agentOrder: [String]
    @State private var agentPresentations: [String: ACPAgentSettingsPresentation]
    @State private var showsAddAgentSheet = false
    @AppStorage("settings.agents.expanded") private var agentsExpanded = true
    @FocusState private var focusedAgentID: String?
    @State private var showsRestartPrompt = false
    @State private var restartAfterPrompt = false

    init(workspace: WorkspaceController, settings: AppSettings, initialSection: SettingsSection,
         preferredProjectID: UUID?, availableSize: CGSize = .zero,
         providerConnectionRequest: Binding<ProviderConnectionRequest?> = .constant(nil),
         projectState: SettingsProjectState? = nil,
         worktreesForProject: @escaping @Sendable (String) async -> [GitWorktree]? = { await GitRepositoryInspector.worktrees(in: $0) },
         projectDeleted: @escaping (UUID) -> Void = { _ in },
         openArchivedSession: @escaping (UUID) -> Void = { _ in },
         close: @escaping () -> Void, restart: @escaping () -> Void) {
        self.workspace = workspace
        self.availableSize = availableSize
        self.settings = settings
        _providerConnectionRequest = providerConnectionRequest
        self.worktreesForProject = worktreesForProject
        self.projectDeleted = projectDeleted
        self.openArchivedSession = openArchivedSession
        self.close = close
        self.restart = restart
        _navigation = State(initialValue: SettingsPanelNavigation(section: initialSection,
                                                                  connectionRequest: providerConnectionRequest.wrappedValue,
                                                                  agents: settings.acpAgents))
        _projects = State(initialValue: projectState ?? SettingsProjectState(selectedID: preferredProjectID))
        _agentOrder = State(initialValue: settings.acpAgents.map(\.id))
        _agentPresentations = State(initialValue: Dictionary(uniqueKeysWithValues: settings.acpAgents.map {
            ($0.id, ACPAgentSettingsPresentation(modelDirectory: settings.acpModelDirectory(for: $0.id)))
        }))
    }

    static let maximumPanelWidth: CGFloat = 1600
    static let maximumPanelHeight: CGFloat = 1060
    static let panelInset: CGFloat = 72
    static let maximumReadingWidth: CGFloat = 880

    static func panelSize(for availableSize: CGSize) -> CGSize {
        // Keep uniform room around the sheet and cap its size only on very large displays.
        guard availableSize.width > 0, availableSize.height > 0 else { return CGSize(width: 780, height: 460) }
        return CGSize(width: min(maximumPanelWidth, max(1, availableSize.width - panelInset)),
                      height: min(maximumPanelHeight, max(1, availableSize.height - panelInset)))
    }

    static func navigationWidth(for panelWidth: CGFloat) -> CGFloat {
        min(216, max(136, panelWidth * 0.20))
    }

    private var panelSize: CGSize {
        Self.panelSize(for: availableSize)
    }

    private var section: SettingsSection { navigation.section }
    private var selectedAgentID: String? {
        settings.acpAgents.first { $0.id == navigation.selectedAgentID }?.id
            ?? settings.defaultRuntimeID ?? settings.acpAgents.first?.id
    }

    var body: some View {
        let size = panelSize
        let horizontalInset: CGFloat = size.width < 720 ? 16 : 24
        let navigationWidth = Self.navigationWidth(for: size.width)
        let contentWidth = size.width - navigationWidth - horizontalInset * 2
        let typography = ZivviTypography(size: settings.interfaceFontSize)
        let compactRows = contentWidth < 32 * typography.pointSize(for: .body)
        let currentProject = projects.selectedProject(in: workspace.state.projects)
        HStack(spacing: 0) {
            settingsNavigation.frame(width: navigationWidth)
            ZivviDivider(axis: .vertical)
            VStack(spacing: 0) {
                SettingsHeader(section: section == .providers ? nil : section, leadingInset: horizontalInset, close: close)
                if section == .providers {
                    agentSettings(horizontalInset: horizontalInset)
                } else {
                    ZivviDivider()
                    if section == .projects, let currentProject {
                        VStack(alignment: .leading, spacing: 0) {
                            SettingsProjectPicker(projects: workspace.state.projects, project: currentProject) { projects.selectedID = $0 }
                                .padding(.vertical, 10)
                            SettingsDivider()
                        }
                        .frame(maxWidth: Self.maximumReadingWidth, alignment: .leading)
                        .padding(.horizontal, horizontalInset)
                        .frame(maxWidth: .infinity)
                    }
                    ScrollViewReader { scroll in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                switch section {
                                case .general:
                                    GeneralSettingsView(workspace: workspace, settings: settings)
                                case .projects:
                                    ProjectSettingsView(workspace: workspace, settings: settings, state: projects,
                                                        worktreesForProject: worktreesForProject, projectDeleted: projectDeleted)
                                case .archived:
                                    ArchivedSessionsSettings(workspace: workspace, openSession: openArchivedSession)
                                case .providers: EmptyView()
                                }
                            }
                            .frame(maxWidth: Self.maximumReadingWidth, alignment: .leading)
                            .padding(.horizontal, horizontalInset)
                            .padding(.vertical, 24)
                            .frame(maxWidth: .infinity)
                            .id(ScrollAnchor.top)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .focusSection()
                        .onChange(of: currentProject?.id) { _, _ in
                            if section == .projects { scroll.scrollTo(ScrollAnchor.top, anchor: .top) }
                        }
                        .onChange(of: section) { _, selection in
                            if selection == .archived { scroll.scrollTo(ScrollAnchor.top, anchor: .top) }
                        }
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .background(ZivviTheme.pageBackground)
        .environment(\.settingsCompactRows, compactRows)
        .zivviTypography(settings.interfaceFontSize)
        .accessibilityIdentifier("settings-panel")
        .onChange(of: settings.acpAgents.map(\.id)) { oldIDs, ids in
            if let selected = navigation.selectedAgentID, !ids.contains(selected),
               let index = oldIDs.firstIndex(of: selected) {
                navigation.selectedAgentID = ids.isEmpty ? nil : ids[min(index, ids.count - 1)]
                if let id = navigation.selectedAgentID { agentPresentations[id]?.tab = .connection }
            }
            agentOrder = ids
            agentPresentations = Dictionary(uniqueKeysWithValues: ids.map { id in
                (id, agentPresentations[id] ?? ACPAgentSettingsPresentation(modelDirectory: settings.acpModelDirectory(for: id)))
            })
        }
        .onChange(of: settings.acpAgents.isEmpty, initial: true) { _, empty in
            if empty { agentsExpanded = true }
        }
        .onChange(of: section, initial: true) {
            if section == .providers, navigation.selectedAgentID == nil {
                navigation.selectedAgentID = selectedAgentID
            }
        }
        .onChange(of: providerConnectionRequest, initial: true) { _, request in
            navigation.openConnection(request, agents: settings.acpAgents)
            if navigation.connectionRequest != nil { agentsExpanded = true }
        }
        .onDisappear {
            for agent in settings.acpAgents { settings.cancelACPCheck(agent.id) }
        }
        .onChange(of: settings.interfaceLanguage) { showsRestartPrompt = true }
        .sheet(isPresented: $showsAddAgentSheet) {
            AddACPAgentSheet(settings: settings, existingAgents: settings.acpAgents, missingBindings: missingAgentBindings) { id in
                if agentPresentations[id] == nil { agentPresentations[id] = ACPAgentSettingsPresentation(modelDirectory: settings.acpModelDirectory(for: id)) }
                agentsExpanded = true
                selectAgent(id)
                showsAddAgentSheet = false
            } onCancel: {
                showsAddAgentSheet = false
            }
            .zivviTypography(settings.interfaceFontSize)
            .presentationBackground(ZivviTheme.pageBackground)
        }
        .sheet(isPresented: $showsRestartPrompt, onDismiss: finishRestartPrompt) {
            FlatConfirmation(
                request: ConfirmationRequest(
                    title: "重新启动 Zivvi？",
                    message: "语言设置已保存，重新启动 Zivvi 后生效。",
                    confirmTitle: "重新启动",
                    destructive: false,
                    cancelTitle: "稍后",
                    defaultsToCancel: workspace.terminationWouldInterruptWork
                ) {
                    restartAfterPrompt = true
                    showsRestartPrompt = false
                },
                cancel: { showsRestartPrompt = false }
            )
            .presentationBackground(ZivviTheme.pageBackground)
        }
    }

    private func agentSettings(horizontalInset: CGFloat) -> some View {
        let presentation = selectedAgentID.flatMap { agentPresentations[$0] }
        return VStack(spacing: 0) {
            if let presentation {
                ACPAgentSettingsTabs(presentation: presentation)
                    .frame(maxWidth: Self.maximumReadingWidth)
                    .padding(.horizontal, horizontalInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ScrollViewReader { scroll in
                ScrollView {
                    Group {
                        if let id = selectedAgentID, let presentation = agentPresentations[id] {
                            ACPAgentSettingsView(
                                workspace: workspace, settings: settings, agentID: id,
                                presentation: presentation, connectionRequest: navigation.connectionRequest,
                                scroll: scroll, consumeConnection: consumeConnection
                            ) {
                                agentPresentations.removeValue(forKey: id)
                            }
                        } else {
                            VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                                Text("暂无智能体").zivviFont(.headline)
                                Button("添加智能体…") { showsAddAgentSheet = true }
                                    .buttonStyle(FlatControlButtonStyle(treatment: .prominent))
                                    .disabled(workspace.isShuttingDown || workspace.hasPendingExecutionControls)
                            }
                        }
                    }
                    .id(selectedAgentID)
                    .frame(maxWidth: Self.maximumReadingWidth, alignment: .leading)
                    .padding(.horizontal, horizontalInset)
                    .padding(.top, presentation == nil ? 0 : ZivviSpacing.dialogSectionGap)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(ScrollAnchor.top)
                }
                .onChange(of: selectedAgentID) {
                    if navigation.connectionRequest == nil { scroll.scrollTo(ScrollAnchor.top, anchor: .top) }
                }
                .onChange(of: presentation?.tab) {
                    if navigation.connectionRequest == nil { scroll.scrollTo(ScrollAnchor.top, anchor: .top) }
                }
                .scrollBounceBehavior(.basedOnSize)
                .focusSection()
            }
        }
    }

    private var settingsNavigation: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("设置").zivviFont(.title3, weight: .semibold)
                .padding(.horizontal, 8).padding(.bottom, 8)
                .accessibilityAddTraits(.isHeader)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        navigationRow(.general)
                        navigationRow(.projects)
                        DisclosureGroup(isExpanded: $agentsExpanded) {
                            ForEach(settings.acpAgents) { agent in
                                agentListRow(agent)
                            }
                            Button {
                                showsAddAgentSheet = true
                            } label: {
                                LightningLabel("添加智能体…", icon: .plus, size: 13)
                                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                                    .padding(.horizontal, 8)
                            }
                            .buttonStyle(FlatControlButtonStyle(inset: false))
                            .padding(.leading, 12)
                            .disabled(workspace.isShuttingDown || workspace.hasPendingExecutionControls)
                            .accessibilityIdentifier("settings-add-agent")
                        } label: {
                            Text(SettingsSection.providers.title)
                                .zivviFont(.body, weight: section == .providers ? .semibold : .regular)
                                .frame(minHeight: 34)
                                .padding(.leading, 8)
                                .padding(.trailing, 3)
                                .accessibilityHint(section == .providers && !agentsExpanded ? Text("包含当前选中的智能体") : Text(""))
                                .accessibilityIdentifier("settings-providers")
                        }
                        .disclosureGroupStyle(FlatDisclosureStyle())
                        navigationRow(.archived)
                    }
                    .padding(.trailing, 4)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: selectedAgentID) {
                    if section == .providers, let selectedAgentID { scroll.scrollTo(selectedAgentID) }
                }
                .onMoveCommand { direction in
                    guard direction == .up || direction == .down, let focusedAgentID,
                          let index = agentOrder.firstIndex(of: focusedAgentID) else { return }
                    let next = index + (direction == .down ? 1 : -1)
                    guard agentOrder.indices.contains(next) else { return }
                    let id = agentOrder[next]
                    selectAgent(id)
                    scroll.scrollTo(id)
                    self.focusedAgentID = id
                }
                .focusSection()
            }
        }
        .padding(12)
    }

    private func selectAgent(_ id: String) {
        if section != .providers || selectedAgentID != id { agentPresentations[id]?.tab = .connection }
        navigation.section = .providers
        navigation.selectedAgentID = id
    }

    private func navigationRow(_ candidate: SettingsSection) -> some View {
        Button { navigation.section = candidate } label: {
            Text(candidate.title)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                .padding(.horizontal, 8)
        }
        .buttonStyle(FlatControlButtonStyle(isSelected: section == candidate, inset: false))
        .accessibilityAddTraits(section == candidate ? .isSelected : [])
        .accessibilityIdentifier("settings-\(candidate.rawValue)")
    }

    private func agentListRow(_ agent: RuntimeAgentProfile) -> some View {
        let selected = section == .providers && selectedAgentID == agent.id
        let status = settings.agentAvailability(for: agent).attention
        return Button {
            selectAgent(agent.id)
        } label: {
            HStack(spacing: 8) {
                CodingAgentIcon(runtimeID: agent.id, displayName: agent.name, agents: [agent], side: 16)
                    .accessibilityHidden(true)
                Text(verbatim: agent.name).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let status {
                    LightningIconView(systemName: status.symbol, size: 11, tint: status.color)
                        .accessibilityHidden(true)
                        .help(status.title)
                }
            }
            .frame(minHeight: 32)
            .padding(.horizontal, 8)
        }
        .buttonStyle(FlatControlButtonStyle(isSelected: selected, hasKeyboardFocus: focusedAgentID == agent.id, inset: false))
        .focused($focusedAgentID, equals: agent.id)
        .help(agent.name)
        .accessibilityValue(status.map { Text($0.title) } ?? Text(""))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings-agent-\(agent.id)")
        .padding(.leading, 12)
    }

    private var missingAgentBindings: [AddACPAgentSheet.MissingAgentBinding] {
        var seen = Set(settings.acpAgents.map(\.id))
        return workspace.state.sessions.reversed().compactMap { session in
            guard session.isACPRuntime, seen.insert(session.runtimeID).inserted else { return nil }
            return .init(id: session.runtimeID, sessionTitle: session.displayTitle)
        }
    }

    private func finishRestartPrompt() {
        guard restartAfterPrompt else { return }
        restartAfterPrompt = false
        restart()
    }

    private func consumeConnection(_ request: ProviderConnectionRequest) -> Bool {
        navigation.consumeConnection(request)
    }
}

private struct SettingsHeader: View {
    let section: SettingsSection?
    let leadingInset: CGFloat
    let close: () -> Void

    var body: some View {
        HStack {
            if let section {
                Text(section.title)
                    .zivviFont(.title3, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer()
            Button(action: close) {
                IconButtonLabel(systemName: "xmark", weight: .medium)
                    .foregroundStyle(ZivviTheme.secondaryText)
            }
            .buttonStyle(FlatControlButtonStyle(inset: false))
            .keyboardShortcut(.cancelAction)
            .help("关闭设置")
            .accessibilityLabel("关闭设置")
            .accessibilityIdentifier("close-settings")
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, 14)
        .frame(height: 50)
    }
}

struct SettingsGroup<Content: View>: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey?
    @ViewBuilder let content: () -> Content

    init(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.detail = detail
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            VStack(alignment: .leading, spacing: ZivviSpacing.dialogLabelGap) {
                Text(title).zivviFont(.headline).accessibilityAddTraits(.isHeader)
                if let detail { Text(detail).settingsDetailLines() }
            }
            VStack(alignment: .leading, spacing: 0, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SettingsDivider: View {
    var body: some View {
        ZivviDivider(color: ZivviTheme.subtleDivider)
    }
}

extension View {
    func settingsDetailLines() -> some View {
        zivviFont(.callout).foregroundStyle(ZivviTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    func settingsRowInsets() -> some View { padding(.vertical, ZivviSpacing.dialogItemGap) }
}

private struct GeneralSettingsView: View {
    let workspace: WorkspaceController
    @Bindable var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
            SettingsGroup("通知") {
                NotificationSettings(notifications: settings.notifications).settingsRowInsets()
            }
            SettingsGroup("界面与文件") {
                FlatPanelPicker(title: "界面语言", selection: $settings.interfaceLanguage,
                                options: InterfaceLanguage.allCases,
                                detail: "下次启动 Zivvi 时生效。") { language in
                    switch language {
                    case .system: Text("跟随系统")
                    case .simplifiedChinese: Text(verbatim: "简体中文")
                    case .english: Text(verbatim: "English")
                    }
                }
                .settingsRowInsets()
                .accessibilityIdentifier("interface-language")
                SettingsDivider()
                FlatPanelPicker(title: "字体大小", selection: $settings.interfaceFontSize,
                                options: InterfaceFontSize.allCases,
                                detail: "即时生效，也可使用 ⌘+ / ⌘- 调整。") { fontSize in
                    Text(fontSize.title)
                }
                .settingsRowInsets()
                .accessibilityIdentifier("interface-font-size")
                SettingsDivider()
                VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                    FlatPanelPicker(title: "文件打开方式", selection: Binding(
                        get: { settings.fileOpen.preference },
                        set: { settings.fileOpen.preference = $0 }
                    ), options: FileOpenPreference.allCases,
                       detail: "点击对话中的文件或代码行时使用；找不到所选应用时改用系统默认。") { preference in
                        Text(preference.title)
                    }
                    .accessibilityIdentifier("file-open-preference")
                    if settings.fileOpen.preference == .custom {
                        TextField("命令，例如 code -g {path}:{line}", text: Binding(
                            get: { settings.fileOpen.customCommand },
                            set: { settings.fileOpen.customCommand = $0 }
                        ))
                        .flatInputSurface()
                        .accessibilityIdentifier("file-open-command")
                    }
                }
                .settingsRowInsets()
            }
            SettingsGroup("输入与对话") {
                ComposerPreferenceSettings(settings: settings)
            }
            SettingsGroup("额度") {
                Toggle(isOn: $settings.showsAntigravityQuota) {
                    VStack(alignment: .leading, spacing: ZivviSpacing.dialogLabelGap) {
                        Text("显示 Antigravity 额度").zivviFont(.body, weight: .semibold)
                        Text("开启后，通过本机 Antigravity CLI 查询额度并显示在底部状态栏。")
                            .zivviFont(.callout).foregroundStyle(ZivviTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(FlatToggleStyle())
                .settingsRowInsets()
                .accessibilityIdentifier("show-antigravity-quota")
            }
            SessionTitleSettingsView(workspace: workspace, settings: settings)
        }
    }

}

private struct ComposerPreferenceSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        FlatPanelPicker(title: "发送快捷键", selection: $settings.composerSendShortcut,
                        options: ComposerSendShortcut.allCases,
                        detail: "\(Text("立即应用于任务输入框。")) \(Text(settings.composerSendShortcut.keyHint))") {
            Text($0.title)
        }
        .settingsRowInsets()
        .accessibilityIdentifier("composer-send-shortcut")
    }
}

private struct NotificationSettings: View {
    let notifications: TaskNotifications

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            Toggle(isOn: Binding(
                get: { notifications.enabled },
                set: { notifications.setEnabled($0) }
            )) {
                VStack(alignment: .leading, spacing: ZivviSpacing.dialogLabelGap) {
                    Text("任务通知").zivviFont(.body, weight: .semibold)
                    Text("等待工具审批、任务完成或失败时播放提示音；Zivvi 在后台时还会发送系统通知。")
                        .zivviFont(.callout).foregroundStyle(ZivviTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(FlatToggleStyle())
            .accessibilityIdentifier("task-end-notifications")
            if notifications.enabled {
                switch notifications.authorization {
                case .denied:
                    Text("macOS 已关闭 Zivvi 的通知。").zivviFont(.caption).foregroundStyle(.secondary)
                    Button("打开系统通知设置…", action: notifications.openSystemSettings)
                        .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                case .notDetermined:
                    Button("允许通知…", action: notifications.requestAuthorization)
                        .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                case .authorized, .provisional:
                    if notifications.soundSetting == .disabled {
                        Text("macOS 通知已获准，但提示音已关闭。")
                            .zivviFont(.caption).foregroundStyle(.secondary)
                        Button("打开系统通知设置…", action: notifications.openSystemSettings)
                            .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                    } else {
                        Text("macOS 通知已获准。").zivviFont(.caption).foregroundStyle(.secondary)
                    }
                default:
                    EmptyView()
                }
                if notifications.requestFailed {
                    FeedbackBanner(text: String(localized: "无法请求通知权限。请重试。"), warning: true)
                }
            }
        }
        .task { await notifications.refreshAuthorization() }
    }
}
