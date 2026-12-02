import SwiftUI
import AgentRuntimeCore

enum ACPArgumentsParser {
    static func parse(_ input: String) -> [String]? {
        guard !input.utf8.contains(0) else { return nil }
        var result: [String] = []
        var current = ""
        var quote: Character?
        var escaping = false
        var hasArgument = false

        for character in input {
            if escaping {
                current.append(character)
                escaping = false
            } else if character == "\\", quote != "'" {
                escaping = true
                hasArgument = true
            } else if let activeQuote = quote {
                if character == activeQuote { quote = nil } else { current.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
                hasArgument = true
            } else if character.isWhitespace {
                if hasArgument {
                    result.append(current)
                    current = ""
                    hasArgument = false
                }
            } else {
                current.append(character)
                hasArgument = true
            }
        }
        guard !escaping, quote == nil else { return nil }
        if hasArgument { result.append(current) }
        return result
    }

    static func format(_ arguments: [String]) -> String {
        arguments.map { argument in
            if argument.isEmpty || argument.contains(where: { $0.isWhitespace || "\"'\\".contains($0) }) {
                let escaped = argument.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                return "\"\(escaped)\""
            }
            return argument
        }.joined(separator: " ")
    }
}

struct ACPAgentDraft {
    var name = ""
    var executable = ""
    var arguments = ""
    var usesSuggestedArguments = true
    var toolSearchPaths: [String] = []
    var registryAgent: ACPRegistryAgent?

    init() {}

    init(agent: ACPRegistryAgent, defaults: ACPRegistryAgent.LaunchDefaults) {
        registryAgent = agent
        name = agent.name
        executable = defaults.executable
        arguments = ACPArgumentsParser.format(defaults.arguments)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var checkInput: ACPInstallCheckInput {
        ACPInstallCheckInput(
            executable: executable.trimmingCharacters(in: .whitespacesAndNewlines),
            arguments: arguments,
            toolSearchPaths: toolSearchPaths
        )
    }

    var usesRegistryLauncher: Bool {
        registryAgent != nil && ACPExecutableLookup.isRegistryLauncher(checkInput.executable)
    }

    var canSubmit: Bool {
        !trimmedName.isEmpty && !checkInput.executable.isEmpty && !usesRegistryLauncher
            && ACPArgumentsParser.parse(arguments) != nil
    }

    func profile(existingAgents: [RuntimeAgentProfile], reservedIDs: Set<String> = []) -> RuntimeAgentProfile? {
        guard canSubmit, let arguments = ACPArgumentsParser.parse(arguments) else { return nil }
        if registryAgent?.isAntigravity == true {
            let hasDefault = existingAgents.contains { $0.id == RuntimeAgentProfile.antigravityRuntimeID }
                || reservedIDs.contains(RuntimeAgentProfile.antigravityRuntimeID)
            return RuntimeAgentProfile(
                id: hasDefault ? "acp:antigravity-\(UUID().uuidString.prefix(8).lowercased())" : RuntimeAgentProfile.antigravityRuntimeID,
                name: trimmedName,
                preset: .antigravity,
                executablePath: checkInput.executable,
                arguments: arguments,
                toolSearchPaths: toolSearchPaths,
                registryID: registryAgent?.id
            )
        }
        return .customACP(
            name: trimmedName,
            executablePath: checkInput.executable,
            arguments: arguments,
            toolSearchPaths: toolSearchPaths,
            registryID: registryAgent?.id
        )
    }
}

struct ACPInstallCheckInput: Equatable, Sendable {
    let executable: String
    let arguments: String
    let toolSearchPaths: [String]

    func installedPath(using lookup: ACPExecutableLookup = ACPExecutableLookup()) -> String? {
        lookup.installed(executable, toolDirectories: toolSearchPaths)?.path
    }
}

struct AddACPAgentSheet: View {
    let settings: AppSettings
    let existingAgents: [RuntimeAgentProfile]
    let missingBindings: [MissingAgentBinding]
    let onSelect: (String) -> Void
    let onCancel: () -> Void

    struct MissingAgentBinding: Identifiable {
        let id: String
        let sessionTitle: String
    }

    private enum Source: CaseIterable, Sendable { case registry, manual }

    private struct DiscoveryRequest: Equatable, Sendable {
        let source: Source
        let entryID: String?
        let executable: String
        let tools: [String]
        let retry: Int
    }

    private struct DiscoveryResult: Sendable {
        let candidates: [ACPRegistryAgent.LaunchDefaults]
        var missingInterpreter: String?
    }

    @State private var source: Source = .registry
    @State private var registry: ACPAgentRegistry?
    @State private var registryLoading = true
    @State private var registryFailed = false
    @State private var registryRetry = 0
    @State private var query = ""
    @State private var selectedEntryID: String?
    @State private var directoryDrafts: [String: ACPAgentDraft] = [:]
    @State private var manualDraft = ACPAgentDraft()
    @State private var newInstance = false
    @State private var restoreAgentID: String?
    @State private var showsAdvanced = false
    @State private var discoveryRetry = 0
    @State private var discoveryResult: (request: DiscoveryRequest, result: DiscoveryResult)?
    @State private var verificationTask: Task<Void, Never>?
    @State private var cancelling = false
    @State private var verification: RuntimeAgentProfile?
    @State private var confirmationProfile: RuntimeAgentProfile?
    @State private var failedVerification: (profile: RuntimeAgentProfile, verification: ACPNewAgentVerification)?
    private var verificationFailure: RuntimeConnectionCheckResult? { failedVerification?.verification.result }
    @State private var saving = false
    @State private var saveFailed = false

    private var entry: ACPRegistryAgent? { registry?.agents.first { $0.id == selectedEntryID } }
    private var draft: ACPAgentDraft {
        if source == .manual { return manualDraft }
        return entry.flatMap { directoryDrafts[$0.id] } ?? ACPAgentDraft()
    }
    private var draftBinding: Binding<ACPAgentDraft> {
        let id = selectedEntryID
        if source == .manual { return $manualDraft }
        return Binding(get: { id.flatMap { directoryDrafts[$0] } ?? ACPAgentDraft() },
                       set: { if let id { directoryDrafts[id] = $0 } })
    }
    private var existing: RuntimeAgentProfile? {
        guard source == .registry, let entry else { return nil }
        return existingAgents.first { ACPRegistryLogos.registryID(for: $0) == entry.id }
    }
    private var discoveryRequest: DiscoveryRequest {
        DiscoveryRequest(source: source, entryID: source == .registry ? selectedEntryID : nil,
                         executable: draft.checkInput.executable, tools: draft.toolSearchPaths, retry: discoveryRetry)
    }
    private var candidates: [ACPRegistryAgent.LaunchDefaults]? {
        guard discoveryResult?.request == discoveryRequest else { return nil }
        return discoveryResult?.result.candidates
    }
    private var resolvedDraft: ACPAgentDraft {
        guard let candidates, candidates.count == 1, let match = candidates.first else { return draft }
        var resolved = draft
        resolved.executable = match.executable
        if source == .registry, draft.usesSuggestedArguments {
            resolved.arguments = ACPArgumentsParser.format(match.arguments)
        }
        return resolved
    }
    private var proposedProfile: RuntimeAgentProfile? {
        guard candidates?.count == 1, discoveryResult?.result.missingInterpreter == nil,
              existing == nil || newInstance,
              var profile = resolvedDraft.profile(existingAgents: existingAgents, reservedIDs: Set(missingBindings.map(\.id))),
              !existingAgents.contains(where: {
                  $0.executablePath == profile.executablePath && $0.arguments == profile.arguments
                      && $0.toolSearchPaths == profile.toolSearchPaths
              }) else { return nil }
        if let restoreAgentID { profile.id = restoreAgentID }
        return profile
    }

    @State private var authenticating: ACPNewAgentVerification?
    @State private var inspectsAvailability = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let authenticating {
                ScrollView {
                    ACPAuthenticationView(settings: settings, agentID: authenticating.profile.id,
                                          agentName: authenticating.profile.name, newAgent: authenticating) {
                        self.authenticating = nil
                        verify(authenticating.profile, approvedIdentity: authenticating.executableIdentity)
                    } onCancel: {
                        self.authenticating = nil
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                addContent
            }
        }
        .frame(width: 720, height: 520)
        .interactiveDismissDisabled(verification != nil || authenticating != nil)
        .accessibilityIdentifier("add-acp-agent-sheet")
        .onChange(of: source) { failedVerification = nil; saveFailed = false; restoreAgentID = nil }
        .onChange(of: restoreAgentID) { failedVerification = nil }
        .onChange(of: draft.checkInput) { failedVerification = nil }
        .onChange(of: draft.usesSuggestedArguments) { failedVerification = nil }
        .onChange(of: draft.name) { failedVerification = nil }
        .task(id: registryRetry) { await loadRegistry() }
        .task(id: discoveryRequest) { await discover(discoveryRequest, entry: entry) }
        .sheet(item: $confirmationProfile) { profile in
            ACPLaunchConfirmation(profile: profile) { inspectAvailability in
                confirmationProfile = nil
                inspectsAvailability = inspectAvailability
                verify(profile)
            } cancel: {
                confirmationProfile = nil
            }
            .presentationBackground(ZivviTheme.pageBackground)
        }
        .onDisappear { verificationTask?.cancel() }
    }

    private var addContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                Text("添加智能体").zivviFont(.title2, weight: .semibold).accessibilityAddTraits(.isHeader)
                FlatSegmentedControl(title: "添加方式", values: Source.allCases, selection: $source) {
                    Text($0 == .registry ? "从目录添加" : "手动添加")
                }
                .accessibilityIdentifier("add-acp-source")
            }
            .padding(20)
            .disabled(verification != nil)

            ZivviDivider()
            Group {
                if source == .registry { directory }
                else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                            ACPAgentDraftForm(draft: $manualDraft, settings: settings, showsAdvanced: $showsAdvanced)
                            discoveryStatus
                            restoreBindingPicker
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(verification != nil)

            ZivviDivider()
            footer.padding(.horizontal, 20).padding(.vertical, 12)
        }
    }

    private func verify(_ profile: RuntimeAgentProfile, approvedIdentity: RuntimeACPExecutableApproval? = nil) {
        guard verificationTask == nil else { return }
        verification = profile
        failedVerification = nil
        saveFailed = false
        verificationTask = Task {
            defer {
                verificationTask = nil
                verification = nil
                cancelling = false
            }
            let checked = await settings.verifyNewACPAgent(
                profile, approvedIdentity: approvedIdentity, inspectAvailability: inspectsAvailability
            )
            guard !Task.isCancelled else {
                if checked.result.cleanupUnconfirmed { failedVerification = (profile, checked) }
                return
            }
            if checked.result.isReady {
                await commit(profile, verification: checked)
            } else {
                failedVerification = (profile, checked)
            }
        }
    }

    private func commit(_ profile: RuntimeAgentProfile, verification: ACPNewAgentVerification) async {
        saving = true
        let added = await settings.commitNewACPAgent(profile, verification: verification)
        saving = false
        if added { onSelect(profile.id) }
        else { saveFailed = true }
    }

    private func savePendingAuthentication() {
        guard !saving, let failure = failedVerification, var profile = proposedProfile else { return }
        profile.id = failure.profile.id
        guard profile == failure.profile else { return }
        profile.onboardingStatus = .loginRequired
        verification = profile
        saving = true
        verificationTask = Task {
            await commit(profile, verification: failure.verification)
            verificationTask = nil
            verification = nil
        }
    }

    private var directory: some View {
        let entries = registry?.matching(query) ?? []
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("按名称或 ID 搜索智能体", text: $query)
                    .flatInputSurface()
                    .accessibilityIdentifier("search-acp-registry")
                if registryLoading {
                    FlatProgressView("正在加载智能体目录…").controlSize(.small)
                } else if registryFailed {
                    Text(registry == nil ? "无法加载目录，可重试或手动添加。" : "目录刷新失败，显示上次加载的内容。")
                        .settingsDetailLines()
                    Button("重试") { registryRetry += 1 }
                        .accessibilityIdentifier("retry-acp-registry")
                }
                if let registry, entries.isEmpty {
                    Text(registry.agents.isEmpty ? "目录暂无智能体。" : "没有匹配的智能体。").settingsDetailLines()
                }
                List(entries, selection: $selectedEntryID) { agent in
                    HStack(spacing: 8) {
                        ACPAgentLogo(name: agent.name, registryID: agent.id, side: 22).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: agent.name).lineLimit(1).help(agent.name)
                            if existingAgents.contains(where: { ACPRegistryLogos.registryID(for: $0) == agent.id }) {
                                Text("已添加").settingsDetailLines()
                            }
                        }
                    }
                    .tag(agent.id)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("registry-agent-\(agent.id)")
                }
                .listStyle(.plain).scrollContentBackground(.hidden)
                .onChange(of: selectedEntryID) { _, id in
                    failedVerification = nil
                    restoreAgentID = nil
                    newInstance = false
                    showsAdvanced = false
                    guard let id, let entry, directoryDrafts[id] == nil else { return }
                    directoryDrafts[id] = ACPAgentDraft(agent: entry, defaults: .init(executable: "", arguments: []))
                }
            }
            .padding(16)
            .frame(width: 280)
            ZivviDivider(axis: .vertical)
            ScrollView {
                VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                    if let entry {
                        HStack {
                            ACPAgentLogo(name: entry.name, registryID: entry.id, side: 28).accessibilityHidden(true)
                            Text(verbatim: entry.name).zivviFont(.headline).accessibilityAddTraits(.isHeader)
                                .help(entry.description)
                        }
                        discoveryStatus
                        if let url = entry.documentationURL { Link("官网与安装指引", destination: url) }
                        if existing != nil, !newInstance {
                            Button("新增其他配置") { newInstance = true }
                        } else {
                            ACPAgentDraftForm(draft: draftBinding, settings: settings, showsAdvanced: $showsAdvanced,
                                              suggestedExecutable: candidates?.count == 1 ? candidates?.first?.executable : nil,
                                              suggestedArguments: candidates?.count == 1 ? candidates?.first?.arguments : nil)
                            restoreBindingPicker
                        }
                    } else {
                        Text("从目录选择智能体。").settingsDetailLines()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
        }
    }

    @ViewBuilder private var discoveryStatus: some View {
        if source == .registry && entry?.isUnsupported() == true {
            Text("目录未提供适用于当前平台的启动配置。").settingsDetailLines()
        } else if draft.usesRegistryLauncher {
            Text("目录配置需要智能体自身的可执行文件。通用启动器可在手动添加中明确配置。").settingsDetailLines()
        } else if source == .manual && draft.checkInput.executable.isEmpty {
            EmptyView()
        } else if let candidates {
            if let missing = discoveryResult?.result.missingInterpreter {
                Text("缺少运行环境：\(missing)。安装后请重新检测，或添加工具搜索目录。").settingsDetailLines()
            }
            switch candidates.count {
            case 0:
                Text("未找到本地可执行文件。已安装时可选择文件。").settingsDetailLines()
                if source == .registry, existing == nil || newInstance {
                    Button("定位可执行文件…") {
                        if let path = settings.chooseACPExecutable(currentPath: draft.executable) {
                            draftBinding.wrappedValue.executable = path
                            showsAdvanced = true
                        }
                    }
                }
            case 1:
                Text("已检测到本机程序")
                    .settingsDetailLines()
                    .accessibilityIdentifier("acp-installation-found")
                if discoveryResult?.result.missingInterpreter == nil,
                   resolvedDraft.canSubmit, existing == nil || newInstance, proposedProfile == nil {
                    Text("该启动配置已经添加。请更改可执行文件、参数或工具目录。").settingsDetailLines()
                }
            default:
                Menu("选择本地可执行文件") {
                    ForEach(candidates, id: \.executable) { candidate in
                        Button {
                            draftBinding.wrappedValue.executable = candidate.executable
                            if source == .registry, draft.usesSuggestedArguments {
                                draftBinding.wrappedValue.arguments = ACPArgumentsParser.format(candidate.arguments)
                                draftBinding.wrappedValue.usesSuggestedArguments = false
                            }
                        } label: { Text(verbatim: candidate.executable) }
                    }
                }
            }
            Button("重新检测") { discoveryRetry += 1 }.accessibilityIdentifier("check-acp-local-installation")
        } else {
            FlatProgressView("正在检测本机程序…").controlSize(.small)
        }
    }

    @ViewBuilder private var restoreBindingPicker: some View {
        if !missingBindings.isEmpty {
            Picker("关联历史会话", selection: $restoreAgentID) {
                Text("新配置").tag(nil as String?)
                ForEach(missingBindings) { binding in
                    Text("\(binding.sessionTitle) · \(binding.id)").tag(Optional(binding.id))
                }
            }
            if restoreAgentID != nil {
                Text("关联的历史会话将使用此程序恢复。请确认它与原智能体及其会话数据匹配。").settingsDetailLines()
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if saveFailed {
                FeedbackBanner(text: String(localized: "智能体配置未保存，请重试。"), warning: true)
            } else if let result = verificationFailure {
                FeedbackBanner(text: result.detail ?? (result.authRequired
                    ? String(localized: "需要登录智能体。可现在登录，也可以稍后再登录。")
                    : String(localized: "智能体未通过连接验证。")), warning: true)
            }
            HStack {
                if source == .registry { Text("ACP Registry").settingsDetailLines() }
                Spacer()
                if verification != nil {
                    FlatProgressView(saving ? "正在保存…" : cancelling ? "正在结束验证…" : "正在验证…").controlSize(.small)
                }
                Button(verification == nil ? "取消" : "取消验证", role: .cancel) {
                    if verification == nil { onCancel() }
                    else { cancelling = true; verificationTask?.cancel() }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(saving || cancelling)
                .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                if let existing, !newInstance {
                    Button("查看已添加的智能体") { onSelect(existing.id) }
                        .buttonStyle(FlatControlButtonStyle(treatment: .prominent))
                } else {
                    if let failure = failedVerification, let result = verificationFailure,
                       result.authRequired, !result.cleanupUnconfirmed, failure.verification.executableIdentity != nil {
                        Button("稍后登录", action: savePendingAuthentication)
                            .disabled(proposedProfile == nil || verification != nil)
                        Button("登录…") { authenticating = failure.verification }
                            .buttonStyle(FlatControlButtonStyle(treatment: .prominent))
                            .disabled(proposedProfile == nil || verification != nil)
                    } else {
                        Button("添加智能体") { confirmationProfile = proposedProfile }
                            .buttonStyle(FlatControlButtonStyle(treatment: .prominent))
                            .disabled(proposedProfile == nil || verification != nil)
                            .accessibilityIdentifier("confirm-add-acp-agent")
                    }
                }
            }
        }
    }

    private func loadRegistry() async {
        registryLoading = true
        registryFailed = false
        do {
            let loaded = try await ACPAgentRegistry.load()
            guard !Task.isCancelled else { return }
            registry = loaded
            discoveryRetry += 1
            if let selectedEntryID, !loaded.agents.contains(where: { $0.id == selectedEntryID }) {
                self.selectedEntryID = nil
            }
        } catch {
            guard !Task.isCancelled else { return }
            registryFailed = true
        }
        registryLoading = false
    }

    private func discover(_ request: DiscoveryRequest, entry: ACPRegistryAgent?) async {
        guard request.source == .manual || entry != nil else { return }
        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        let result = await Task.detached {
            let lookup = ACPExecutableLookup()
            let options: [ACPRegistryAgent.LaunchDefaults]
            if !request.tools.allSatisfy(AppSettings.isValidACPToolSearchPath) {
                options = []
            } else if request.source == .registry, let entry,
                      entry.isUnsupported() || ACPExecutableLookup.isRegistryLauncher(request.executable) {
                options = []
            } else if request.source == .registry, let entry, request.executable.isEmpty {
                options = entry.installedConfigurations(lookup: lookup, toolDirectories: request.tools)
            } else {
                let arguments = request.source == .registry ? entry?.launchDefaults(lookup: lookup, toolDirectories: request.tools).arguments ?? [] : []
                options = lookup.installedPaths(request.executable, toolDirectories: request.tools, matching: {
                    request.source == .manual || !ACPExecutableLookup.isRegistryLauncher($0.resolvingSymlinksInPath().path)
                }).map { ACPRegistryAgent.LaunchDefaults(executable: $0.path, arguments: arguments) }
            }
            let missing = options.count == 1 ? options.first.flatMap {
                lookup.missingInterpreter(for: URL(fileURLWithPath: $0.executable), toolDirectories: request.tools)
            } : nil
            return DiscoveryResult(candidates: options, missingInterpreter: missing)
        }.value
        guard !Task.isCancelled, discoveryRequest == request else { return }
        discoveryResult = (request, result)

    }
}

private struct ACPLaunchConfirmation: View {
    let profile: RuntimeAgentProfile
    let confirm: (Bool) -> Void
    @State private var inspectAvailability = false
    let cancel: () -> Void
    @FocusState private var cancelFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            Text("确认启动智能体").zivviFont(.title3, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            Text("Zivvi 将启动此程序验证 ACP 握手。请确认来源和参数。").settingsDetailLines()
            ScrollView {
                VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                    if let registryID = profile.registryID {
                        LabeledContent("来源") { Text(verbatim: "ACP Registry · \(registryID)") }
                    } else {
                        LabeledContent("来源") { Text("手动配置") }
                    }
                    Text("可执行文件").zivviFont(.callout, weight: .semibold)
                    Text(verbatim: profile.executablePath).textSelection(.enabled)
                    Text("启动参数").zivviFont(.callout, weight: .semibold)
                    if profile.arguments.isEmpty { Text("无") }
                    else { Text(verbatim: ACPArgumentsParser.format(profile.arguments)).textSelection(.enabled) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            Toggle("同时检查是否需要登录", isOn: $inspectAvailability)
                .toggleStyle(FlatToggleStyle())
            if inspectAvailability {
                Text("检查仅适用于支持关闭会话的智能体。Zivvi 会打开并关闭一个检查会话，不发送消息。智能体可能保留会话记录。")
                    .settingsDetailLines()
            }
            ZivviDivider()
            HStack {
                Spacer()
                Button("取消", role: .cancel, action: cancel)
                    .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                    .focused($cancelFocused)
                    .keyboardShortcut(.cancelAction)
                Button("启动并验证") { confirm(inspectAvailability) }
                    .buttonStyle(FlatControlButtonStyle(treatment: .prominent))
            }
        }
        .padding(20)
        .frame(width: 540, height: 390)
        .defaultFocus($cancelFocused, true)
        .flatPanelContent()
    }
}

struct ACPExecutablePickerButton: View {
    let settings: AppSettings
    @Binding var path: String

    var body: some View {
        Button("选择文件…") {
            if let chosen = settings.chooseACPExecutable(currentPath: path) { path = chosen }
        }
        .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
    }
}

private struct ACPAgentDraftForm: View {
    @Binding var draft: ACPAgentDraft
    let settings: AppSettings
    @Binding var showsAdvanced: Bool
    var suggestedExecutable: String?
    var suggestedArguments: [String]?
    @State private var hasInvalidToolPath = false

    private var argumentsBinding: Binding<String> {
        Binding {
            if draft.usesSuggestedArguments, let suggestedArguments {
                return ACPArgumentsParser.format(suggestedArguments)
            }
            return draft.arguments
        } set: {
            draft.arguments = $0
            draft.usesSuggestedArguments = false
        }
    }

    private var executable: Binding<String> {
        Binding(get: { draft.executable.isEmpty ? suggestedExecutable ?? "" : draft.executable },
                set: { draft.executable = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            Text("名称").zivviFont(.body, weight: .medium).accessibilityHidden(true)
            TextField("智能体名称", text: $draft.name)
                .flatInputSurface()
                .accessibilityIdentifier("add-acp-name")
            Text("可执行文件").zivviFont(.body, weight: .medium).accessibilityHidden(true)
            HStack(spacing: 8) {
                TextField("命令名称或完整路径", text: executable)
                    .flatInputSurface()
                    .accessibilityIdentifier("add-acp-executable")
                ACPExecutablePickerButton(settings: settings, path: executable)
            }
            Text("启动参数（可选）").zivviFont(.body, weight: .medium).accessibilityHidden(true)
            TextField("例如 acp", text: argumentsBinding)
                .flatInputSurface()
                .accessibilityLabel("启动参数（可选）")
                .accessibilityIdentifier("add-acp-arguments")
            if ACPArgumentsParser.parse(draft.arguments) == nil {
                Text("请闭合参数引号，并检查末尾的转义符。").foregroundStyle(ZivviTheme.warningText)
            }
            DisclosureGroup("高级配置", isExpanded: $showsAdvanced) { toolDirectories }
                .disclosureGroupStyle(FlatDisclosureStyle())
        }
    }

    private var toolDirectories: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            HStack {
                Text("工具搜索目录（可选）").zivviFont(.callout, weight: .medium)
                Spacer()
                Button("添加目录…", action: addToolDirectories)
                    .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
            }
            ForEach(draft.toolSearchPaths, id: \.self) { path in
                HStack(spacing: 8) {
                    Text(verbatim: path)
                        .zivviFont(.caption, design: .monospaced)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button {
                        draft.toolSearchPaths.removeAll { $0 == path }
                    } label: {
                        Label("移除 \(path)", systemImage: "minus.circle").labelStyle(.iconOnly)
                            .zivviFont(.caption)
                    }
                    .buttonStyle(FlatControlButtonStyle())
                }
            }
            if hasInvalidToolPath {
                FeedbackBanner(text: String(localized: "工具目录必须是绝对路径，且不能包含冒号。"), warning: true)
            }
        }
    }

    private func addToolDirectories() {
        let paths = settings.pickACPToolDirectories()
        guard !paths.isEmpty else { return }
        let valid = paths.filter(AppSettings.isValidACPToolSearchPath)
        hasInvalidToolPath = valid.count != paths.count
        var seen = Set(draft.toolSearchPaths)
        draft.toolSearchPaths += valid.filter { seen.insert($0).inserted }
    }
}
