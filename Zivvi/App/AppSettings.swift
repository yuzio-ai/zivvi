import AppKit
import SwiftUI
import Observation
import AgentRuntimeCore
import ACPRuntimeAdapter
import OrchestrationCore
import WorkspacePersistence

enum InterfaceLanguage: String, CaseIterable {
    case system
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    static let preference = "interface-language"

    static func saved(in defaults: UserDefaults) -> Self {
        defaults.string(forKey: preference).flatMap(Self.init(rawValue:)) ?? .system
    }

    func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.preference)
        if self == .system {
            defaults.removeObject(forKey: "AppleLanguages")
        } else {
            defaults.set([rawValue], forKey: "AppleLanguages")
        }
    }
}

enum ComposerSendShortcut: String, CaseIterable {
    case commandReturn, returnKey

    static let preference = "composer-send-shortcut"

    static func saved(in defaults: UserDefaults) -> Self {
        defaults.string(forKey: preference).flatMap(Self.init(rawValue:)) ?? .commandReturn
    }

    func save(to defaults: UserDefaults) { defaults.set(rawValue, forKey: Self.preference) }

    var title: LocalizedStringResource {
        switch self {
        case .commandReturn: "⌘↩ 发送"
        case .returnKey: "↩ 发送"
        }
    }

    var sendHelp: LocalizedStringResource {
        switch self {
        case .commandReturn: "发送（⌘↩）"
        case .returnKey: "发送（↩ 或 ⌘↩）"
        }
    }

    var keyHint: LocalizedStringResource {
        switch self {
        case .commandReturn: "按 ↩ 或 ⇧↩ 换行，按 ⌘↩ 发送。"
        case .returnKey: "按 ⇧↩ 换行，按 ↩ 或 ⌘↩ 发送。"
        }
    }
}

struct ACPNewAgentVerification: Sendable {
    let profile: RuntimeAgentProfile
    let result: RuntimeConnectionCheckResult
    let executableIdentity: RuntimeACPExecutableApproval?
}

@MainActor @Observable final class AppSettings {
    nonisolated static func isValidACPToolSearchPath(_ path: String) -> Bool {
        ACPConfiguration.isValidToolSearchPath(path)
    }

    nonisolated static func acpEnvironmentKey(_ raw: String) -> String? {
        ACPConfiguration.environmentKey(raw)
    }

    private static let antigravityQuotaPreference = "show-antigravity-quota"
    private static let disabledPlanSuggestionsKey = "agents-without-plan-suggestions"
    private var agentsWithoutPlanSuggestions: Set<String>
    private let defaults: UserDefaults
    let notifications: TurnNotifications
    var showsAntigravityQuota: Bool {
        didSet { defaults.set(showsAntigravityQuota, forKey: Self.antigravityQuotaPreference) }
    }
    var composerSendShortcut: ComposerSendShortcut {
        didSet { composerSendShortcut.save(to: defaults) }
    }
    var interfaceLanguage: InterfaceLanguage {
        didSet { interfaceLanguage.save(to: defaults) }
    }
    var interfaceFontSize: InterfaceFontSize {
        didSet { interfaceFontSize.save(to: defaults) }
    }
    var fileOpen: FileOpenConfiguration {
        didSet { fileOpen.save(to: defaults) }
    }
    private let detectedProxy: String
    private let launchProxyOverride: String?
    private let initialWorkspace: URL?
    @ObservationIgnored private let probeACPHandshake: @Sendable (ACPConfiguration) async
        -> (result: RuntimeConnectionCheckResult, cleanup: ACPProbeCleanupPending?)
    private weak var workspace: WorkspaceController?
    @ObservationIgnored var isWorkbenchForegroundActive: @MainActor () -> Bool = { false }
    private let acpClientPermissions = ACPClientPermissionStore()
    private let acpPool = ACPConnectionPool()
    @ObservationIgnored private var acpReceiptRoot: URL?
    @ObservationIgnored private var acpPoolSequence = 0
    @ObservationIgnored private var acpPoolObserver: Task<Void, Never>?
    @ObservationIgnored private var acpRetirementObserver: Task<Void, Never>?
    private var liveACPAgentVersions: [String: (status: ACPPoolStatus, version: String)] = [:]
    private var liveACPAuthentication: [String: (status: ACPPoolStatus, value: RuntimeAgentAuthentication)] = [:]
    var acpPoolStatuses: [String: ACPPoolStatus] { workspace?.agentConnectionStatuses ?? [:] }
    private let loginTerminal = ACPLoginTerminal()
    @ObservationIgnored private var authenticationControl: ACPAgentConnection?
    @ObservationIgnored private var authenticationCloses: [ObjectIdentifier: Task<Void, Error>] = [:]
    @ObservationIgnored private var historyControls: [ObjectIdentifier: ACPAgentConnection] = [:]
    @ObservationIgnored private var openingAuthenticationControl = false
    @ObservationIgnored private var authenticationShuttingDown = false
    let taskTools = TaskToolGrants()
    let guidance: GuidanceJournal
    let semanticGuidance: SemanticGuidance
    var acpAgents: [RuntimeAgentProfile] = [] {
        didSet {
            acpClientPermissions.update(acpAgents)
            reconcileACPAgentChanges(from: oldValue)
            let current = Dictionary(uniqueKeysWithValues: acpAgents.map { ($0.id, $0) })
            let changed = oldValue.filter { previous in
                guard let agent = current[previous.id] else { return true }
                return previous.executablePath != agent.executablePath || previous.arguments != agent.arguments ||
                    previous.toolSearchPaths != agent.toolSearchPaths ||
                    previous.clientPermissions != agent.clientPermissions
            }
            scheduleACPConnectionSync(retiring: Set(changed.map(\.id)))
        }
    }
    var defaultRuntimeID: String?
    private enum ACPSettingsOperation: Equatable {
        case configuration, modelPreferences, authentication, onboardingCompletion
    }
    private var acpSettingsOperations: [String: ACPSettingsOperation] = [:]
    @ObservationIgnored private var acpModelDirectories: [String: ModelDirectoryState] = [:]
    private enum ACPProbeScope: Hashable {
        case adding, configuration(String)
    }
    @ObservationIgnored private var acpProbeCleanups: [ACPProbeScope: [UUID: ACPProbeCleanupPending]] = [:]
    @ObservationIgnored private var acpProbeStops: [UUID: @MainActor () async -> Void] = [:]
    @ObservationIgnored private var acpTerminalCleanups: [String: RuntimeTerminalCleanupPending] = [:]
    private(set) var environmentSaveErrors: [String: String] = [:]
    private var acpLatestModelOptions: [String: RuntimeConfigurationOptions] = [:]
    private var acpLatestReasoningOptions: [String: (modelID: String, options: RuntimeConfigurationOptions)] = [:]
    private var acpUseEvidence: [String: (revision: Int, canUse: Bool, observedAt: Date)] = [:]

    @MainActor private final class ACPEvidenceTicket {
        var revision: Int
        init(_ revision: Int) { self.revision = revision }
    }
    private var acpConfigurationRevisionCounter = 0
    private var acpConfigurationRevisions: [String: Int] = [:]
    private var checkedACPRevisions: [String: Int] = [:]
    @ObservationIgnored private var observedACPExecutables: [String: RuntimeACPExecutableApproval] = [:]
    private struct ACPCheckRequest {
        let id: UUID
        let task: Task<Void, Never>
    }
    private var acpCheckTasks: [String: ACPCheckRequest] = [:]
    private(set) var acpCheckResults: [String: RuntimeConnectionCheckResult] = [:]
    private(set) var acpCheckFinishedAt: [String: Date] = [:]
    let diagnosticAppearance: ColorScheme?
    let diagnosticWindowWidth: CGFloat?
    let fake: Bool
    let pastedImagesDirectory: URL
    let stateURL: URL
    let launchDirectory: URL
    let launchDirectoryRestored: Bool
    init(
        composerSendShortcut: ComposerSendShortcut? = nil,
        defaults: UserDefaults = .standard,
        arguments: [String] = CommandLine.arguments,
        applicationSupport: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
        probeACPHandshake: @escaping @Sendable (ACPConfiguration) async
            -> (result: RuntimeConnectionCheckResult, cleanup: ACPProbeCleanupPending?) = ACPRuntime.verifyHandshakeRecordingCleanup
    ) {
        self.probeACPHandshake = probeACPHandshake
        self.defaults = defaults
        agentsWithoutPlanSuggestions = Set(defaults.stringArray(forKey: Self.disabledPlanSuggestionsKey) ?? [])
        self.composerSendShortcut = composerSendShortcut ?? .saved(in: defaults)
        notifications = TurnNotifications(defaults: defaults)
        showsAntigravityQuota = defaults.bool(forKey: Self.antigravityQuotaPreference)
        launchDirectoryRestored = RelaunchWorkingDirectory.restore()
        launchDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let diagnostic = Bundle.main.url(forResource: "DiagnosticsConfiguration", withExtension: "json").flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String:String].self, from: $0) } ?? [:]
        func option(_ name: String) -> String? {
            guard let i = arguments.firstIndex(of: name), arguments.indices.contains(i + 1) else { return diagnostic[name] }
            return arguments[i + 1]
        }
        diagnosticAppearance = diagnostic["--appearance"].flatMap { $0 == "dark" ? .dark : $0 == "light" ? .light : nil }
        diagnosticWindowWidth = diagnostic["--window-width"].flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? CGFloat($0) : nil }
        interfaceLanguage = InterfaceLanguage.saved(in: defaults)
        interfaceFontSize = InterfaceFontSize.saved(in: defaults)
        fileOpen = .saved(in: defaults)
        detectedProxy = ACPConfiguration.detectedProxy()
        launchProxyOverride = option("--proxy")
        fake = arguments.contains("--fake") || diagnostic["--fake"] == "true"
        initialWorkspace = option("--workspace").map { URL(fileURLWithPath: $0) }
        let stateDirectory = option("--state-dir").map { URL(fileURLWithPath: $0).standardizedFileURL }
        stateURL = Self.workspaceStoreURL(stateDirectory: stateDirectory, applicationSupport: applicationSupport)
        let journal = GuidanceJournal(url: stateURL.appendingPathExtension("guidance"))
        guidance = journal
        semanticGuidance = SemanticGuidance(journal: journal)
        pastedImagesDirectory = Self.defaultPastedImagesDirectory(stateDirectory: stateDirectory,
                                                                 applicationSupport: applicationSupport)
    }

    nonisolated static func workspaceStoreURL(stateDirectory: URL?, applicationSupport: URL) -> URL {
        let directory = stateDirectory ?? workspaceSupportDirectory(in: applicationSupport)
        return directory.appendingPathComponent("Workspace-v2", isDirectory: true)
            .appendingPathComponent("workspace.store", isDirectory: false)
    }

    private nonisolated static func workspaceSupportDirectory(in applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent("Zivvi", isDirectory: true)
    }

    nonisolated static func defaultPastedImagesDirectory(
        stateDirectory: URL?,
        applicationSupport: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    ) -> URL {
        (stateDirectory ?? workspaceSupportDirectory(in: applicationSupport))
            .appendingPathComponent("Pasted Images", isDirectory: true)
    }
    func chooseACPExecutable(currentPath: String = "") -> String? {
        let panel = NSOpenPanel()
        panel.title = String(localized: "选择 ACP Agent 可执行文件")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        let trimmed = currentPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") {
                panel.directoryURL = URL(fileURLWithPath: expanded).deletingLastPathComponent()
            }
        }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
    func pickACPToolDirectories() -> [String] {
        let panel = NSOpenPanel()
        panel.title = String(localized: "选择工具搜索目录")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        return panel.runModal() == .OK ? panel.urls.map(\.standardizedFileURL.path) : []
    }
    func bootstrap(with lock: WorkspaceLaunchLock, store providedStore: (any WorkspaceStore)? = nil) async throws -> WorkspaceController {
        guidance.reload(afterAcquiringWorkspaceLock: true)
        let url = lock.storeURL
        let cleanupRoot = url.appendingPathExtension("handoff-cleanup")
        let store: any WorkspaceStore
        if let providedStore { store = providedStore }
        else { store = try await Task.detached { try SwiftDataWorkspaceStore(url: url) }.value }
        let workspace = WorkspaceController(store: store, validateWorktree: { project, path in
            await GitRepositoryInspector.isUsableWorktree(path, in: project)
        }, inspectWorkHead: { directory in
            await GitRepositoryInspector.headCommit(in: directory)
        }, verifyHandoffCleanup: { id in
            ACPHandoffCleanup(root: cleanupRoot, id: id).isConfirmed
        }, inspectRuntimeModels: { [self] runtimeID, model in
            try await inspectACPModels(for: runtimeID, model: model)
        }, runtimeFactory: { [self] project, reference, launch in
            if fake { return FakeRuntime() }
            guard let agent = acpAgents.first(where: { $0.id == reference.runtimeID && $0.enabled }) else {
                let name = CodingAgentLabel.displayName(for: reference.runtimeID, agents: acpAgents)
                return UnavailableAgentRuntime(detail: String(localized: "无法启动「\(name)」：该 ACP Agent 未配置或已停用。请在「设置 → 智能体」中启用或重新配置。"))
            }
            var config = acpConfiguration(for: agent, workspace: URL(fileURLWithPath: launch.workingDirectory))
            config.expectedSessionID = reference.runtimeSessionID
            if reference.runtimeSessionID != nil, let directories = reference.approvedAdditionalDirectories {
                config.setApprovedAdditionalDirectories(directories)
            }
            config.initialModeID = reference.runtimeModeID
            config.clientPermissions = agent.clientPermissions
            config.permissionStore = acpClientPermissions
            if let id = launch.handoffCleanupID { config.handoffCleanup = .init(root: cleanupRoot, id: id) }
            let evidence = ACPEvidenceTicket(acpConfigurationRevision(for: agent.id))
            let endpoint: ACPWorkToolsEndpoint?
            if launch.isWorkExecution, let domain = store as? any TaskWorkspace {
                semanticGuidance.revoke(reference.id)
                if taskTools.grants[reference.id] != nil {
                    endpoint = taskTools.endpoint(for: reference, domain: domain, directory: launch.workingDirectory)
                }
                else if planSuggestionsEnabled(for: reference.runtimeID), let guided = domain as? any GuidedTaskWorkspace {
                    endpoint = semanticGuidance.endpoint(for: reference, domain: guided)
                } else { endpoint = nil }
            } else { endpoint = nil }
            let runtime = ACPRuntime(
                configuration: config,
                pool: acpPool, workTools: endpoint,
                authenticationTransaction: { [weak self] operation in
                    guard let self else { throw CancellationError() }
                    let currentRevision = self.acpConfigurationRevision(for: agent.id)
                    guard evidence.revision == currentRevision else { throw CancellationError() }
                    try await self.performACPAuthentication(for: agent.id, operation: operation)
                    evidence.revision = self.acpConfigurationRevision(for: agent.id)
                },
                terminalAuthenticator: trackedACPTerminalAuthenticator(for: agent.id, using: loginTerminal.authenticator),
                observeConnectionEvidence: { [weak self] canUse in
                    self?.recordACPEvidence(canUse, for: agent.id, revision: evidence.revision)
                }
            )
            if endpoint != nil {
                taskTools.bind(runtime.instanceID, to: reference.id)
                semanticGuidance.bind(runtime.instanceID, to: reference.id)
            }
            return runtime
        })
        workspace.workOpeningFinished = { [weak self] reference, instance, confirmed in
            self?.taskTools.finish(reference, instance: instance, confirmed: confirmed)
            self?.semanticGuidance.finish(reference, instance: instance, confirmed: confirmed)
        }
        workspace.guidanceTurnBoundary = { [weak self] sessionID, instance, submission, ended in
            self?.semanticGuidance.boundary(sessionID, instance: instance, submission: submission, ended: ended)
        }
        workspace.generateSessionTitle = { [weak self] settings, text in
            await self?.generateTitle(settings, text: text)
        }
        workspace.isForegroundWindowActive = { [weak self] in
            self?.isWorkbenchForegroundActive() ?? false
        }
        self.workspace = workspace
        await workspace.start()
        if workspace.initialized, workspace.storageError == nil {
            try? guidance.prune(sessions: workspace.state.sessions, projects: workspace.state.projects)
            if let domain = workspace.tasks {
                for entry in guidance.entries.values where entry.state == .unknown {
                    try? await guidance.recover(entry, domain: domain)
                }
            }
            let ids = Set(workspace.state.sessions.compactMap(\.handoffCleanupID))
            await Task.detached { ACPHandoffCleanup.pruneConfirmed(in: cleanupRoot, retaining: ids) }.value
        }
        let preferences = workspace.state.preferences
        acpAgents = preferences.acpAgents ?? []
        defaultRuntimeID = preferences.resolvedDefaultRuntimeID
        let initialConfigurations = acpAgents.map { acpConfiguration(for: $0, workspace: url.deletingLastPathComponent()) }
        invalidateChangedExecutableApprovals(initialConfigurations)
        if workspace.initialized, workspace.storageError == nil, !fake {
            acpReceiptRoot = cleanupRoot
            acpPoolObserver?.cancel()
            acpPoolObserver = Task { [weak self, acpPool] in
                for await (id, status) in acpPool.statuses {
                    guard let self else { return }
                    self.workspace?.setAgentConnectionStatus(status, for: id)
                    guard let versionedStatus = Self.versionedConnectionStatus(status),
                          let agent = self.acpAgents.first(where: { $0.id == id && $0.enabled }) else {
                        self.liveACPAgentVersions[id] = nil
                        self.liveACPAuthentication[id] = nil
                        continue
                    }
                    let config = self.acpConfiguration(for: agent, workspace: cleanupRoot)
                    let version = await acpPool.reportedAgentVersion(for: config, status: versionedStatus)
                    let authentication = await acpPool.reportedAuthentication(for: config, status: versionedStatus)
                    guard !Task.isCancelled,
                          let current = self.acpAgents.first(where: { $0.id == id && $0.enabled }),
                          self.acpConfiguration(for: current, workspace: cleanupRoot) == config else { continue }
                    self.liveACPAgentVersions[id] = version.map { (versionedStatus, $0) }
                    self.liveACPAuthentication[id] = authentication.map { (versionedStatus, $0) }
                }
            }
            acpRetirementObserver?.cancel()
            acpRetirementObserver = Task { [weak self, acpPool] in
                for await ids in acpPool.retirements {
                    guard let self else { return }
                    self.workspace?.retireACPExecutions(withRuntimeIDs: ids)
                }
            }
            await syncACPConnections()
        }
        workspace.onLiveTurnFinished = { [weak notifications] sessionID, turn in
            notifications?.post(turn, sessionID: sessionID)
        }
        workspace.onLiveApprovalRequested = { [weak notifications] sessionID, request, controller in
            notifications?.postApproval(request, sessionID: sessionID, from: controller)
        }
        if let initialWorkspace, workspace.initialized { _ = await workspace.addProject(initialWorkspace) }
        return workspace
    }
    func environment(for runtimeID: String) -> [String: String] {
        workspace?.runtimeEnvironment(for: runtimeID) ?? [:]
    }

    private var titleGenerationAgents: [RuntimeAgentProfile] {
        acpAgents.filter { agent in
            agent.eligibleAsDefault && (agent.registryID == "claude-acp"
                || (agent.executablePath as NSString).lastPathComponent == "claude-agent-acp")
        }
    }

    func titleModelCatalogue() async throws -> [SessionTitleModel] {
        var choices: [SessionTitleModel] = []
        var failure: Error?
        for agent in titleGenerationAgents {
            try Task.checkCancellation()
            do {
                let config = acpConfiguration(for: agent, workspace: FileManager.default.temporaryDirectory)
                let models = fake ? FakeRuntime.models : try await ACPRuntime.titleModels(config) ?? []
                choices += models.map { .init(runtimeID: agent.id, model: $0) }
            } catch {
                failure = error
            }
        }
        if choices.isEmpty, let failure { throw failure }
        return choices
    }

    private func generateTitle(_ settings: SessionTitleSettings, text: String) async -> String? {
        guard !fake, settings.mode != .disabled else { return nil }
        let configurations = titleGenerationAgents.map { acpConfiguration(for: $0, workspace: FileManager.default.temporaryDirectory) }
        return await Self.generateTitle(settings, text: text, configurations: configurations) { [weak self] runtimeID in
            self?.workspace?.modelPreferences(forRuntime: runtimeID).defaultModel
        }
    }

    static func generateTitle(_ settings: SessionTitleSettings, text: String, configurations: [ACPConfiguration],
                              defaultModel: (String) -> RuntimeModel?) async -> String? {
        guard settings.mode != .disabled else { return nil }
        for config in configurations {
            if Task.isCancelled { return nil }
            if settings.mode == .specified && settings.model?.runtimeID != config.runtimeID { continue }
            guard FileManager.default.isExecutableFile(atPath: config.executable.path) else { continue }
            let model = settings.mode == .specified ? settings.model?.model : defaultModel(config.runtimeID)
            do {
                switch try await ACPRuntime.generateSessionTitle(config, model: model, rules: settings.rules, text: text) {
                case .unsupported: continue
                case .finished(let title): return title
                }
            } catch {
                // Only readiness errors throw. A selected model's title attempt
                // returns a finished result even if inference fails.
                continue
            }
        }
        return nil
    }

    private func acpConfiguration(for agent: RuntimeAgentProfile, workspace: URL) -> ACPConfiguration {
        var config = ACPConfiguration(
            executable: ACPExecutableLookup().launchURL(for: agent.executablePath, toolDirectories: agent.toolSearchPaths),
            arguments: agent.arguments,
            workspace: workspace,
            runtimeID: agent.id,
            environmentOverrides: environment(for: agent.id),
            proxy: detectedProxy,
            launchProxyOverride: launchProxyOverride,
            toolSearchPaths: agent.toolSearchPaths
        )
        config.executableApproval = agent.executableApproval
        config.clientPermissions = agent.clientPermissions
        config.permissionStore = acpClientPermissions
        return config
    }

    private func scheduleACPConnectionSync(retiring: Set<String> = []) {
        guard acpReceiptRoot != nil else { return }
        workspace?.retireACPExecutions(for: retiring)
        Task { await syncACPConnections() }
    }

    private func syncACPConnections() async {
        guard let receipts = acpReceiptRoot else { return }
        acpPoolSequence += 1
        let directory = receipts.appendingPathComponent("working-directory", isDirectory: true)
        let configurations = acpAgents.map { acpConfiguration(for: $0, workspace: directory) }
        if invalidateChangedExecutableApprovals(configurations) { return }
        let disabled = Set(acpAgents.filter { !$0.enabled }.map(\.id))
        let enabled = configurations.filter { !disabled.contains($0.runtimeID) }
        await acpPool.configure(enabled, receipts: receipts, sequence: acpPoolSequence, disabledAgents: disabled)
    }

    @discardableResult
    private func invalidateChangedExecutableApprovals(_ configurations: [ACPConfiguration]) -> Bool {
        let enabled = Set(acpAgents.filter(\.enabled).map(\.id))
        var changed: [String: String] = [:]
        for config in configurations {
            let identity = RuntimeACPExecutableApproval.capture(config.executable)
            observeACPExecutable(identity, for: config.runtimeID)
            if let expected = config.executableApproval, expected != identity, enabled.contains(config.runtimeID) {
                changed[config.runtimeID] = config.executable.path
            }
        }
        guard !changed.isEmpty else { return false }
        acpAgents = acpAgents.map { profile in
            guard changed[profile.id] != nil else { return profile }
            var disabled = profile
            disabled.enabled = false
            return disabled
        }
        workspace?.setPreferences(preferences)
        for (id, path) in changed { recordACPVerification(executableChangedResult(for: id, path: path)) }
        return true
    }

    func refreshACPExecutableResolution(for agentID: String) async {
        guard let profile = acpAgents.first(where: { $0.id == agentID }) else { return }
        let revision = acpConfigurationRevision(for: agentID)
        let identity = await Task.detached {
            let executable = ACPExecutableLookup().launchURL(for: profile.executablePath, toolDirectories: profile.toolSearchPaths)
            return RuntimeACPExecutableApproval.capture(executable)
        }.value
        guard !Task.isCancelled, revision == acpConfigurationRevision(for: agentID) else { return }
        observeACPExecutable(identity, for: agentID)
    }

    private func observeACPExecutable(_ identity: RuntimeACPExecutableApproval, for agentID: String) {
        if let previous = observedACPExecutables.updateValue(identity, forKey: agentID), previous != identity {
            liveACPAgentVersions.removeValue(forKey: agentID)
            advanceACPConfigurationRevision(for: agentID)
        }
    }

    func retryACPConnection(_ agentID: String) async { await acpPool.retry(agentID) }

    func refreshACPAfterExternalAuthentication(_ agentID: String) async {
        await acpPool.refreshAfterExternalAuthentication(agentID)
    }

    func stopACPConnections(force: Bool = false) async -> Bool {
        for stop in Array(acpProbeStops.values) { await stop() }
        var probesClean = true
        for scope in Array(acpProbeCleanups.keys) {
            do { try await confirmACPProbeCleanup(in: scope) }
            catch { probesClean = false }
        }
        let connectionsClean = await acpPool.shutdown(force: force)
        return connectionsClean && probesClean
    }

    private func runACPProbe<Value: Sendable>(_ operation: @escaping @MainActor () async throws -> Value) async throws -> Value {
        guard !authenticationShuttingDown else { throw CancellationError() }
        try Task.checkCancellation()
        let request = UUID()
        let task = Task { try await operation() }
        acpProbeStops[request] = {
            task.cancel()
            _ = await task.result
        }
        defer { acpProbeStops.removeValue(forKey: request) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func confirmACPProbeCleanup(in scope: ACPProbeScope) async throws {
        for (id, cleanup) in acpProbeCleanups[scope] ?? [:] {
            do {
                try await Task.detached { try cleanup.confirm() }.value
                acpProbeCleanups[scope]?.removeValue(forKey: id)
                if acpProbeCleanups[scope]?.isEmpty == true { acpProbeCleanups.removeValue(forKey: scope) }
            } catch {
                throw cleanup.failure
            }
        }
    }

    private func verifyACPHandshake(_ config: ACPConfiguration, in scope: ACPProbeScope,
                                    inspectAvailability: Bool = false) async -> RuntimeConnectionCheckResult {
        do {
            try await confirmACPProbeCleanup(in: scope)
            return try await runACPProbe {
                let verification = if inspectAvailability {
                    await ACPRuntime.verifyClosableSessionRecordingCleanup(config)
                } else {
                    await self.probeACPHandshake(config)
                }
                if let cleanup = verification.cleanup {
                    self.acpProbeCleanups[scope, default: [:]][UUID()] = cleanup
                }
                return verification.result
            }
        } catch let failure as RuntimeFailure {
            return .init(runtimeID: config.runtimeID, executablePath: config.executable.path,
                         cleanupUnconfirmed: true, detail: failure.detail)
        } catch {
            return .init(runtimeID: config.runtimeID, executablePath: config.executable.path)
        }
    }

    func resumeACPConnections() async {
        await acpPool.resume()
        await syncACPConnections()
    }

    func inspectACPModels(for agentID: String, model: RuntimeModel?) async throws -> RuntimeConfigurationOptions {
        if let failure = acpTerminalCleanupFailure(for: agentID) { throw failure }
        guard !isChangingACPConfiguration(for: agentID) else {
            throw RuntimeFailure(.setup, String(localized: "智能体设置正在更新，请稍后重试。"))
        }
        if fake { return FakeRuntime.options(for: model) }
        guard let agent = acpAgents.first(where: { $0.id == agentID && $0.enabled }) else {
            throw RuntimeFailure(.setup, String(localized: "所选 ACP Agent 未配置或已停用。请在「设置 → 智能体」中检查。"))
        }
        let revision = acpConfigurationRevision(for: agentID)
        let scope = ACPProbeScope.configuration(agentID)
        try await confirmACPProbeCleanup(in: scope)
        try Task.checkCancellation()
        guard acpConfigurationRevision(for: agentID) == revision,
              !isChangingACPConfiguration(for: agentID) else { throw CancellationError() }
        let configuration = acpConfiguration(for: agent, workspace: FileManager.default.temporaryDirectory)
        let identity = RuntimeACPExecutableApproval.capture(configuration.executable)
        observeACPExecutable(identity, for: agentID)
        guard acpConfigurationRevision(for: agentID) == revision else {
            throw RuntimeFailure(.setup, String(localized: "可执行文件在验证期间发生变化，请重新检测。"))
        }
        let options: RuntimeConfigurationOptions
        do {
            options = try await runACPProbe {
                do {
                    return try await ACPRuntime.inspectModels(configuration, model: model)
                } catch let cleanup as ACPProbeCleanupPending {
                    self.acpProbeCleanups[scope, default: [:]][UUID()] = cleanup
                    throw cleanup.failure
                }
            }
        } catch let failure as RuntimeFailure {
            if !Task.isCancelled, failure.kind == .authentication {
                recordACPEvidence(false, for: agentID, revision: revision)
            }
            throw failure
        }
        try Task.checkCancellation()
        guard acpConfigurationRevision(for: agentID) == revision else { throw CancellationError() }
        await refreshACPExecutableResolution(for: agentID)
        guard acpConfigurationRevision(for: agentID) == revision else { throw CancellationError() }
        if let model { acpLatestReasoningOptions[agentID] = (model.identity, options) }
        else { acpLatestModelOptions[agentID] = options }
        recordACPEvidence(true, for: agentID, revision: revision)
        return options
    }

    func cachedACPModelOptions(for agentID: String, model: RuntimeModel? = nil) -> RuntimeConfigurationOptions? {
        if let model {
            guard let cached = acpLatestReasoningOptions[agentID], cached.modelID == model.identity else { return nil }
            return cached.options
        }
        return acpLatestModelOptions[agentID]
    }

    var hasPendingTerminalLogin: Bool { loginTerminal.hasPendingLogin }
    var hasAuthenticationControl: Bool { authenticationControl != nil }
    var hasHistoryControls: Bool { !historyControls.isEmpty }

    func beginAuthenticationShutdown() {
        authenticationShuttingDown = true
        for control in historyControls.values { control.revokePendingWrites() }
        loginTerminal.beginShutdown()
    }

    func resumeAuthentication() {
        authenticationShuttingDown = false
        loginTerminal.resume()
    }

    func stopAndConfirmAuthenticationCleanup() async -> Bool {
        let terminalClean = await loginTerminal.stopAndConfirmCleanup()
        do {
            if let authenticationControl { try await closeAuthenticationControl(authenticationControl) }
            return terminalClean
        } catch {
            return false
        }
    }

    func stopAndConfirmHistoryCleanup() async -> Bool {
        var clean = true
        for control in Array(historyControls.values) {
            do { try await closeACPHistoryControl(control) }
            catch { clean = false }
        }
        return clean
    }

    func openACPControl(agentID: String, directory: URL? = nil) async throws -> any RuntimeAgentControl {
        guard !authenticationShuttingDown else { throw CancellationError() }
        guard let agent = acpAgents.first(where: { $0.id == agentID && $0.enabled }) else {
            throw RuntimeFailure(.setup, String(localized: "所选 ACP Agent 未配置或已停用。请在「设置 → 智能体」中检查。"))
        }
        if let directory {
            let current = ACPAgentConnection(configuration: acpConfiguration(for: agent, workspace: directory),
                terminalAuthenticator: acpReceiptRoot == nil ? nil : trackedACPTerminalAuthenticator(for: agentID, using: loginTerminal.authenticator),
                pool: acpReceiptRoot == nil ? nil : acpPool)
            historyControls[ObjectIdentifier(current)] = current
            do {
                try await current.connect()
                try Task.checkCancellation()
                guard !authenticationShuttingDown else { throw CancellationError() }
                return current
            } catch {
                try await closeACPHistoryControl(current)
                throw error
            }
        }
        return try await openACPAuthenticationControl(
            acpConfiguration(for: agent, workspace: FileManager.default.temporaryDirectory)
        )
    }

    func openNewACPAuthenticationControl(_ verification: ACPNewAgentVerification) async throws -> any RuntimeAgentControl {
        let profile = verification.profile
        guard verification.result.authRequired, !verification.result.cleanupUnconfirmed,
              let identity = verification.executableIdentity,
              !acpAgents.contains(where: { $0.id == profile.id }),
              RuntimeACPExecutableApproval.capture(URL(fileURLWithPath: profile.executablePath)) == identity else {
            throw RuntimeFailure(.setup, String(localized: "执行目标已变更，请重新确认添加。"))
        }
        try await confirmACPProbeCleanup(in: .adding)
        var configuration = acpConfiguration(for: profile, workspace: FileManager.default.temporaryDirectory)
        configuration.executable = URL(fileURLWithPath: profile.executablePath)
        configuration.executableApproval = identity
        configuration.environmentOverrides = [:]
        configuration.clientPermissions = []
        return try await openACPAuthenticationControl(configuration)
    }

    private func openACPAuthenticationControl(_ configuration: ACPConfiguration) async throws -> any RuntimeAgentControl {
        guard !authenticationShuttingDown else { throw CancellationError() }
        guard !openingAuthenticationControl else {
            throw RuntimeFailure(.connection, String(localized: "ACP 登录连接正在打开或关闭，请重试。"))
        }
        openingAuthenticationControl = true
        defer { openingAuthenticationControl = false }
        if let authenticationControl {
            guard !(await authenticationControl.isConnected) else {
                throw RuntimeFailure(.connection, String(localized: "另一项登录操作正在进行，请关闭后重试。"))
            }
            try await closeAuthenticationControl(authenticationControl)
        }
        try Task.checkCancellation()
        guard !authenticationShuttingDown else { throw CancellationError() }
        if loginTerminal.hasUnconfirmedCleanup {
            throw RuntimeFailure(.supervision, String(localized: "ACP 登录终端的进程清理未确认。"))
        }
        let current = ACPAgentConnection(
            configuration: configuration,
            terminalAuthenticator: trackedACPTerminalAuthenticator(for: configuration.runtimeID, using: loginTerminal.authenticator)
        )
        authenticationControl = current
        do {
            try await current.connect()
            try Task.checkCancellation()
            guard !authenticationShuttingDown else { throw CancellationError() }
            return current
        } catch {
            try await closeAuthenticationControl(current)
            throw error
        }
    }

    func withACPHistoryControl(agentID: String, directory: URL, revision: Int,
                               operation: (any RuntimeAgentControl) async throws -> Void) async throws {
        guard acpConfigurationRevision(for: agentID) == revision,
              beginACPSettingsOperation(.configuration, for: agentID) else {
            throw RuntimeFailure(.setup, String(localized: "智能体设置正在更新，请稍后重试。"))
        }
        defer { acpSettingsOperations[agentID] = nil }
        let control = try await openACPControl(agentID: agentID, directory: directory)
        do { try await operation(control) }
        catch { try? await closeACPHistoryControl(control); throw error }
        try await closeACPHistoryControl(control)
    }

    func closeACPHistoryControl(_ control: any RuntimeAgentControl) async throws {
        try await control.close()
        if let control = control as? ACPAgentConnection { historyControls.removeValue(forKey: ObjectIdentifier(control)) }
    }

    func closeACPAuthenticationControl(_ control: any RuntimeAgentControl) async throws {
        guard let control = control as? ACPAgentConnection else { return try await control.close() }
        try await closeAuthenticationControl(control)
    }

    private func closeAuthenticationControl(_ control: ACPAgentConnection) async throws {
        let key = ObjectIdentifier(control)
        if let closing = authenticationCloses[key] { return try await closing.value }
        let closing = Task { try await control.close() }
        authenticationCloses[key] = closing
        defer { authenticationCloses[key] = nil }
        try await closing.value
        if authenticationControl === control { authenticationControl = nil }
    }

    func acpModelDirectory(for agentID: String) -> ModelDirectoryState {
        if let directory = acpModelDirectories[agentID] { return directory }
        let directory = ModelDirectoryState()
        acpModelDirectories[agentID] = directory
        return directory
    }

    func isCheckingACP(_ agentID: String) -> Bool { acpCheckTasks[agentID] != nil }

    func cancelACPCheck(_ agentID: String) {
        acpCheckTasks[agentID]?.task.cancel()
    }

    func verifyNewACPAgent(_ profile: RuntimeAgentProfile,
                           approvedIdentity: RuntimeACPExecutableApproval? = nil,
                           inspectAvailability: Bool = false) async -> ACPNewAgentVerification {
        let configuredAgents = acpAgents
        let executable = URL(fileURLWithPath: profile.executablePath)
        if let failure = acpTerminalCleanupFailure(for: profile.id) {
            return .init(profile: profile, result: .init(runtimeID: profile.id, executablePath: executable.path,
                         cleanupUnconfirmed: true, detail: failure.detail), executableIdentity: nil)
        }
        let identity = await Task.detached {
            let lookup = ACPExecutableLookup()
            let duplicate = configuredAgents.contains { $0.id == profile.id || lookup.matchesLaunch(profile, $0) }
            return duplicate ? nil : RuntimeACPExecutableApproval.capture(executable)
        }.value
        guard let identity else {
            return .init(profile: profile, result: .init(runtimeID: profile.id, executablePath: profile.executablePath,
                                      detail: String(localized: "该启动配置已经添加。请更改可执行文件、参数或工具目录。")),
                         executableIdentity: nil)
        }
        if let approvedIdentity, identity != approvedIdentity {
            return .init(profile: profile, result: executableChangedResult(for: profile.id, path: profile.executablePath),
                         executableIdentity: nil)
        }
        if fake {
            return .init(profile: profile, result: .init(runtimeID: profile.id, executablePath: profile.executablePath,
                                      protocolVersion: .compatible(1)), executableIdentity: identity)
        }
        var configuration = acpConfiguration(for: profile, workspace: FileManager.default.temporaryDirectory)
        configuration.executable = executable
        configuration.executableApproval = identity
        configuration.environmentOverrides = [:]
        let result = await verifyACPHandshake(configuration, in: .adding, inspectAvailability: inspectAvailability)
        if !result.cleanupUnconfirmed, RuntimeACPExecutableApproval.capture(executable) != identity {
            return .init(profile: profile, result: executableChangedResult(for: profile.id, path: profile.executablePath), executableIdentity: nil)
        }
        return .init(profile: profile, result: result, executableIdentity: identity)
    }

    private func executableChangedResult(for id: String, path: String) -> RuntimeConnectionCheckResult {
        .init(runtimeID: id, executablePath: path, dependencyFailure: .executable,
              detail: String(localized: "可执行文件在验证期间发生变化，请重新检测。"))
    }

    private func recordACPVerification(_ result: RuntimeConnectionCheckResult) {
        guard acpAgents.contains(where: { $0.id == result.runtimeID }) else { return }
        checkedACPRevisions[result.runtimeID] = acpConfigurationRevision(for: result.runtimeID)
        acpCheckResults[result.runtimeID] = result
        acpCheckFinishedAt[result.runtimeID] = .now
    }

    func acpConfigurationRevision(for agentID: String) -> Int { acpConfigurationRevisions[agentID] ?? 0 }

    func isWritingACPSettings(for agentID: String) -> Bool { acpSettingsOperations[agentID] != nil }

    func isChangingACPConfiguration(for agentID: String) -> Bool {
        guard let operation = acpSettingsOperations[agentID] else { return false }
        return operation != .modelPreferences
    }

    func beginACPModelPreferencesWrite(for agentID: String) -> Bool {
        guard acpAgents.contains(where: { $0.id == agentID && $0.enabled }) else { return false }
        return beginACPSettingsOperation(.modelPreferences, for: agentID)
    }

    func endACPModelPreferencesWrite(for agentID: String) {
        if acpSettingsOperations[agentID] == .modelPreferences { acpSettingsOperations[agentID] = nil }
    }

    func performACPAuthentication(for agentID: String, loggingOut: Bool = false, expectedRevision: Int? = nil,
                                  operation: () async throws -> Void) async throws {
        guard expectedRevision.map({ $0 == acpConfigurationRevision(for: agentID) }) ?? true else {
            throw RuntimeFailure(.setup, String(localized: "智能体配置已变更，请重新确认。"))
        }
        guard let agent = acpAgents.first(where: { $0.id == agentID && $0.enabled }) else {
            throw RuntimeFailure(.setup, String(localized: "所选 ACP Agent 未配置或已停用。请在「设置 → 智能体」中检查。"))
        }
        let affected = loggingOut ? probableSharedCredentialProfiles(for: agent) : [agent]
        if let failure = acpTerminalCleanupFailure(for: agentID) { throw failure }
        guard affected.allSatisfy({ !isWritingACPSettings(for: $0.id) }),
              beginACPSettingsOperation(.authentication, for: agentID) else {
            throw RuntimeFailure(.setup, String(localized: "智能体设置正在更新，请稍后重试。"))
        }
        for profile in affected {
            acpSettingsOperations[profile.id] = .authentication
            advanceACPConfigurationRevision(for: profile.id)
        }
        defer {
            for profile in affected {
                advanceACPConfigurationRevision(for: profile.id)
                acpSettingsOperations[profile.id] = nil
            }
        }
        try Task.checkCancellation()
        try await operation()
    }

    private func probableSharedCredentialProfiles(for agent: RuntimeAgentProfile) -> [RuntimeAgentProfile] {
        let lookup = ACPExecutableLookup()
        let executable = lookup.launchURL(for: agent.executablePath, toolDirectories: agent.toolSearchPaths).resolvingSymlinksInPath()
        return acpAgents.filter {
            let candidate = lookup.launchURL(for: $0.executablePath, toolDirectories: $0.toolSearchPaths).resolvingSymlinksInPath()
            return $0.id == agent.id || (agent.registryID != nil && agent.registryID == $0.registryID)
                || (candidate == executable && $0.arguments == agent.arguments)
        }
    }

    func acpObservedUse(for agentID: String) -> (canUse: Bool, observedAt: Date)? {
        guard let evidence = acpUseEvidence[agentID], evidence.revision == acpConfigurationRevision(for: agentID) else { return nil }
        return (evidence.canUse, evidence.observedAt)
    }

    private func recordACPEvidence(_ canUse: Bool, for agentID: String, revision: Int) {
        guard acpConfigurationRevision(for: agentID) == revision,
              acpSettingsOperations[agentID] != .configuration, acpSettingsOperations[agentID] != .authentication else { return }
        acpUseEvidence[agentID] = (revision, canUse, .now)
        if !canUse {
            acpLatestModelOptions[agentID] = nil
            acpLatestReasoningOptions[agentID] = nil
        }
        if canUse, acpAgents.contains(where: { $0.id == agentID && $0.onboardingStatus != nil }) {
            Task { await completeACPOnboardingAfterVerifiedUse(agentID, revision: revision) }
        }
    }

    func completeACPOnboardingAfterVerifiedUse(_ agentID: String, revision: Int) async {
        guard acpConfigurationRevision(for: agentID) == revision,
              let profile = acpAgents.first(where: { $0.id == agentID && $0.onboardingStatus != nil }),
              let workspace, beginACPSettingsOperation(.onboardingCompletion, for: agentID) else { return }
        defer { acpSettingsOperations[agentID] = nil }
        let configuration = acpConfiguration(for: profile, workspace: FileManager.default.temporaryDirectory)
        let executable = profile.executableApproval ?? observedACPExecutables[agentID] ?? .capture(configuration.executable)
        let matchesVerifiedTarget: @MainActor () -> Bool = { [self] in
            let current = ACPExecutableLookup().launchURL(for: profile.executablePath, toolDirectories: profile.toolSearchPaths)
            return acpConfigurationRevision(for: agentID) == revision
                && RuntimeACPExecutableApproval.capture(current) == executable
                && acpAgents.contains(profile)
        }
        let completed = await workspace.completeACPAgentOnboarding(profile, executable: executable, canAdmit: {
            self.acpObservedUse(for: agentID)?.canUse != false && matchesVerifiedTarget()
        }, matchesVerifiedTarget: matchesVerifiedTarget)
        guard completed, let index = acpAgents.firstIndex(of: profile) else { return }
        var updated = profile
        updated.executableApproval = executable
        updated.onboardingStatus = nil
        acpAgents[index] = updated
    }

    func acpAuthenticationTransaction(for agentID: String) -> ACPRuntime.AuthenticationTransaction {
        { [weak self] operation in
            guard let self else { throw CancellationError() }
            try await self.performACPAuthentication(for: agentID, operation: operation)
        }
    }

    func trackedACPTerminalAuthenticator(for agentID: String,
                                         using authenticator: RuntimeTerminalAuthenticator?) -> RuntimeTerminalAuthenticator? {
        guard let authenticator else { return nil }
        return { [weak self] launch in
            do { try await authenticator(launch) }
            catch let pending as RuntimeTerminalCleanupPending {
                self?.acpTerminalCleanups[agentID] = pending
                throw pending
            }
        }
    }

    private func acpTerminalCleanupFailure(for agentID: String) -> RuntimeFailure? {
        guard let pending = acpTerminalCleanups[agentID] else { return nil }
        guard pending.confirm() else { return pending.failure }
        acpTerminalCleanups[agentID] = nil
        return nil
    }

    private func beginACPSettingsOperation(_ operation: ACPSettingsOperation, for agentID: String) -> Bool {
        guard !isWritingACPSettings(for: agentID) else { return false }
        acpSettingsOperations[agentID] = operation
        return true
    }

    func acpCheckIsOutdated(_ agentID: String) -> Bool {
        guard let checked = checkedACPRevisions[agentID] else { return false }
        return checked != acpConfigurationRevision(for: agentID)
    }

    private static func versionedConnectionStatus(_ status: ACPPoolStatus?) -> ACPPoolStatus? {
        switch status {
        case .ready, .dedicated: status
        case .needsLogin(let id): id.map(ACPPoolStatus.ready)
        default: nil
        }
    }

    func acpAuthenticationActions(for agentID: String) -> (canLogin: Bool, canLogout: Bool) {
        if let live = liveACPAuthentication[agentID],
           Self.versionedConnectionStatus(acpPoolStatuses[agentID]) == live.status {
            return (!live.value.methods.isEmpty, live.value.canLogout)
        }
        guard !acpCheckIsOutdated(agentID), let result = acpCheckResult(for: agentID) else { return (false, false) }
        return (result.hasLoginMethods, result.canLogout)
    }

    func acpAuthenticationInProgress(for agentID: String) -> Bool {
        acpSettingsOperations[agentID] == .authentication
    }

    func acpAgentVersion(for agentID: String) -> String? {
        if let live = liveACPAgentVersions[agentID],
           Self.versionedConnectionStatus(acpPoolStatuses[agentID]) == live.status, !live.version.isEmpty {
            return live.version
        }
        guard !acpCheckIsOutdated(agentID), let version = acpCheckResult(for: agentID)?.agentVersion,
              !version.isEmpty else { return nil }
        return version
    }

    func acpCheckResult(for agentID: String) -> RuntimeConnectionCheckResult? { acpCheckResults[agentID] }

    func acpCheckFinishedAt(for agentID: String) -> Date? { acpCheckFinishedAt[agentID] }

    @discardableResult
    func checkACPConnection(for agent: RuntimeAgentProfile,
                            probe: (@Sendable (ACPConfiguration) async -> RuntimeConnectionCheckResult)? = nil
    ) -> Task<Void, Never>? {
        let agentID = agent.id
        guard !isCheckingACP(agentID), !isChangingACPConfiguration(for: agentID) else { return nil }
        let requestedRevision = acpConfigurationRevision(for: agentID)
        let requestID = UUID()
        let task = Task<Void, Never> { [weak self] in
            guard let self, self.acpCheckTasks[agentID]?.id == requestID else { return }
            defer {
                if self.acpCheckTasks[agentID]?.id == requestID { self.acpCheckTasks[agentID] = nil }
            }
            guard !Task.isCancelled, !self.isChangingACPConfiguration(for: agentID),
                  self.acpConfigurationRevision(for: agentID) == requestedRevision,
                  let currentAgent = self.acpAgents.first(where: { $0.id == agentID && $0.enabled }) else { return }
            let configuration = self.acpConfiguration(for: currentAgent, workspace: FileManager.default.temporaryDirectory)
            let identity = RuntimeACPExecutableApproval.capture(configuration.executable)
            if self.observedACPExecutables[agentID] != identity {
                let hadObservation = self.observedACPExecutables.updateValue(identity, forKey: agentID) != nil
                if hadObservation { self.advanceACPConfigurationRevision(for: agentID, cancelCheck: false) }
            }
            let revision = self.acpConfigurationRevision(for: agentID)
            let result: RuntimeConnectionCheckResult
            if let failure = self.acpTerminalCleanupFailure(for: agentID) {
                result = .init(runtimeID: agentID, executablePath: configuration.executable.path,
                               cleanupUnconfirmed: true, detail: failure.detail)
            } else if let probe {
                result = await probe(configuration)
            } else {
                result = await self.verifyACPHandshake(configuration, in: .configuration(agentID))
            }
            guard (!Task.isCancelled || result.cleanupUnconfirmed), self.acpCheckTasks[agentID]?.id == requestID,
                  self.acpConfigurationRevision(for: agentID) == revision,
                  !self.isChangingACPConfiguration(for: agentID) else { return }
            let currentExecutable = ACPExecutableLookup().launchURL(
                for: currentAgent.executablePath, toolDirectories: currentAgent.toolSearchPaths)
            let observed = RuntimeACPExecutableApproval.capture(currentExecutable)
            if observed != identity {
                self.observeACPExecutable(observed, for: agentID)
                if !result.cleanupUnconfirmed { return }
            }
            self.checkedACPRevisions[agentID] = revision
            self.acpCheckResults[agentID] = result
            self.acpCheckFinishedAt[agentID] = .now
        }
        acpCheckTasks[agentID] = ACPCheckRequest(id: requestID, task: task)
        return task
    }

    func addACPAgent(_ profile: RuntimeAgentProfile) {
        guard !isWritingACPSettings(for: profile.id) else { return }
        if let index = acpAgents.firstIndex(where: { $0.id == profile.id }) {
            acpAgents[index] = profile
        } else {
            acpAgents.append(profile)
        }
    }

    func commitNewACPAgent(_ profile: RuntimeAgentProfile, verification: ACPNewAgentVerification) async -> Bool {
        let result = verification.result
        let executable = URL(fileURLWithPath: profile.executablePath)
        var approvedProfile = verification.profile
        approvedProfile.enabled = profile.enabled
        approvedProfile.onboardingStatus = profile.onboardingStatus
        guard approvedProfile == profile, result.runtimeID == profile.id, result.executablePath == profile.executablePath,
              !result.cleanupUnconfirmed,
              result.isReady ? profile.enabled && profile.onboardingStatus == nil
                             : result.authRequired && profile.onboardingStatus == .loginRequired && profile.enabled,
              let expected = verification.executableIdentity,
              RuntimeACPExecutableApproval.capture(executable) == expected,
              !acpAgents.contains(where: { ACPExecutableLookup().matchesLaunch(profile, $0) }),
              let workspace, !workspace.hasPendingExecutionControls, !workspace.isShuttingDown else { return false }
        // Commit the configuration before enabling any external execution.
        var staged = profile
        staged.enabled = false
        staged.executableApproval = expected
        guard await workspace.insertACPAgent(staged) else { return false }
        var recorded = result
        if profile.enabled {
            let activation = await workspace.activateInsertedACPAgent(staged) {
                !Task.isCancelled && !self.authenticationShuttingDown &&
                    RuntimeACPExecutableApproval.capture(executable) == expected
            }
            switch activation {
            case .activated:
                break
            case .executableChanged:
                recorded = executableChangedResult(for: profile.id, path: profile.executablePath)
            case .saveFailed:
                recorded.detail = String(localized: "配置已添加，启用状态未保存。请重试启用。")
            }
        } else if RuntimeACPExecutableApproval.capture(executable) != expected {
            recorded = executableChangedResult(for: profile.id, path: profile.executablePath)
        }
        observeACPExecutable(RuntimeACPExecutableApproval.capture(executable), for: profile.id)
        acpAgents = workspace.state.preferences.acpAgents ?? []
        recordACPVerification(recorded)
        return true
    }

    func updateACPAgent(_ profile: RuntimeAgentProfile) {
        guard !isWritingACPSettings(for: profile.id),
              let index = acpAgents.firstIndex(where: { $0.id == profile.id }) else { return }
        let previous = acpAgents[index]
        var updated = profile
        let launchEdited = previous.executablePath != profile.executablePath || previous.arguments != profile.arguments ||
            previous.toolSearchPaths != profile.toolSearchPaths
        if updated.onboardingStatus == .loginRequired, launchEdited || previous.clientPermissions != updated.clientPermissions {
            updated.onboardingStatus = .unconfirmed
        }
        if launchEdited {
            updated.executableApproval = nil
        } else if !previous.enabled, profile.enabled, let approval = profile.executableApproval {
            let executable = ACPExecutableLookup().launchURL(for: profile.executablePath, toolDirectories: profile.toolSearchPaths)
            if RuntimeACPExecutableApproval.capture(executable) != approval { updated.executableApproval = nil }
        }
        acpAgents[index] = updated
        if !profile.enabled && defaultRuntimeID == profile.id {
            defaultRuntimeID = acpAgents.first(where: \.eligibleAsDefault)?.id
        }
    }

    func planSuggestionsEnabled(for agent: String) -> Bool { !agentsWithoutPlanSuggestions.contains(agent) }

    func setPlanSuggestionsEnabled(_ enabled: Bool, for agent: String) {
        if enabled { agentsWithoutPlanSuggestions.remove(agent) }
        else {
            agentsWithoutPlanSuggestions.insert(agent)
            semanticGuidance.revoke(agent: agent)
        }
        defaults.set(agentsWithoutPlanSuggestions.sorted(), forKey: Self.disabledPlanSuggestionsKey)
    }

    func removeACPAgent(id: String) async -> Bool {
        guard let workspace, beginACPSettingsOperation(.configuration, for: id) else { return false }
        defer { acpSettingsOperations[id] = nil }
        guard await workspace.removeACPAgent(id: id) else { return false }
        if !planSuggestionsEnabled(for: id) { setPlanSuggestionsEnabled(true, for: id) }
        acpAgents.removeAll { $0.id == id }
        return true
    }

    func saveEnvironment(_ values: [String: String], for runtimeID: String) async -> Bool {
        guard let workspace, beginACPSettingsOperation(.configuration, for: runtimeID) else { return false }
        defer { acpSettingsOperations[runtimeID] = nil }
        guard await workspace.setRuntimeEnvironment(values, for: runtimeID) else {
            environmentSaveErrors[runtimeID] = String(localized: "无法保存环境变量。已保留上次保存的配置。")
            return false
        }
        if let index = acpAgents.firstIndex(where: { $0.id == runtimeID }),
           let persisted = workspace.acpAgents.first(where: { $0.id == runtimeID }),
           acpAgents[index].onboardingStatus != persisted.onboardingStatus {
            acpAgents[index].onboardingStatus = persisted.onboardingStatus
        }
        environmentSaveErrors.removeValue(forKey: runtimeID)
        liveACPAgentVersions.removeValue(forKey: runtimeID)
        liveACPAuthentication.removeValue(forKey: runtimeID)
        advanceACPConfigurationRevision(for: runtimeID)
        scheduleACPConnectionSync(retiring: [runtimeID])
        return true
    }

    private func reconcileACPAgentChanges(from oldAgents: [RuntimeAgentProfile]) {
        let oldByID = Dictionary(uniqueKeysWithValues: oldAgents.map { ($0.id, $0) })
        let currentIDs = Set(acpAgents.map(\.id))
        for id in oldByID.keys where !currentIDs.contains(id) {
            taskTools.revoke(agent: id)
            semanticGuidance.revoke(agent: id)
            acpCheckTasks.removeValue(forKey: id)?.task.cancel()
            acpCheckResults.removeValue(forKey: id)
            acpCheckFinishedAt.removeValue(forKey: id)
            checkedACPRevisions.removeValue(forKey: id)
            observedACPExecutables.removeValue(forKey: id)
            liveACPAgentVersions.removeValue(forKey: id)
            liveACPAuthentication.removeValue(forKey: id)
            acpConfigurationRevisions.removeValue(forKey: id)
            environmentSaveErrors.removeValue(forKey: id)
            acpModelDirectories.removeValue(forKey: id)
            acpUseEvidence.removeValue(forKey: id)
            acpLatestModelOptions.removeValue(forKey: id)
            acpLatestReasoningOptions.removeValue(forKey: id)
        }
        for agent in acpAgents {
            guard let old = oldByID[agent.id] else {
                advanceACPConfigurationRevision(for: agent.id)
                continue
            }
            if old.executablePath != agent.executablePath || old.arguments != agent.arguments
                || old.toolSearchPaths != agent.toolSearchPaths || old.enabled != agent.enabled || old.clientPermissions != agent.clientPermissions {
                liveACPAgentVersions.removeValue(forKey: agent.id)
                liveACPAuthentication.removeValue(forKey: agent.id)
                advanceACPConfigurationRevision(for: agent.id)
            }
        }
        if !acpAgents.contains(where: { $0.id == defaultRuntimeID && $0.eligibleAsDefault }) {
            defaultRuntimeID = acpAgents.first(where: \.eligibleAsDefault)?.id
        }
    }

    private func advanceACPConfigurationRevision(for agentID: String, cancelCheck: Bool = true) {
        taskTools.revoke(agent: agentID)
        semanticGuidance.revoke(agent: agentID)
        if cancelCheck { cancelACPCheck(agentID) }
        acpLatestModelOptions[agentID] = nil
        acpLatestReasoningOptions[agentID] = nil
        acpConfigurationRevisionCounter += 1
        acpConfigurationRevisions[agentID] = acpConfigurationRevisionCounter
    }

    var preferences: WorkspacePreferences {
        .init(
            acpAgents: acpAgents.isEmpty ? nil : acpAgents,
            defaultRuntimeID: defaultRuntimeID
        )
    }

    func pickProject() -> URL? {
        let panel = projectPanel()
        return panel.runModal() == .OK ? panel.url : nil
    }
    func pickProjectFromSettings(current: String? = nil) async -> URL? {
        let panel = projectPanel()
        panel.directoryURL = current.map { URL(fileURLWithPath: $0) }
        return await withCheckedContinuation { continuation in
            let complete: (NSApplication.ModalResponse) -> Void = { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
            if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: complete) }
            else { panel.begin(completionHandler: complete) }
        }
    }
    private func projectPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = String(localized: "选择项目")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        return panel
    }
    func pickFiles(in directory: URL?) async -> [URL] {
        let panel = NSOpenPanel()
        panel.title = String(localized: "添加文件引用")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = directory
        return await withCheckedContinuation { continuation in
            let complete: (NSApplication.ModalResponse) -> Void = { response in
                continuation.resume(returning: response == .OK ? panel.urls : [])
            }
            if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: complete) }
            else { panel.begin(completionHandler: complete) }
        }
    }
}

private actor UnavailableAgentRuntime: AgentRuntime {
    nonisolated let instanceID = UUID()
    nonisolated let events: AsyncStream<RuntimeEnvelope>
    private let continuation: AsyncStream<RuntimeEnvelope>.Continuation
    private let detail: String

    init(detail: String) {
        self.detail = detail
        var captured: AsyncStream<RuntimeEnvelope>.Continuation!
        events = AsyncStream { continuation in
            captured = continuation
        }
        continuation = captured
    }

    func connect() async throws -> RuntimeSession {
        throw RuntimeFailure(.setup, detail)
    }

    func send(_ prompt: UserPrompt) async throws -> PromptDisposition {
        throw RuntimeFailure(.setup, detail)
    }

    func stop() async throws {}

    func close(force: Bool) async throws {
        continuation.finish()
    }
}
