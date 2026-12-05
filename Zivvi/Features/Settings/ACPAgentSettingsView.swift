import AppKit
import SwiftUI
import AgentRuntimeCore
import OrchestrationCore

private enum ACPConfigurationField: Hashable {
    case executable, arguments, tools, environment
}

enum ACPAgentSettingsTab: CaseIterable {
    case connection, models, configuration

    var title: LocalizedStringKey {
        switch self {
        case .connection: "连接"
        case .models: "模型"
        case .configuration: "配置"
        }
    }
}

enum ACPAgentAvailability: Equatable {
    case disabled, checking, authenticating, connecting, unchecked, unconfirmed, usable, loginRequired, connectionFailed, invalidConfiguration

    init(enabled: Bool, checking: Bool, authenticating: Bool, check: RuntimeConnectionCheckResult?,
         live: ACPPoolStatus?, requiresLogin: Bool, hasUsableEvidence: Bool) {
        if !enabled { self = .disabled }
        else if authenticating { self = .authenticating }
        else if checking { self = .checking }
        else if check?.cleanupUnconfirmed == true { self = .connectionFailed }
        else if let check, Self.hasConfigurationError(check) { self = .invalidConfiguration }
        else if case .failed = live { self = .connectionFailed }
        else if case .needsLogin = live { self = .loginRequired }
        else if requiresLogin || check?.authRequired == true { self = .loginRequired }
        else if let check, !check.isReady { self = .connectionFailed }
        else if live == .starting || live == .reconnecting { self = .connecting }
        else if hasUsableEvidence { self = .usable }
        else if check?.isReady == true || live?.hasHandshake == true { self = .unconfirmed }
        else { self = .unchecked }
    }

    private static func hasConfigurationError(_ check: RuntimeConnectionCheckResult) -> Bool {
        if case .unsupported = check.protocolVersion { return true }
        switch check.dependencyFailure {
        case .executable, .tools, .environment: return true
        case nil, .supervisor: return false
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .disabled: "已停用"
        case .checking: "正在检查连接…"
        case .authenticating: "正在处理认证…"
        case .connecting: "正在连接…"
        case .unchecked: "未检查"
        case .unconfirmed: "可用性未确认"
        case .usable: "可使用"
        case .loginRequired: "需要登录"
        case .connectionFailed: "连接失败"
        case .invalidConfiguration: "配置有误"
        }
    }

    var symbol: String {
        switch self {
        case .disabled: "pause"
        case .usable: "checkmark.circle"
        case .loginRequired: "exclamationmark.triangle"
        case .connectionFailed, .invalidConfiguration: "exclamationmark.circle"
        default: "minus.circle"
        }
    }

    var color: Color {
        switch self {
        case .usable: ZivviTheme.runningText
        case .loginRequired: ZivviTheme.warningText
        case .connectionFailed, .invalidConfiguration: ZivviTheme.errorText
        default: ZivviTheme.secondaryText
        }
    }

    var attention: Self? {
        switch self {
        case .disabled, .loginRequired, .connectionFailed, .invalidConfiguration: self
        default: nil
        }
    }
}

private extension ACPPoolStatus {
    var hasHandshake: Bool {
        switch self {
        case .ready, .dedicated: true
        default: false
        }
    }
}

extension AppSettings {
    func agentAvailability(for agent: RuntimeAgentProfile) -> ACPAgentAvailability {
        let revision = acpConfigurationRevision(for: agent.id)
        let directory = acpModelDirectory(for: agent.id)
        let observed = acpObservedUse(for: agent.id)
        let observedUse = observed?.canUse
        var check = acpCheckIsOutdated(agent.id) ? nil : acpCheckResult(for: agent.id)
        if let observed, observed.canUse, let checkedAt = acpCheckFinishedAt(for: agent.id), observed.observedAt > checkedAt,
           check?.cleanupUnconfirmed != true {
            check = nil
        }
        return ACPAgentAvailability(
            enabled: agent.enabled,
            checking: isCheckingACP(agent.id),
            authenticating: acpAuthenticationInProgress(for: agent.id),
            check: check,
            live: acpPoolStatuses[agent.id],
            requiresLogin: observedUse == false || (observedUse == nil && (agent.onboardingStatus == .loginRequired || directory.needsAuthentication(for: revision))),
            hasUsableEvidence: observedUse == true || (observedUse == nil
                && (check?.sessionUseVerified == true || directory.loadStatus(for: revision) == .ready))
        )
    }
}

@MainActor @Observable final class ACPAgentSettingsPresentation {
    var environmentDraft = ACPEnvironmentDraft()
    var tab: ACPAgentSettingsTab = .connection
    var showsTools = false
    var showsPermissions = false
    var showsEnvironment = false
    var showsDiagnostics = false
    var hasLoadedLaunchDraft = false
    var argumentsDraft = ""
    var executableDraft = ""
    let modelDirectory: ModelDirectoryState

    init(modelDirectory: ModelDirectoryState = ModelDirectoryState()) {
        self.modelDirectory = modelDirectory
    }
}

struct ACPAgentSettingsTabs: View {
    @Bindable var presentation: ACPAgentSettingsPresentation

    var body: some View {
        FlatSegmentedControl(title: "智能体设置", values: ACPAgentSettingsTab.allCases, selection: $presentation.tab) {
            Text($0.title)
        }
        .accessibilityIdentifier("acp-agent-tabs")
    }
}

struct ACPAgentSettingsView: View {
    let workspace: WorkspaceController
    @Bindable var settings: AppSettings
    let agentID: String
    @Bindable var presentation: ACPAgentSettingsPresentation
    let connectionRequest: ProviderConnectionRequest?
    let scroll: ScrollViewProxy
    let consumeConnection: (ProviderConnectionRequest) -> Bool
    let onRemoved: () -> Void

    @State private var authenticationMode: ACPAuthenticationMode?
    @State private var resumeModels = 0
    @State private var revealsValues = false
    @State private var hasInvalidToolPath = false
    @State private var showsRemoveConfirmation = false
    @State private var removalError: String?
    @State private var repairTarget: ACPConfigurationField?
    @FocusState private var focusedField: ACPConfigurationField?
    @AccessibilityFocusState private var accessibleField: ACPConfigurationField?

    private var agent: RuntimeAgentProfile? {
        settings.acpAgents.first { $0.id == agentID }
    }

    private var modelProbeNeedsAuthentication: Bool {
        presentation.modelDirectory.needsAuthentication(for: settings.acpConfigurationRevision(for: agentID))
    }

    private var showsKnownAuthenticationIssue: Bool {
        if case .needsLogin = settings.acpPoolStatuses[agentID] { return true }
        return modelProbeNeedsAuthentication
    }

    private var editingDisabled: Bool {
        workspace.isShuttingDown || workspace.hasPendingExecutionControls || settings.isWritingACPSettings(for: agentID)
    }

    private var hasUnsavedLaunch: Bool {
        guard let agent else { return false }
        return presentation.executableDraft != agent.executablePath || ACPArgumentsParser.parse(presentation.argumentsDraft) != agent.arguments
    }

    private var hasUnsavedEnvironment: Bool {
        guard let rows = presentation.environmentDraft.rows else { return false }
        let saved = settings.environment(for: agentID)
        return ACPEnvironmentRow.values(from: rows) != saved
    }

    var body: some View {
        if let agent {
            VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
                switch presentation.tab {
                case .connection:
                    connection(agent)
                case .models:
                    if agent.enabled {
                        ACPRuntimeModelSettingsView(
                            workspace: workspace, settings: settings, runtimeID: agent.id,
                            directory: presentation.modelDirectory, scroll: scroll,
                            authenticate: editingDisabled ? nil : { authenticationMode = .login },
                            resumeAfterLogin: resumeModels
                        )
                        .id(agent.id)
                    } else {
                        Text("启用智能体后可以读取模型。").settingsDetailLines()
                    }
                case .configuration:
                    advancedSettings(agent)
                        .task(id: repairTarget) {
                            guard let target = repairTarget else { return }
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            scroll.scrollTo(target, anchor: .top)
                            focusedField = target
                            accessibleField = target
                            repairTarget = nil
                        }
                }
            }
            .onChange(of: connectionRequest, initial: true) { _, request in
                if request?.runtimeID == agent.id { presentation.tab = .connection }
            }
            .onChange(of: agentID, initial: true) {
                guard !presentation.hasLoadedLaunchDraft else { return }
                presentation.hasLoadedLaunchDraft = true
                presentation.executableDraft = agent.executablePath
                presentation.argumentsDraft = ACPArgumentsParser.format(agent.arguments)
            }
            .sheet(item: $authenticationMode) { mode in
                ACPAuthenticationView(settings: settings, agentID: agent.id, agentName: agent.name, mode: mode) {
                    authenticationMode = nil
                    if mode == .login, presentation.tab == .models { resumeModels += 1 }
                    else { settings.checkACPConnection(for: agent) }
                } onCancel: {
                    authenticationMode = nil
                }
                .padding(22)
                .frame(width: 520)
                .flatPanelContent()
            }
            .sheet(isPresented: $showsRemoveConfirmation) {
                FlatConfirmation(
                    request: ConfirmationRequest(
                        title: "移除「\(agent.name)」？",
                        message: "将移除运行配置和环境变量。历史仍可查看。关联的运行时会在当前任务结束后释放，无法恢复的会话须另行确认。",
                        confirmTitle: "移除",
                        destructive: true,
                        cancelTitle: "取消",
                        defaultsToCancel: true
                    ) {
                        showsRemoveConfirmation = false
                        Task {
                            if await settings.removeACPAgent(id: agent.id) { onRemoved() }
                            else { removalError = String(localized: "无法移除 Agent。请重试。") }
                        }
                    },
                    cancel: { showsRemoveConfirmation = false }
                )
                .presentationBackground(ZivviTheme.pageBackground)
            }
            .accessibilityIdentifier("acp-agent-settings-\(agent.id)")
        }
    }

    private func connection(_ agent: RuntimeAgentProfile) -> some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
            HStack(spacing: 10) {
                CodingAgentIcon(runtimeID: agent.id, displayName: agent.name, agents: [agent], side: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: ZivviSpacing.dialogLabelGap) {
                    Text(verbatim: agent.name).zivviFont(.title3, weight: .semibold)
                        .lineLimit(2).help(agent.name).accessibilityAddTraits(.isHeader)
                    if let version = settings.acpAgentVersion(for: agent.id) {
                        Text("版本 \(version)").settingsDetailLines().textSelection(.enabled)
                    } else {
                        Text("版本未知").settingsDetailLines()
                    }
                }
                Spacer(minLength: 8)
                agentMenu(agent)
            }

            SettingsDivider()
            ProviderConnectionGroup(runtimeID: agent.id, request: connectionRequest, scroll: scroll,
                                    consume: consumeConnection, title: "连接状态") { heading in
                ACPConnectionCheckView(heading: heading, settings: settings, agent: agent,
                                       hasUnsavedEnvironment: hasUnsavedEnvironment,
                                       showConfiguration: revealConfiguration,
                                       authenticate: { authenticationMode = .login },
                                       enable: { update(agent) { $0.enabled = true } },
                                       editingDisabled: editingDisabled)
                    .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
            }
            SettingsDivider()
            SettingsControlRow {
                Text("默认智能体")
            } control: {
                if settings.defaultRuntimeID == agent.id {
                    Text("当前默认").settingsDetailLines()
                } else {
                    Button("设为默认") {
                        settings.defaultRuntimeID = agent.id
                        workspace.setPreferences(settings.preferences)
                    }
                    .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                    .disabled(editingDisabled || !agent.eligibleAsDefault || showsKnownAuthenticationIssue)
                    .help("用于新会话")
                }
            }
            .accessibilityIdentifier("acp-agent-default")

            SettingsDivider()
            DisclosureGroup("能力与诊断", isExpanded: $presentation.showsDiagnostics) {
                diagnostics(agent)
                    .padding(.top, ZivviSpacing.dialogItemGap)
            }
            .disclosureGroupStyle(FlatDisclosureStyle())
            if let removalError { FeedbackBanner(text: removalError, warning: true) }
        }
    }

    private func agentMenu(_ agent: RuntimeAgentProfile) -> some View {
        let actions = settings.acpAuthenticationActions(for: agent.id)
        return FlatMenu(width: 200) {
            IconButtonLabel(systemName: "ellipsis")
        } content: { select in
            let check = FlatMenuItem(id: "check", title: Text("重新检查"),
                                     enabled: agent.enabled && !settings.isCheckingACP(agent.id)) {
                select { settings.checkACPConnection(for: agent) }
            }
            let enabled = FlatMenuItem(id: "enabled", title: Text(agent.enabled ? "停用智能体" : "启用智能体")) {
                select { update(agent) { $0.enabled.toggle() } }
            }
            let login = FlatMenuItem(id: "login", title: Text("登录…")) {
                select { authenticationMode = .login }
            }
            let logout = FlatMenuItem(id: "logout", title: Text("登出…")) {
                select { authenticationMode = .logout }
            }
            let remove = FlatMenuItem(id: "remove", title: Text("移除智能体…"), dividerBefore: true) {
                select { removalError = nil; showsRemoveConfirmation = true }
            }
            FlatMenuItems(items: [check, enabled]
                          + (agent.enabled && actions.canLogin ? [login] : [])
                          + (agent.enabled && actions.canLogout ? [logout] : []) + [remove])
        }
        .disabled(editingDisabled)
        .help("智能体操作")
        .accessibilityLabel("智能体操作")
        .accessibilityIdentifier("acp-agent-actions")
    }

    private func diagnostics(_ agent: RuntimeAgentProfile) -> some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            if let live = settings.acpPoolStatuses[agent.id] {
                LabeledContent("共享运行时") { Text(live.label) }
                if case .dedicated(let reason) = live {
                    Text(reason == .missingSessionClose
                         ? "此智能体未声明会话关闭能力。每个会话将启动独立进程。"
                         : "此配置的共享连接出现协议不兼容。新会话将启动独立进程。")
                    .settingsDetailLines()
                }
            }
            if let result = settings.acpCheckResult(for: agent.id), !settings.acpCheckIsOutdated(agent.id) {
                ACPConnectionCheckDetails(result: result, configuredName: agent.name,
                                          configuredExecutable: agent.executablePath,
                                          observedAuthenticationRequired: showsKnownAuthenticationIssue || agent.onboardingStatus == .loginRequired)
            } else {
                Text("完成连接检查后可查看握手和能力信息。").settingsDetailLines()
            }
            let directory = presentation.modelDirectory
            if directory.loadStatus(for: settings.acpConfigurationRevision(for: agent.id)) == .ready {
                Text("探测会话").zivviFont(.headline).accessibilityAddTraits(.isHeader)
                if let modes = directory.sampleModeCount {
                    LabeledContent("会话模式") { Text("\(modes) 个") }
                } else {
                    LabeledContent("会话模式") { Text("未声明") }
                }
                LabeledContent("模型选择") {
                    if directory.modelSelectionDeclared == false { Text("未提供") }
                    else { Text("\(directory.models.count) 个模型") }
                }
            }
        }
    }

    private func revealConfiguration(_ field: ACPConfigurationField) {
        presentation.tab = .configuration
        if field == .environment { presentation.showsEnvironment = true }
        if field == .tools { presentation.showsTools = true }
        repairTarget = field
    }

    private func advancedSettings(_ agent: RuntimeAgentProfile) -> some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
            acpConfigurationRows(agent).disabled(editingDisabled)
            SettingsDivider()
            Toggle(isOn: Binding(get: { settings.planSuggestionsEnabled(for: agent.id) },
                                 set: { settings.setPlanSuggestionsEnabled($0, for: agent.id) })) {
                VStack(alignment: .leading, spacing: ZivviSpacing.dialogLabelGap) {
                    Text("普通会话的方案建议")
                    Text("若智能体拒绝 MCP 配置，请关闭此项后重新发送。")
                        .settingsDetailLines()
                }
            }
            .toggleStyle(FlatToggleStyle())
            .disabled(workspace.isShuttingDown)
            .accessibilityIdentifier("agent-plan-suggestions")
            SettingsDivider()
            DisclosureGroup("工具搜索目录", isExpanded: $presentation.showsTools) {
                toolDirectories(agent).padding(.top, ZivviSpacing.dialogItemGap).disabled(editingDisabled)
            }
            .disclosureGroupStyle(FlatDisclosureStyle())
            DisclosureGroup(isExpanded: $presentation.showsEnvironment) {
                ACPEnvironmentEditor(settings: settings, agentID: agent.id, draft: $presentation.environmentDraft.rows,
                                     revealsValues: $revealsValues, validationError: $presentation.environmentDraft.validationError)
                    .padding(.top, ZivviSpacing.dialogItemGap)
                    .disabled(editingDisabled)
            } label: {
                Text("环境变量").accessibilityFocused($accessibleField, equals: .environment)
            }
            .disclosureGroupStyle(FlatDisclosureStyle())
            .focused($focusedField, equals: .environment)
            .id(ACPConfigurationField.environment)

            DisclosureGroup("客户端权限", isExpanded: $presentation.showsPermissions) {
                VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                    clientPermissionToggle("读取项目文件", agent: agent, permission: .readFiles)
                    clientPermissionToggle("写入项目文件", agent: agent, permission: .writeFiles)
                    clientPermissionToggle("运行终端命令", agent: agent, permission: .terminals)
                    Text("这些权限只约束 Zivvi 提供的能力。智能体仍可按当前 macOS 用户权限访问系统。终端命令也以当前用户权限运行，工作目录只决定启动位置。")
                        .settingsDetailLines()
                }
                .padding(.top, ZivviSpacing.dialogItemGap)
                .disabled(!agent.enabled || editingDisabled)
            }
            .disclosureGroupStyle(FlatDisclosureStyle())
        }
    }

    private func acpConfigurationRows(_ agent: RuntimeAgentProfile) -> some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            SettingsControlRow {
                Text("名称").accessibilityHidden(true)
            } control: {
                TextField("名称", text: Binding(
                    get: { agent.name },
                    set: { newValue in
                        update(agent) { $0.name = newValue }
                    }
                ))
                .flatInputSurface()
                .frame(maxWidth: 480)
                .accessibilityIdentifier("acp-agent-name")
            }

            SettingsDivider()

            SettingsControlRow {
                Text("可执行文件").accessibilityHidden(true)
            } control: {
                HStack(spacing: 8) {
                    TextField("可执行文件路径", text: $presentation.executableDraft)
                    .flatInputSurface()
                    .focused($focusedField, equals: .executable)
                    .accessibilityFocused($accessibleField, equals: .executable)
                    .accessibilityIdentifier("acp-agent-executable")
                    ACPExecutablePickerButton(settings: settings, path: $presentation.executableDraft)
                }
                .frame(maxWidth: 480)
            }
            .id(ACPConfigurationField.executable)

            SettingsDivider()

            SettingsControlRow {
                Text("启动参数").accessibilityHidden(true)
            } control: {
                TextField("例如 acp", text: $presentation.argumentsDraft)
                    .flatInputSurface()
                    .frame(maxWidth: 480)
                    .focused($focusedField, equals: .arguments)
                    .accessibilityFocused($accessibleField, equals: .arguments)
                    .accessibilityIdentifier("acp-agent-arguments")
            }
            .id(ACPConfigurationField.arguments)
            if ACPArgumentsParser.parse(presentation.argumentsDraft) == nil {
                Text("请闭合参数引号，并检查末尾的转义符。").foregroundStyle(ZivviTheme.warningText)
            }
            if hasUnsavedLaunch {
                Button(agent.enabled ? "保存并连接" : "保存运行配置") {
                    let executable = presentation.executableDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !executable.isEmpty, !executable.utf8.contains(0),
                          let arguments = ACPArgumentsParser.parse(presentation.argumentsDraft) else { return }
                    update(agent) {
                        $0.executablePath = executable
                        $0.arguments = arguments
                    }
                    presentation.executableDraft = executable
                    presentation.argumentsDraft = ACPArgumentsParser.format(arguments)
                }
                .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                .disabled(presentation.executableDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || presentation.executableDraft.utf8.contains(0) || ACPArgumentsParser.parse(presentation.argumentsDraft) == nil)
            }

        }
    }

    private func toolDirectories(_ agent: RuntimeAgentProfile) -> some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            HStack {
                Spacer()
                Button("添加工具目录…") { addToolDirectories(to: agent) }
                    .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                    .fixedSize(horizontal: true, vertical: false)
                    .focused($focusedField, equals: .tools)
                    .accessibilityFocused($accessibleField, equals: .tools)
                    .accessibilityIdentifier("add-acp-tool-directory")
            }
            .id(ACPConfigurationField.tools)
            ForEach(agent.toolSearchPaths, id: \.self) { path in
                HStack(spacing: 8) {
                    Text(verbatim: path)
                        .zivviFont(.callout, design: .monospaced)
                        .lineLimit(1).truncationMode(.middle).help(path)
                    Button {
                        update(agent) { $0.toolSearchPaths.removeAll { $0 == path } }
                    } label: {
                        Label("移除 \(path)", systemImage: "minus.circle").labelStyle(.iconOnly)
                            .zivviFont(.caption)
                    }
                    .buttonStyle(FlatControlButtonStyle())
                    .help("移除 \(path)")
                }
            }
            if hasInvalidToolPath {
                FeedbackBanner(text: String(localized: "工具目录必须是绝对路径，且不能包含冒号。"), warning: true)
            }

        }
    }

    private func clientPermissionToggle(_ title: LocalizedStringKey, agent: RuntimeAgentProfile,
                                        permission: RuntimeACPClientPermissions) -> some View {
        Toggle(title, isOn: Binding(
            get: { agent.clientPermissions.contains(permission) },
            set: { enabled in
                update(agent) { profile in
                    if enabled { profile.clientPermissions.insert(permission) }
                    else { profile.clientPermissions.remove(permission) }
                }
            }
        ))
        .toggleStyle(FlatToggleStyle())
    }

    private func update(_ agent: RuntimeAgentProfile, mutate: (inout RuntimeAgentProfile) -> Void) {
        var copy = agent
        mutate(&copy)
        settings.updateACPAgent(copy)
        workspace.setPreferences(settings.preferences)
    }

    private func addToolDirectories(to agent: RuntimeAgentProfile) {
        let paths = settings.pickACPToolDirectories()
        guard !paths.isEmpty else { return }
        let valid = paths.filter(AppSettings.isValidACPToolSearchPath)
        hasInvalidToolPath = valid.count != paths.count
        var seen = Set(agent.toolSearchPaths)
        let appended = valid.filter { seen.insert($0).inserted }
        guard !appended.isEmpty else { return }
        update(agent) { $0.toolSearchPaths += appended }
    }
}

private struct ACPConnectionCheckView: View {
    let heading: ProviderSettingsHeading
    let settings: AppSettings
    let agent: RuntimeAgentProfile
    let hasUnsavedEnvironment: Bool
    let showConfiguration: (ACPConfigurationField) -> Void
    let authenticate: () -> Void
    let enable: () -> Void
    let editingDisabled: Bool

    private var result: RuntimeConnectionCheckResult? {
        settings.acpCheckIsOutdated(agent.id) ? nil : settings.acpCheckResult(for: agent.id)
    }

    var body: some View {
        let state = settings.agentAvailability(for: agent)
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            SettingsControlRow {
                heading
            } control: {
                HStack(spacing: 8) {
                    switch state {
                    case .checking, .authenticating, .connecting: FlatProgressView(state.title)
                    default:
                        LightningIconView(systemName: state.symbol, size: 11, tint: state.color)
                        Text(state.title)
                    }
                    action(for: state)
                }
                .zivviFont(.callout)
                .foregroundStyle(state.color)
            }
            if let finishedAt = settings.acpCheckFinishedAt(for: agent.id), result != nil {
                LabeledContent("上次检查") { Text(finishedAt, format: .dateTime.month().day().hour().minute()) }
                    .zivviFont(.callout).foregroundStyle(ZivviTheme.secondaryText)
            }
            if state == .unconfirmed {
                Text("连接正常").settingsDetailLines()
            }
            if state == .connectionFailed {
                if case .failed(let detail) = settings.acpPoolStatuses[agent.id] {
                    Text(verbatim: detail).settingsDetailLines().textSelection(.enabled)
                } else if let detail = result?.detail {
                    Text(verbatim: detail).settingsDetailLines().textSelection(.enabled)
                }
            }
            if state == .invalidConfiguration, let detail = result?.detail {
                Text(verbatim: detail).settingsDetailLines().textSelection(.enabled)
            }
            if state == .loginRequired, agent.isAntigravityPreset {
                Text("认证复用本机 Antigravity CLI 登录态；如需重新登录，请在终端执行 agy acp --login。")
                    .settingsDetailLines()
            }
            if hasUnsavedEnvironment {
                Text("环境变量有未保存的编辑。自检使用已保存的值。").settingsDetailLines()
            }
        }
        .accessibilityIdentifier("acp-connection-check")
        .task(id: settings.acpConfigurationRevision(for: agent.id)) {
            await settings.refreshACPExecutableResolution(for: agent.id)
        }
    }

    @ViewBuilder private func action(for state: ACPAgentAvailability) -> some View {
        switch state {
        case .disabled:
            Button("启用智能体", action: enable).disabled(editingDisabled)
        case .checking:
            Button("取消检查") { settings.cancelACPCheck(agent.id) }
        case .unchecked:
            Button("检查连接") { settings.checkACPConnection(for: agent) }
                .disabled(editingDisabled)
                .accessibilityIdentifier("check-acp-connection-\(agent.id)")
        case .loginRequired:
            Button("登录…", action: authenticate).disabled(editingDisabled)
        case .connectionFailed:
            Button("重试连接") {
                Task {
                    await settings.retryACPConnection(agent.id)
                    settings.checkACPConnection(for: agent)
                }
            }
            .disabled(editingDisabled)
        case .invalidConfiguration:
            Button("修改配置") {
                let field: ACPConfigurationField = switch result?.dependencyFailure {
                case .tools: .tools
                case .environment: .environment
                default: .executable
                }
                showConfiguration(field)
            }
            .disabled(editingDisabled)
        default:
            EmptyView()
        }
    }
}

private struct ACPConnectionCheckDetails: View {
    let result: RuntimeConnectionCheckResult
    let configuredName: String
    let configuredExecutable: String
    let observedAuthenticationRequired: Bool

    private var authenticationRequired: Bool { result.authRequired || observedAuthenticationRequired }

    var body: some View {
        ZivviDivider()
        ACPCheckRow(title: "启动检查", status: dependencyStatus, tone: result.dependencyFailure == nil ? .passed : .warning) {
            if !result.executablePath.isEmpty,
               result.executablePath != (configuredExecutable.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath {
                Text("实际执行路径：\(result.executablePath)")
                    .zivviFont(.caption, design: .monospaced)
                    .foregroundStyle(ZivviTheme.secondaryText)
                    .textSelection(.enabled)
            }
        }
        ZivviDivider()
        ACPCheckRow(title: "ACP 协议握手", status: protocolStatus, tone: protocolTone) {
            if let name = result.agentName, !name.isEmpty, name != configuredName {
                Text("运行端名称：\(name)").settingsDetailLines().textSelection(.enabled)
            }
        }
        if case .compatible = result.protocolVersion {
            ZivviDivider()
            ACPCheckRow(title: "协商能力", status: capabilitiesStatus, tone: .passed) {
                let summary = result.capabilitiesSummary
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("会话恢复") { capability(summary.sessionRestoreDeclaration) }
                    LabeledContent("图片附件") { capability(summary.imagePromptDeclaration) }
                }
            }
        }
        ZivviDivider()
        ACPCheckRow(title: "认证状态", status: authenticationRequired ? "需要认证" : "未确认",
                    tone: authenticationRequired ? .warning : .neutral) {
            if result.authRequired {
                if let hint = result.authHint, !hint.isEmpty {
                    Text(verbatim: hint)
                        .zivviFont(.caption)
                        .foregroundStyle(ZivviTheme.secondaryText)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        if result.cleanupUnconfirmed {
            Text("探测进程清理未确认。")
                .zivviFont(.caption)
                .foregroundStyle(ZivviTheme.warningText)
        }
        Button("复制诊断信息", action: copyDiagnostics)
            .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
    }

    private func capability(_ value: Bool?) -> Text {
        switch value {
        case .some(true): Text("支持")
        case .some(false): Text("不支持")
        case nil: Text("未声明")
        }
    }

    private func copyDiagnostics() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        var summary = result
        summary.authRequired = authenticationRequired
        pasteboard.setString(summary.managementDiagnosticSummary, forType: .string)
    }

    private var dependencyStatus: LocalizedStringResource {
        switch result.dependencyFailure {
        case nil: "可执行"
        case .executable: "可执行文件无效或不可执行。"
        case .tools: "工具搜索目录无效。"
        case .environment: "无法读取或装配环境变量。"
        case .supervisor: "无法启动进程监督器。"
        }
    }

    private var protocolStatus: LocalizedStringResource {
        switch result.protocolVersion {
        case .notChecked: "未检查"
        case .compatible(let version): "ACP v\(version) · 兼容"
        case .unsupported(let version?): "ACP v\(version) · 需要 ACP v1"
        case .unsupported(nil): "协议版本不兼容（需要 ACP v1）"
        case .timedOut: "协议握手超时。"
        case .failed: "协议握手失败。"
        }
    }

    private var protocolTone: ACPCheckTone {
        switch result.protocolVersion {
        case .notChecked: .neutral
        case .compatible: .passed
        default: .warning
        }
    }

    private var capabilitiesStatus: LocalizedStringResource {
        "初始化声明"
    }
}

private enum ACPCheckTone: Equatable {
    case neutral, passed, warning

    var icon: String {
        switch self {
        case .neutral: "minus.circle"
        case .passed: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle"
        }
    }

    var color: Color {
        switch self {
        case .neutral: ZivviTheme.secondaryText
        case .passed: ZivviTheme.runningText
        case .warning: ZivviTheme.warningText
        }
    }
}

private struct ACPCheckRow<Content: View>: View {
    let title: LocalizedStringResource
    let status: LocalizedStringResource
    let tone: ACPCheckTone
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            LightningIconView(systemName: tone.icon, size: 15)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).zivviFont(.body, weight: .semibold)
                    Spacer(minLength: 8)
                    Text(status).foregroundStyle(tone.color)
                }
                content()
            }
        }
    }
}

struct ACPEnvironmentDraft {
    var rows: [ACPEnvironmentRow]? {
        didSet { if rows != oldValue { validationError = nil } }
    }
    var validationError: String?
}

struct ACPEnvironmentRow: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var value: String

    static func values(from rows: [Self]) -> [String: String]? {
        var values: [String: String] = [:]
        for row in rows {
            guard let key = AppSettings.acpEnvironmentKey(row.name),
                  values[key] == nil, !row.value.utf8.contains(0) else { return nil }
            values[key] = row.value
        }
        return values
    }
}

private struct ACPEnvironmentEditor: View {
    let settings: AppSettings
    let agentID: String
    @Binding var draft: [ACPEnvironmentRow]?
    @Binding var revealsValues: Bool
    @Binding var validationError: String?
    @Environment(\.settingsCompactRows) private var compactRows

    private var savedValues: [String: String] { settings.environment(for: agentID) }
    private var envError: String? { settings.environmentSaveErrors[agentID] }

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            if let rows = Binding($draft) {
                let fields = compactRows ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                    : AnyLayout(HStackLayout(spacing: 8))
                ForEach(rows) { row in
                    HStack(spacing: 8) {
                        fields {
                            TextField("变量名", text: row.name)
                                .autocorrectionDisabled()
                                .flatInputSurface()
                            Group {
                                if revealsValues {
                                    TextField("变量值", text: row.value).autocorrectionDisabled()
                                } else {
                                    SecureField("变量值", text: row.value)
                                }
                            }
                            .flatInputSurface()
                        }
                        Button {
                            draft?.removeAll { $0.id == row.wrappedValue.id }
                        } label: {
                            LightningIconView(.minusCircle, size: 14)
                        }
                        .buttonStyle(FlatControlButtonStyle())
                        .accessibilityLabel("移除变量")
                        .help("移除变量")
                    }
                    .zivviFont(.callout, design: .monospaced)
                }
                HStack {
                    Button("添加变量") { draft?.append(.init(name: "", value: "")) }
                        .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                    if !rows.wrappedValue.isEmpty {
                        Button {
                            revealsValues.toggle()
                        } label: {
                            Text(revealsValues ? "遮蔽变量值" : "显示变量值")
                        }
                        .buttonStyle(FlatControlButtonStyle(isSelected: revealsValues))
                    }
                    Spacer()
                    Button("保存环境变量", action: save)
                        .buttonStyle(FlatControlButtonStyle(treatment: .prominent))
                        .disabled(parsedValues() == savedValues)
                }
            }
            Text("普通变量保存在本地设置中，下次启动子进程时生效。从旧版升级后，请重新录入需要的变量。请在 Agent 中配置凭据。")
                .zivviFont(.caption)
                .foregroundStyle(ZivviTheme.secondaryText)
            if let error = validationError ?? envError {
                FeedbackBanner(text: error, warning: true)
            }
        }
        .task(id: agentID) { loadDraft() }
    }

    private func loadDraft() {
        if draft == nil {
            draft = savedValues.keys.sorted().map { key in
                ACPEnvironmentRow(name: key, value: savedValues[key] ?? "")
            }
        }
    }

    private func parsedValues() -> [String: String]? {
        ACPEnvironmentRow.values(from: draft ?? [])
    }

    private func save() {
        guard let values = parsedValues() else {
            validationError = String(localized: "请检查变量名。名称必须有效且唯一，PATH 由应用管理。")
            return
        }
        validationError = nil
        Task { _ = await settings.saveEnvironment(values, for: agentID) }
    }
}
