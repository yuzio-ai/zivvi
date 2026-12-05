import Foundation
import Observation
import AgentRuntimeCore

private struct RuntimeSessionBindingKey: Hashable {
    let projectID: UUID
    let runtimeID: String
    let remoteIDBytes: Data
}

public struct ProjectOperationFeedback: Sendable {
    public let message: String
    public let warning: Bool
}

public struct ProjectDeletionSummary: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let path: String
    public let sessionCount: Int
    public let taskRevisions: [UUID: Int]
    public let draftCount: Int
}

public struct RemoteHistoryDeletionTarget: Equatable, Sendable {
    public let sessionID: UUID
    public let agentID: String
    public let directory: String
    public let remoteID: String
    fileprivate let segmentID: UUID

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessionID == rhs.sessionID && lhs.agentID == rhs.agentID && lhs.directory == rhs.directory &&
            lhs.segmentID == rhs.segmentID && sameRemoteSessionID(lhs.remoteID, rhs.remoteID)
    }
}

@MainActor @Observable public final class SessionPresentation: Identifiable {
    public let id: UUID
    public let controller: SessionController
    public var loading = false
    public var loadError: String?
    public var executionIssue: String?
    public var executionError: String?
    public private(set) var frozenTranscript: [TranscriptItem] = []
    public private(set) var frozenRows: [TranscriptDisplayRow] = []
    public internal(set) var activeHandoffMarker: TranscriptItem?
    public private(set) var isSubmittingHandoff = false
    public internal(set) var earlierHistoryAvailable = false
    @ObservationIgnored var historyWindow: WorkspaceHistoryWindow?
    @ObservationIgnored var frozenSegmentIDs: [UUID] = []
    @ObservationIgnored var continuationSubmissionID: UUID?
    @ObservationIgnored var handoffPreviewToken: UUID?
    @ObservationIgnored var readGeneration = UUID()
    @ObservationIgnored var replayRevision: UUID?
    @ObservationIgnored var replayRead: Task<Bool, Never>?
    @ObservationIgnored var verifiedHistoryInstance: UUID?
    init(id: UUID, clock: any RuntimeClock = SystemRuntimeClock()) {
        self.id = id
        self.controller = SessionController(clock: clock)
    }

    func setFrozenTranscript(_ items: [TranscriptItem], rows: [TranscriptDisplayRow], segmentIDs: [UUID]) {
        frozenTranscript = items
        frozenRows = rows
        frozenSegmentIDs = segmentIDs
    }

    func setSubmittingHandoff(_ value: Bool) {
        isSubmittingHandoff = value
    }

    func toolSummary(for item: TranscriptItem, reference: SessionReference) -> TranscriptToolSummary? {
        guard item.kind == .tool else { return nil }
        let timelineID = item.timelineID
        let segmentID = item.sourceSegmentID ?? reference.id
        if reference.frozenSegments?.contains(where: { $0.id == segmentID }) == true {
            if let current = frozenTranscript.first(where: {
                $0.kind == .tool && $0.frozenTimelineSegmentID == segmentID && $0.timelineID == timelineID
            }) {
                return current.toolSummary
            }
            return frozenSegmentIDs.contains(segmentID) ? nil : item.toolSummary
        }
        guard item.frozenTimelineSegmentID == nil, item.timelineSegmentID == controller.timelineSegmentID else { return nil }
        if let current = controller.transcript.first(where: { $0.kind == .tool && $0.timelineID == timelineID }) {
            return current.toolSummary
        }
        guard controller.connection == .disconnected, controller.transcript.isEmpty else { return nil }
        return reference.cachedHistoryItems?.first(where: { $0.kind == .tool && $0.id == item.id })?.tool.map(TranscriptToolSummary.init)
    }
}

public struct WorkspaceRuntimeLaunch: Sendable, Equatable {
    public let workingDirectory: String
    public let canonicalDirectory: String
    public let isWorkExecution: Bool
    public let handoffCleanupID: UUID?

    public init(workingDirectory: String, canonicalDirectory: String,
                handoffCleanupID: UUID? = nil, isWorkExecution: Bool = true) {
        self.isWorkExecution = isWorkExecution
        self.workingDirectory = workingDirectory
        self.canonicalDirectory = canonicalDirectory
        self.handoffCleanupID = handoffCleanupID
    }
}

@MainActor @Observable public final class WorkspaceController {
    public private(set) var state = WorkspaceSnapshot()
    public private(set) var initialized = false
    public private(set) var isShuttingDown = false
    private var sessionOperations: Set<UUID> = []
    public private(set) var refreshingHistoryIndex = false
    public private(set) var historyIndexWarning: String?
    private var savingProject = false
    private var savingProjectNames: Set<UUID> = []
    private var deletingProjectID: UUID?
    private var deletingSessionIDs: Set<UUID> = []
    private var activeExecutionIDs: Set<UUID> = []
    private var executionLaunches: [UUID: WorkspaceRuntimeLaunch] = [:]
    public private(set) var viewed: SessionPresentation?
    public private(set) var presentations: [UUID: SessionPresentation] = [:]
    public var error: String?
    public var storageError: String?
    public var notice: String?
    public var inputFocusRequest = 0
    public var usageExpanded = false
    public var configurationRequest = 0
    public var newSessionRequest = 0
    public var openProjectRequest = 0
    public private(set) var completedTurnsByDirectory: [String: Int] = [:]
    public private(set) var agentConnectionStatuses: [String: ACPPoolStatus] = [:]
    @ObservationIgnored public var onLiveTurnFinished: (@MainActor (UUID, TurnRecord) -> Void)?
    @ObservationIgnored public var onLiveApprovalRequested: (@MainActor (UUID, RuntimeInteraction, SessionController) -> Void)?
    @ObservationIgnored public var generateSessionTitle: (@MainActor (SessionTitleSettings, String) async -> String?)?
    public var isTaskPageVisible = false
    @ObservationIgnored public var isForegroundWindowActive: @MainActor () -> Bool = { false }
    @ObservationIgnored private var titleGenerationTasks: [UUID: Task<Void, Never>] = [:]
    public func focusInput() { inputFocusRequest += 1 }
    public func setAgentConnectionStatus(_ status: ACPPoolStatus?, for agentID: String) {
        agentConnectionStatuses[agentID] = status
    }
    @ObservationIgnored private let store: any WorkspaceStore
    @ObservationIgnored public var guidanceTurnBoundary: (@MainActor (UUID, UUID, UUID?, Bool) -> Void)?
    @ObservationIgnored public var workOpeningFinished: ((SessionReference, UUID, Bool) -> Void)?
    public let tasks: (any TaskWorkspace)?
    public let history: (any HistoryReader)?
    @ObservationIgnored private let historyWriter: WorkspaceHistoryWriter?

    @ObservationIgnored private let clock: any RuntimeClock
    @ObservationIgnored private let runtimeFactory: @MainActor (ProjectRecord, SessionReference, WorkspaceRuntimeLaunch) -> any AgentRuntime
    @ObservationIgnored private let inspectRuntimeModels: @MainActor (String, RuntimeModel?) async throws -> RuntimeConfigurationOptions
    @ObservationIgnored private let verifyHandoffCleanup: @MainActor (UUID) -> Bool
    @ObservationIgnored private var autosave: Task<Void, Never>?
    private var retiringExecutions: Set<UUID> = []
    @ObservationIgnored private var retirementTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var dirtyDrafts: Set<UUID> = []
    @ObservationIgnored private var defaultModelSaves: [String: Task<Bool, Never>] = [:]
    @ObservationIgnored private var savingSnapshot = false
    @ObservationIgnored private var snapshotWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private let inspectWorkHead: @Sendable (String) async -> String?
    @ObservationIgnored private let validateWorktree: @MainActor (String, String) async -> Bool
    private var draftIndicators: [UUID: Bool] = [:]
    public var executionIDs: [UUID] { state.sessions.compactMap { activeExecutionIDs.contains($0.id) ? $0.id : nil } }
    public var hasPendingExecutionControls: Bool {
        !sessionOperations.isEmpty || executionIDs.contains { execution(for: $0)?.commandPending == true }
    }
    public func isOperating(on id: UUID) -> Bool {
        isShuttingDown || sessionOperations.contains(id) || deletingSessionIDs.contains(id)
    }
    public func execution(for id: UUID) -> SessionController? {
        activeExecutionIDs.contains(id) ? presentations[id]?.controller : nil
    }
    public func transcriptToolSummary(for item: TranscriptItem, in id: UUID) -> TranscriptToolSummary? {
        guard let presentation = presentations[id],
              let reference = state.sessions.first(where: { $0.id == id }) else { return nil }
        return presentation.toolSummary(for: item, reference: reference)
    }
    public func workingDirectory(for id: UUID) -> String? {
        guard let reference = state.sessions.first(where: { $0.id == id }),
              let project = state.projects.first(where: { $0.id == reference.projectID }) else { return nil }
        return reference.workingDirectory(in: project)
    }
    public var acpAgents: [RuntimeAgentProfile] { state.preferences.acpAgents ?? [] }
    public var defaultRuntimeID: String? { state.preferences.resolvedDefaultRuntimeID }
    public var availableRuntimes: [RuntimeAgentProfile] { acpAgents.filter(\.enabled) }
    public var availableRuntimeIDs: [String] { availableRuntimes.map(\.id) }
    public func isRuntimeAvailable(_ runtimeID: String) -> Bool {
        acpAgents.contains(where: { $0.id == runtimeID && $0.enabled })
    }
    public func runtimeDisplayName(for runtimeID: String) -> String {
        if let profile = acpAgents.first(where: { $0.id == runtimeID }) { return profile.name }
        if runtimeID == RuntimeAgentProfile.antigravityRuntimeID { return "Antigravity" }
        return runtimeID
    }
    public var selected: SessionReference? { state.sessions.first { $0.id == state.selectedSessionID } }
    public var selectedProject: ProjectRecord? { selected.flatMap { item in state.projects.first { $0.id == item.projectID } } }
    public var canManageProjects: Bool { initialized && !isShuttingDown && !savingProject && !refreshingHistoryIndex && storageError == nil }
    public func hasDraft(_ session: SessionReference) -> Bool {
        (draftIndicators[session.id] ?? (!session.draft.isEmpty || session.draftFiles?.isEmpty == false)) || !session.recovered.isEmpty ||
            session.workContinuation?.delivered == false
    }
    public convenience init(store: any WorkspaceStore,
                            clock: any RuntimeClock = SystemRuntimeClock(),
                            validateWorktree: @escaping @MainActor (String, String) async -> Bool = { _, _ in true },
                            inspectModels: @escaping @MainActor (RuntimeModel?) async throws -> RuntimeConfigurationOptions = { _ in
                                throw RuntimeFailure(.setup, String(localized: "未配置模型目录。", bundle: #bundle))
                            }, factory: @escaping @MainActor (ProjectRecord, SessionReference) -> any AgentRuntime) {
        self.init(store: store, clock: clock,
                  validateWorktree: validateWorktree, inspectModels: inspectModels) { project, reference, _ in
            factory(project, reference)
        }
    }
    public convenience init(store: any WorkspaceStore,
                            clock: any RuntimeClock = SystemRuntimeClock(),
                            validateWorktree: @escaping @MainActor (String, String) async -> Bool = { _, _ in true },
                            inspectModels: @escaping @MainActor (RuntimeModel?) async throws -> RuntimeConfigurationOptions = { _ in
                                throw RuntimeFailure(.setup, String(localized: "未配置模型目录。", bundle: #bundle))
                            }, runtimeFactory: @escaping @MainActor (ProjectRecord, SessionReference, WorkspaceRuntimeLaunch) -> any AgentRuntime) {
        self.init(store: store, clock: clock,
                  validateWorktree: validateWorktree, inspectRuntimeModels: { _, model in try await inspectModels(model) }, runtimeFactory: runtimeFactory)
    }
    public init(store: any WorkspaceStore,
                clock: any RuntimeClock = SystemRuntimeClock(),
                validateWorktree: @escaping @MainActor (String, String) async -> Bool = { _, _ in true },
                inspectWorkHead: @escaping @Sendable (String) async -> String? = { _ in nil },
                verifyHandoffCleanup: @escaping @MainActor (UUID) -> Bool = { _ in false },
                inspectRuntimeModels: @escaping @MainActor (String, RuntimeModel?) async throws -> RuntimeConfigurationOptions,
                runtimeFactory: @escaping @MainActor (ProjectRecord, SessionReference, WorkspaceRuntimeLaunch) -> any AgentRuntime) {
        self.store = store; self.clock = clock; self.runtimeFactory = runtimeFactory
        self.inspectRuntimeModels = inspectRuntimeModels; self.validateWorktree = validateWorktree
        self.inspectWorkHead = inspectWorkHead
        self.verifyHandoffCleanup = verifyHandoffCleanup
        tasks = store as? any TaskWorkspace
        history = store as? any CanonicalHistoryStore
        historyWriter = (store as? any CanonicalHistoryStore).map(WorkspaceHistoryWriter.init)
        historyWriter?.onFailure = { [weak self] in self?.reportSaveFailure() }
    }
    public func start() async {
        guard !initialized else { return }
        do {
            let original = try await store.load()
            state = original
            if state.preferences.defaultRuntimeID != state.preferences.resolvedDefaultRuntimeID {
                state.preferences.defaultRuntimeID = nil
            }
            guard state.version == WorkspaceSnapshot.currentVersion, Set(state.projects.map(\.id)).count == state.projects.count,
                  Set(state.sessions.map(\.id)).count == state.sessions.count,
                  state.sessions.allSatisfy({ s in state.projects.contains { $0.id == s.projectID } }) else { throw RuntimeFailure(.setup, String(localized: "本地索引不一致。", bundle: #bundle)) }
            let runtimeKeys = state.sessions.flatMap { session in
                let segments = session.frozenSegments ?? []
                let frozen = segments.compactMap { segment -> RuntimeSessionBindingKey? in
                    segment.runtimeSessionID.map {
                        .init(projectID: session.projectID, runtimeID: segment.runtimeID, remoteIDBytes: Data($0.utf8))
                    }
                }
                let active = session.runtimeSessionID.map {
                    RuntimeSessionBindingKey(projectID: session.projectID, runtimeID: session.runtimeID, remoteIDBytes: Data($0.utf8))
                }
                return frozen + (active.map { [$0] } ?? [])
            }
            guard Set(runtimeKeys).count == runtimeKeys.count else { throw RuntimeFailure(.setup, String(localized: "本地会话绑定重复。", bundle: #bundle)) }
            let frozenIDs = state.sessions.flatMap { ($0.frozenSegments ?? []).map(\.id) }
            guard Set(frozenIDs).count == frozenIDs.count else {
                throw RuntimeFailure(.setup, String(localized: "本地索引不一致。", bundle: #bundle))
            }
            for i in state.sessions.indices {
                initializeSidebarMetadata(at: i)
                reconcileHandoffCleanup(at: i)
                if state.sessions[i].automaticTitleSubmissionID != nil
                    || state.sessions[i].submissions.contains(where: { $0.delivery != .rejected })
                    || state.sessions[i].recordedMessages?.isEmpty == false
                    || state.sessions[i].archivedAt != nil {
                    state.sessions[i].awaitsAutomaticTitle = nil
                }
                if state.sessions[i].wasExecuting { notice = String(localized: "上次运行已中断。仅恢复历史和草稿，没有恢复推理或执行队列。", bundle: #bundle) }
                state.sessions[i].wasExecuting = false
                // A receipt for delivery survives process exit. It says nothing about whether the run finished.
                let handoff = state.sessions[i].handoff
                let continuation = state.sessions[i].workContinuation
                let confirmed = [handoff.flatMap { $0.delivered ? $0.firstSubmissionID : nil },
                                 continuation.flatMap { $0.delivered ? $0.submissionID : nil }].compactMap { $0 }
                state.sessions[i].submissions.removeAll { confirmed.contains($0.id) }
                for j in state.sessions[i].submissions.indices {
                    if [.pending, .queued, .accepted].contains(state.sessions[i].submissions[j].delivery) {
                        state.sessions[i].submissions[j].delivery = .unknown
                        state.sessions[i].submissions[j].needsReview = true
                    }
                }
            }
            if !state.sessions.contains(where: { $0.id == state.selectedSessionID }) { state.selectedSessionID = nil }
            state.revision += 1
            do { try await store.save(state) }
            catch { state = original; throw error }
            try await store.collectUnreferencedHistoryAssets()
            storageError = nil
            initialized = true
            if let id = state.selectedSessionID { await select(id) }
        } catch { storageError = String(localized: "本地工作台数据无法读取，已阻止执行；没有重建或覆盖原数据。", bundle: #bundle) }
    }
    @discardableResult public func addProject(_ path: URL, createInitialSession: Bool = true) async -> UUID? {
        if createInitialSession, !(await waitForSessionDefaults(for: { defaultRuntimeID })) { return nil }
        guard canManageProjects else { return nil }
        let location = path.standardizedFileURL.resolvingSymlinksInPath().path
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: location, isDirectory: &directory), directory.boolValue else { error = String(localized: "项目目录不存在。", bundle: #bundle); return nil }
        if let existing = state.projects.first(where: { $0.path == location }) {
            if createInitialSession {
                if let session = state.sessions.first(where: { $0.projectID == existing.id && $0.archivedAt == nil }) {
                    await select(session.id)
                } else {
                    _ = await createSession(in: existing.id)
                }
            }
            return existing.id
        }
        let project = ProjectRecord(path: location); state.projects.append(project)
        savingProject = true
        defer { savingProject = false }
        if createInitialSession, let runtimeID = defaultRuntimeID {
            await select(appendNewSession(to: project.id, runtimeID: runtimeID))
        }
        _ = await flush()
        return project.id
    }
    @discardableResult public func relocateProject(_ projectID: UUID, to path: URL) async -> ProjectOperationFeedback? {
        guard canManageProjects, let i = state.projects.firstIndex(where: { $0.id == projectID }) else { return nil }
        error = nil
        if state.sessions.contains(where: { $0.projectID == projectID && (activeExecutionIDs.contains($0.id) || sessionOperations.contains($0.id)) }) {
            let message = String(localized: "请先清理并断开该项目的执行会话，再重新定位。", bundle: #bundle)
            error = message
            return .init(message: message, warning: true)
        }
        let location = path.standardizedFileURL.resolvingSymlinksInPath().path
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: location, isDirectory: &directory), directory.boolValue,
              !state.projects.contains(where: { $0.id != projectID && $0.path == location }) else {
            let message = String(localized: "目录不可用或已属于其他项目。", bundle: #bundle)
            error = message
            return .init(message: message, warning: true)
        }
        let previous = state.projects[i].path
        if !state.projects[i].previousPaths.contains(previous) { state.projects[i].previousPaths.append(previous) }
        state.projects[i].path = location; state.projects[i].name = path.lastPathComponent
        savingProject = true
        defer { savingProject = false }
        guard await flush() else {
            return storageError.map { .init(message: $0, warning: true) }
        }
        return .init(message: String(localized: "工作目录已更新。", bundle: #bundle), warning: false)
    }

    @discardableResult public func setProjectDisplayName(_ input: String, for id: UUID) async -> Bool {
        guard initialized, !isShuttingDown, deletingProjectID != id,
              !input.contains(where: \.isNewline), state.projects.contains(where: { $0.id == id }),
              savingProjectNames.insert(id).inserted else { return false }
        defer { savingProjectNames.remove(id) }
        let name = input.trimmingCharacters(in: .whitespaces)
        return await saveSnapshot { snapshot in
            guard let index = snapshot.projects.firstIndex(where: { $0.id == id }) else { return }
            snapshot.projects[index].customDisplayName = name.isEmpty ? nil : name
        }
    }

    public func projectDeletionSummary(for id: UUID) async throws -> ProjectDeletionSummary? {
        let revisions = try await store.taskRevisions(in: id)
        guard let project = state.projects.first(where: { $0.id == id }) else { return nil }
        let sessions = state.sessions.filter { $0.projectID == id }
        return .init(id: id, name: project.displayName, path: project.path,
                     sessionCount: sessions.count, taskRevisions: revisions, draftCount: sessions.count(where: { hasDraft($0) }))
    }

    public func projectDeletionBlockReason(for id: UUID) -> String? {
        if state.sessions.contains(where: { session in
            session.projectID == id && (sessionOperations.contains(session.id) || !session.submissions.isEmpty ||
                execution(for: session.id).map { !$0.canReclaimIdleRuntime } == true)
        }) {
            return String(localized: "请先结束该项目的任务并处理待核对的提交，再删除项目。", bundle: #bundle)
        }
        if !initialized || isShuttingDown || savingProject || refreshingHistoryIndex ||
            savingProjectNames.contains(id) {
            return String(localized: "项目设置或会话列表正在更新，请稍后再试。", bundle: #bundle)
        }
        return nil
    }

    @discardableResult public func deleteProject(_ confirmed: ProjectDeletionSummary) async -> ProjectOperationFeedback? {
        let id = confirmed.id
        guard (try? await projectDeletionSummary(for: id)) == confirmed else {
            return .init(message: String(localized: "项目、任务或会话列表已有变化，请重新确认删除。", bundle: #bundle), warning: true)
        }
        if let reason = projectDeletionBlockReason(for: id) { return .init(message: reason, warning: true) }
        let sessionIDs = Set(state.sessions.lazy.filter { $0.projectID == id }.map(\.id))
        savingProject = true
        deletingProjectID = id
        deletingSessionIDs.formUnion(sessionIDs)
        defer {
            deletingSessionIDs.subtract(sessionIDs)
            deletingProjectID = nil
            savingProject = false
        }
        for sessionID in sessionIDs where execution(for: sessionID) != nil {
            guard await closeExecution(sessionID) else {
                return .init(message: String(localized: "请先确认此会话的运行时已清理。", bundle: #bundle), warning: true)
            }
        }
        var deletionChanged = false
        guard await saveSnapshot(validating: { true }, deletion: confirmed, onDeletionConflict: { deletionChanged = true }, applying: { snapshot in
            snapshot.projects.removeAll { $0.id == id }
            snapshot.sessions.removeAll { $0.projectID == id }
            if let selected = snapshot.selectedSessionID, sessionIDs.contains(selected) { snapshot.selectedSessionID = nil }
        }) else {
            if deletionChanged {
                return .init(message: String(localized: "项目、任务或会话列表已有变化，请重新确认删除。", bundle: #bundle), warning: true)
            }
            return .init(message: storageError ?? String(localized: "无法删除项目。请重试。", bundle: #bundle), warning: true)
        }
        if let viewed, sessionIDs.contains(viewed.id) { clearViewedSession(viewed.id) }
        for sessionID in sessionIDs { removeSessionPresentation(sessionID) }
        return nil
    }
    @discardableResult public func createSession(in projectID: UUID) async -> UUID? {
        guard let runtimeID = defaultRuntimeID else { return nil }
        return await createSession(in: projectID, runtimeID: runtimeID)
    }

    @discardableResult public func createSession(
        in projectID: UUID, runtimeID: String,
        shouldSelect: @MainActor () -> Bool = { true },
        validateProject: (@MainActor (ProjectRecord) async -> Bool)? = nil
    ) async -> UUID? {
        repeat {
            guard await waitForSessionDefaults(for: { runtimeID }), canManageProjects, isRuntimeAvailable(runtimeID),
                  let project = state.projects.first(where: { $0.id == projectID }) else { return nil }
            if let validateProject {
                guard await validateProject(project), canManageProjects, isRuntimeAvailable(runtimeID),
                      state.projects.contains(where: { $0.id == projectID && $0.path == project.path }) else { return nil }
            }
            // A new default-model save may have started during project validation.
        } while defaultModelSaves[runtimeID] != nil
        let id = appendNewSession(to: projectID, runtimeID: runtimeID)
        if shouldSelect() { await select(id) }
        _ = await flush()
        return id
    }
    public nonisolated static func reviewableACPDirectories(_ directories: [String]) async -> [String]? {
        let validation = Task.detached(priority: .userInitiated) { () -> [String]? in
            let maximumCount = 64
            let maximumBytes = 16 * 1_024
            guard directories.count <= maximumCount else { return nil }
            var inputRemaining = maximumBytes
            for path in directories {
                let bytes = path.utf8
                let count = bytes.prefix(min(inputRemaining, Int(MAXPATHLEN) - 1) + 1).count
                guard bytes.first == 47, count <= inputRemaining, count < Int(MAXPATHLEN),
                      !bytes.contains(0) else { return nil }
                inputRemaining -= count
            }
            var resolved: [String] = []
            var outputRemaining = maximumBytes
            for path in directories {
                guard !Task.isCancelled, let physical = realpath(path, nil) else { return nil }
                defer { free(physical) }
                guard let canonical = String(validatingCString: physical) else { return nil }
                outputRemaining -= canonical.utf8.count
                var isDirectory: ObjCBool = false
                guard outputRemaining >= 0, FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory),
                      isDirectory.boolValue else { return nil }
                resolved.append(canonical)
            }
            return resolved
        }
        return await withTaskCancellationHandler { await validation.value } onCancel: { validation.cancel() }
    }

    public func hasImportedRemoteSession(_ remoteID: String, agentID: String) -> Bool {
        state.sessions.contains { $0.containsRuntimeSession(agent: agentID, id: remoteID) }
    }

    @discardableResult
    public func importRemoteSession(_ remote: RuntimeRemoteSession, projectID: UUID, agentID: String,
                                    canRestore: Bool, canDelete: Bool,
                                    confirmedAdditionalDirectories: [String]? = nil) async -> UUID? {
        guard canManageProjects, RuntimeAgentProfile.isACPRuntimeID(agentID),
              let project = state.projects.first(where: { $0.id == projectID }) else { return nil }
        if let existing = state.sessions.first(where: { $0.containsRuntimeSession(agent: agentID, id: remote.id) }) {
            await select(existing.id)
            return existing.id
        }
        let root = Self.canonicalPath(project.path)
        let directory = Self.canonicalPath(remote.directory)
        if root != directory {
            guard await validateWorktree(project.path, directory) else { return nil }
        }
        // A nonempty Agent proposal needs an explicit choice before import.
        // An empty confirmation grants the primary working directory alone.
        let approved = confirmedAdditionalDirectories ?? []
        if canRestore && !remote.additionalDirectories.isEmpty && confirmedAdditionalDirectories == nil { return nil }
        if !approved.isEmpty {
            guard canRestore, let current = await Self.reviewableACPDirectories(remote.additionalDirectories),
                  current.elementsEqual(approved, by: { $0.utf8.elementsEqual($1.utf8) }) else { return nil }
        }
        var reference = SessionReference(projectID: projectID, runtimeID: agentID, title: "历史会话")
        reference.runtimeSessionID = remote.id
        reference.agentInfoSessionID = remote.id
        reference.agentTitle = remote.title
        reference.agentUpdatedAt = remote.updatedAt
        reference.resumableSession = canRestore
        reference.canDeleteRemoteHistory = canDelete
        reference.boundWorkingDirectory = directory
        reference.approvedAdditionalDirectories = approved.isEmpty ? nil : approved
        if directory != root { reference.worktreePath = directory }
        let imported = reference
        func ownsImport(_ snapshot: WorkspaceSnapshot) -> Bool {
            snapshot.projects.contains(where: { $0.id == projectID && $0.path.utf8.elementsEqual(project.path.utf8) }) &&
                !snapshot.sessions.contains(where: { $0.containsRuntimeSession(agent: agentID, id: remote.id) })
        }
        guard await saveSnapshot(validating: { [self] in canManageProjects && !Task.isCancelled && ownsImport(state) },
                                 applying: { snapshot in
            guard ownsImport(snapshot) else { return }
            snapshot.sessions.append(imported)
        }), state.sessions.contains(where: { $0.id == imported.id }) else { return nil }
        await select(imported.id)
        return imported.id
    }

    public func remoteHistoryDeletionTarget(for id: UUID) -> RemoteHistoryDeletionTarget? {
        guard let reference = state.sessions.first(where: { $0.id == id }),
              reference.isACPRuntime, reference.remoteHistoryDeleted != true,
              reference.canDeleteRemoteHistory == true, let remoteID = reference.runtimeSessionID,
              let directory = workingDirectory(for: id) else { return nil }
        return .init(sessionID: id, agentID: reference.runtimeID, directory: directory,
                     remoteID: remoteID, segmentID: reference.segmentID)
    }

    public func deleteRemoteHistory(_ target: RemoteHistoryDeletionTarget, sharedConnectionID: UUID? = nil,
                                    delete: (String) async throws -> Void) async throws {
        let id = target.sessionID
        let unavailable = RuntimeFailure(.setup, String(localized: "会话当前无法删除远端历史。", bundle: #bundle))
        guard !isOperating(on: id), remoteHistoryDeletionTarget(for: id) == target,
              let reference = state.sessions.first(where: { $0.id == id }),
              sessionArchiveBlockReason(for: reference) == nil else {
            throw unavailable
        }
        sessionOperations.insert(id)
        defer { endOperation(id) }
        if let impact = await execution(for: id)?.sharedConnectionImpact(), sharedConnectionID != impact.connectionID {
            throw RuntimeFailure(.connection, Self.handoffCleanupIssue)
        }
        guard await closeExecution(id) else {
            throw RuntimeFailure(.connection, String(localized: "无法断开 ACP 会话。", bundle: #bundle))
        }
        guard remoteHistoryDeletionTarget(for: id) == target else { throw unavailable }
        try await flushHistory()
        try await delete(target.remoteID)
        guard remoteHistoryDeletionTarget(for: id) == target,
              let index = state.sessions.firstIndex(where: { $0.id == id }) else { throw unavailable }
        state.sessions[index].remoteHistoryDeleted = true
        state.sessions[index].awaitsAutomaticTitle = nil
        titleGenerationTasks[id]?.cancel()
        presentations[id]?.executionIssue = Self.acpResumeIssue(for: state.sessions[index])
        guard await flush() else {
            throw RuntimeFailure(.setup, String(localized: "远端历史已删除，但本地状态未能保存。请重试。", bundle: #bundle))
        }
    }

    private func appendNewSession(to projectID: UUID, runtimeID: String) -> UUID {
        let reference = makeNewSession(in: projectID, runtimeID: runtimeID)
        state.sessions.append(reference)
        return reference.id
    }

    public var sessionTitleSettings: SessionTitleSettings { state.sessionTitleSettings ?? .init() }

    @discardableResult public func setSessionTitleSettings(_ draft: SessionTitleSettings) async -> Bool {
        var settings = draft
        if settings.mode == .disabled { settings.rules = sessionTitleSettings.rules }
        guard initialized, !isShuttingDown,
              settings.rules.utf8.count <= SessionTitleSettings.maximumRuleBytes,
              settings.mode != .specified || settings.model != nil else { return false }
        guard settings != sessionTitleSettings else { return true }
        guard await saveSnapshot(applying: { $0.sessionTitleSettings = settings == .init() ? nil : settings }) else { return false }
        for task in titleGenerationTasks.values { task.cancel() }
        return true
    }

    private func waitForSessionDefaults(for targetRuntime: () -> String?) async -> Bool {
        while let runtimeID = targetRuntime(), let save = defaultModelSaves[runtimeID] {
            guard await save.value else { return false }
        }
        return true
    }

    private func makeNewSession(in projectID: UUID, runtimeID: String) -> SessionReference {
        var reference = SessionReference(projectID: projectID, runtimeID: runtimeID)
        reference.awaitsAutomaticTitle = true
        let initialModel = state.modelPreferences(forRuntime: runtimeID).defaultModel
        if let model = initialModel {
            reference.pendingSelection = .init(provider: model.provider, modelID: model.modelID)
            reference.pendingModelName = model.name
        }
        reference.modelSource = .global
        reference.processingStatus = .open
        reference.sidebarActivity = .init(date: reference.lastViewed)
        return reference
    }
    public func settleBlockReason(for session: SessionReference) -> LocalizedStringResource? {
        if !initialized || storageError != nil { return LocalizedStringResource("请先恢复工作台存储。", bundle: .atURL(#bundle.bundleURL)) }
        if let active = execution(for: session.id) {
            if !active.interactions.isEmpty { return LocalizedStringResource("请先处理等待中的输入。", bundle: .atURL(#bundle.bundleURL)) }
            if active.connection == .closing || active.connection == .blocked { return LocalizedStringResource("请先确认运行时进程已清理。", bundle: .atURL(#bundle.bundleURL)) }
            if active.phase == .uncertain { return LocalizedStringResource("请先核实执行结果。", bundle: .atURL(#bundle.bundleURL)) }
            if active.phase.isActive || active.connection == .connecting || active.commandPending || !active.queue.isEmpty {
                return LocalizedStringResource("请等待执行和队列结束。", bundle: .atURL(#bundle.bundleURL))
            }
        }
        if session.submissions.contains(where: \.needsReview) { return LocalizedStringResource("请先核对未确认的发送记录。", bundle: .atURL(#bundle.bundleURL)) }
        if isOperating(on: session.id) || session.submissions.contains(where: { [.pending, .queued, .accepted].contains($0.delivery) }) {
            return LocalizedStringResource("请等待当前操作结束。", bundle: .atURL(#bundle.bundleURL))
        }
        if hasDraft(session) { return LocalizedStringResource("请先处理会话草稿。", bundle: .atURL(#bundle.bundleURL)) }
        return nil
    }
    public func markSessionSettled(_ id: UUID) async {
        guard let i = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[i].sidebarStatus == .open, settleBlockReason(for: state.sessions[i]) == nil else { return }
        state.sessions[i].processingStatus = .settled
        state.sessions[i].reminderDueAt = nil
        _ = await flush()
    }
    public func reopenSession(_ id: UUID) async {
        guard initialized, storageError == nil, let i = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[i].sidebarStatus == .settled else { return }
        state.sessions[i].processingStatus = .open
        _ = await flush()
    }
    public func setSessionReminder(_ id: UUID, until: Date?) async {
        guard initialized, storageError == nil, let i = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[i].sidebarStatus == .open else { return }
        state.sessions[i].reminderDueAt = until
        _ = await flush()
    }

    public func sessionArchiveBlockReason(for session: SessionReference) -> LocalizedStringResource? {
        if !initialized || storageError != nil {
            return LocalizedStringResource("请先恢复工作台存储。", bundle: .atURL(#bundle.bundleURL))
        }
        if isOperating(on: session.id) {
            return LocalizedStringResource("请等待当前操作结束。", bundle: .atURL(#bundle.bundleURL))
        }
        if let controller = execution(for: session.id), !controller.canReclaimIdleRuntime || !session.submissions.isEmpty {
            return LocalizedStringResource("请先结束任务并处理待核对的提交。", bundle: .atURL(#bundle.bundleURL))
        }
        return nil
    }

    public func archiveRequiresConfirmation(_ id: UUID) -> Bool {
        guard let reference = state.sessions.first(where: { $0.id == id }), let controller = execution(for: id) else { return false }
        return controller.canReclaimIdleRuntime && !canReclaimRuntime(controller, for: reference)
    }

    @discardableResult public func setSessionArchived(_ id: UUID, archived: Bool, confirmRelease: Bool = false) async -> Bool {
        guard initialized, storageError == nil, !isOperating(on: id),
              let reference = state.sessions.first(where: { $0.id == id }),
              (reference.archivedAt != nil) != archived else { return false }
        if archived, sessionArchiveBlockReason(for: reference) != nil || (archiveRequiresConfirmation(id) && !confirmRelease) { return false }
        sessionOperations.insert(id)
        defer { endOperation(id) }
        if archived, !(await closeExecution(id)) { return false }
        guard !isShuttingDown else { return false }

        let archivedAt: Date? = archived ? clock.now() : nil
        guard await saveSnapshot(applying: { snapshot in
            guard let index = snapshot.sessions.firstIndex(where: { $0.id == id }) else { return }
            snapshot.sessions[index].archivedAt = archivedAt
            if archived { snapshot.sessions[index].awaitsAutomaticTitle = nil }
            if archived, snapshot.selectedSessionID == id { snapshot.selectedSessionID = nil }
        }) else { return false }
        if archived {
            titleGenerationTasks[id]?.cancel()
            clearViewedSession(id)
        }
        return true
    }

    public func isDeletableDraft(_ session: SessionReference) -> Bool {
        !session.hasBoundRuntime && session.historyConfirmed != true && !session.wasExecuting &&
            session.submissions.isEmpty && session.recordedTurns?.isEmpty != false &&
            session.cachedHistoryItems?.isEmpty != false
    }

    public func canDeleteDraft(_ session: SessionReference) -> Bool {
        initialized && storageError == nil && !isOperating(on: session.id) &&
            isDeletableDraft(session) && execution(for: session.id) == nil && executionLaunches[session.id] == nil
    }

    @discardableResult public func deleteDraft(_ id: UUID, discardContents: Bool = false) async -> Bool {
        guard let reference = state.sessions.first(where: { $0.id == id }), canDeleteDraft(reference),
              discardContents || !hasDraft(reference) else { return false }
        let controller = presentations[id]?.controller
        controller?.isDraftEditingLocked = true
        deletingSessionIDs.insert(id)
        sessionOperations.insert(id)
        defer {
            deletingSessionIDs.remove(id)
            endOperation(id)
        }
        guard await saveSnapshot(applying: { snapshot in
            snapshot.sessions.removeAll { $0.id == id }
            if snapshot.selectedSessionID == id { snapshot.selectedSessionID = nil }
        }) else {
            controller?.isDraftEditingLocked = false
            return false
        }
        clearViewedSession(id)
        removeSessionPresentation(id)
        return true
    }

    private func clearViewedSession(_ id: UUID) {
        guard viewed?.id == id else { return }
        viewed = nil
        usageExpanded = false
    }

    private func removeSessionPresentation(_ id: UUID) {
        titleGenerationTasks[id]?.cancel()
        presentations.removeValue(forKey: id)
        draftIndicators.removeValue(forKey: id)
        dirtyDrafts.remove(id)
    }

    private func initializeSidebarMetadata(at index: Int) {
        let session = state.sessions[index]
        if session.processingStatus == nil {
            let hasPendingDelivery = session.submissions.contains { $0.needsReview || [.pending, .accepted, .queued, .unknown].contains($0.delivery) }
            let hasHistory = session.resumableSession == true && session.runtimeSessionID != nil
            state.sessions[index].processingStatus = hasHistory && !session.wasExecuting && !hasDraft(session) && !hasPendingDelivery ? .settled : .open
        }
        if session.sidebarActivity == nil {
            state.sessions[index].sidebarActivity = .init(date: session.lastViewed, isEstimate: true)
        }
    }
    public func select(_ id: UUID) async {
        guard initialized, !deletingSessionIDs.contains(id), let i = state.sessions.firstIndex(where: { $0.id == id }) else { return }
        if state.selectedSessionID != id { usageExpanded = false }
        state.selectedSessionID = id; state.sessions[i].lastViewed = Date()
        if let p = state.projects.firstIndex(where: { $0.id == state.sessions[i].projectID }) { state.projects[p].lastViewed = Date() }
        viewed = presentation(id); scheduleSave()
        finishRetirementWhenPossible(id)
        await refreshHistory(id)
        trimHistoryCache(keeping: id)
    }

    public func clearSelection(for id: UUID) {
        guard state.selectedSessionID == id else { return }
        state.selectedSessionID = nil
        clearViewedSession(id)
        scheduleSave()
    }

    public func openSessionForReview(_ id: UUID) async {
        let completion = state.sessions.first(where: { $0.id == id })?.unreadCompletionTurnID
        await openSessionForReview(id, acknowledging: completion)
    }

    /// A notification may refer to an older turn or to an approval, not to the latest completion.
    public func openSessionForReview(_ id: UUID, acknowledging completion: UUID?) async {
        await select(id)
        // Do not acknowledge a newer completion that arrived during the history read.
        guard let completion, state.selectedSessionID == id, let viewed, !viewed.loading, viewed.loadError == nil,
              let index = state.sessions.firstIndex(where: { $0.id == id && $0.unreadCompletionTurnID == completion }) else { return }
        state.sessions[index].unreadCompletionTurnID = nil
        scheduleSave()
    }

    /// Clears the unread badge when the user directly interacts with the currently viewed session.
    public func acknowledgeUnreadCompletion(for id: UUID) {
        guard initialized, !deletingSessionIDs.contains(id),
              isReadyViewedSession(id),
              let index = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[index].unreadCompletionTurnID != nil else { return }
        state.sessions[index].unreadCompletionTurnID = nil
        scheduleSave()
    }

    private func isReadyViewedSession(_ id: UUID) -> Bool {
        state.selectedSessionID == id &&
            viewed?.id == id &&
            viewed?.loading == false &&
            viewed?.loadError == nil
    }

    private func isActivelyViewedInForeground(_ id: UUID) -> Bool {
        !isTaskPageVisible && isReadyViewedSession(id) && isForegroundWindowActive()
    }
    public func refreshHistory(_ id: UUID) async {
        recheckHandoffCleanup(id)
        guard let previous = state.sessions.first(where: { $0.id == id }) else { return }
        let view = presentation(id)
        guard let reference = state.sessions.first(where: { $0.id == id }),
              reference.segmentID == previous.segmentID, view.controller.connection == .disconnected else { return }
        view.loadError = nil
        view.executionIssue = isHandoffCleanupPending(for: id) ? Self.handoffCleanupIssue : Self.acpResumeIssue(for: reference)
        if let history {
            await readLocalHistory(reference, view: view, reader: history, earlier: false)
            return
        }
        let cached = reference.cachedHistoryItems ?? []
        if !cached.isEmpty {
            let notice = view.executionIssue == nil
                ? String(localized: "当前处于离线状态，展示缓存内容。", bundle: #bundle)
                : nil
            view.controller.showCachedHistory(
                cached,
                recordedTurns: reference.recordedTurns ?? [],
                recordedMessages: reference.recordedMessages ?? [],
                submissions: reference.submissions,
                notice: notice
            )
        } else if view.controller.showingCachedHistory {
            view.controller.showCachedHistory([])
        }
    }
    public func readEarlierHistory(_ id: UUID) async {
        guard let history, let reference = state.sessions.first(where: { $0.id == id }),
              let view = viewed, view.id == id, view.earlierHistoryAvailable,
              view.controller.connection == .disconnected, !view.loading else { return }
        await readLocalHistory(reference, view: view, reader: history, earlier: true)
    }

    private func readLocalHistory(_ reference: SessionReference, view: SessionPresentation, reader: any HistoryReader,
                                  earlier: Bool) async {
        let generation = UUID()
        view.readGeneration = generation
        view.loading = true
        defer { if view.readGeneration == generation { view.loading = false } }
        do { try await flushHistory() } catch { reportSaveFailure() }
        do {
            let window: WorkspaceHistoryWindow
            if earlier, var existing = view.historyWindow {
                try await existing.loadEarlier(from: reader)
                window = existing
            } else {
                window = try await WorkspaceHistoryWindow(reference: reference, reader: reader)
            }
            guard view.readGeneration == generation, view.controller.connection == .disconnected,
                  state.sessions.contains(where: { $0.id == reference.id && $0.segmentID == reference.segmentID }) else { return }
            let children = window.streams.compactMap { stream in stream.child.map { ($0, stream.messages) } }
            let root = window.streams.first { $0.segment.segmentID == reference.segmentID && $0.child == nil }
            view.controller.showCanonicalHistory(root?.messages ?? [], children: children, partial: window.streams.contains(where: \.partial))
            var frozenItems: [TranscriptItem] = []
            var frozenRows: [TranscriptDisplayRow] = []
            let segments = reference.frozenSegments ?? []
            for stream in window.streams where stream.child == nil && stream.segment.segmentID != reference.segmentID {
                let segmentID = stream.segment.segmentID
                let marker = segments.first { $0.id == segmentID }?.incomingHandoff.flatMap { $0.delivered ? Self.handoffMarker($0) : nil }
                let snapshot = SessionHistorySnapshot(messages: stream.messages, coverage: stream.partial ? .partial : .available)
                let timeline = snapshot.timeline(frozenSegmentID: segmentID)
                for (row, message) in zip(timeline.items, stream.messages) {
                    row.tool = view.controller.canonicalTool(row.tool, for: message)
                }
                if let marker { frozenItems.append(marker) }
                frozenItems.append(contentsOf: timeline.items)
                frozenRows.append(contentsOf: TranscriptDisplayRow.placingHandoff(marker, in: timeline.rows))
            }
            view.setFrozenTranscript(frozenItems, rows: frozenRows, segmentIDs: segments.map(\.id))
            view.historyWindow = window
            view.earlierHistoryAvailable = window.streams.contains(where: \.hasMore)
            view.loadError = nil
        } catch {
            if view.readGeneration == generation {
                view.loadError = String(localized: "无法读取这一段已保存的会话历史。", bundle: #bundle)
            }
        }
    }

    public func refreshWorkspaceHistory() async {
        if let id = state.selectedSessionID { await refreshHistory(id) }
    }
    public nonisolated static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    @discardableResult public func chooseWorkingDirectory(worktree: String?, for id: UUID) async -> Bool {
        guard !isOperating(on: id), storageError == nil,
              let initial = state.sessions.first(where: { $0.id == id && $0.archivedAt == nil }),
              let project = state.projects.first(where: { $0.id == initial.projectID }) else { return false }
        let source = presentation(id)
        source.executionError = nil
        let path = worktree.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        let target = path ?? project.path
        sessionOperations.insert(id)
        defer { endOperation(id) }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target, isDirectory: &directory), directory.boolValue else {
            source.executionError = String(localized: "工作目录不可用：\(target)", bundle: #bundle)
            return false
        }
        if let path, !(await validateWorktree(project.path, path)) {
            source.executionError = String(localized: "工作树不可用：\(path)", bundle: #bundle)
            return false
        }
        guard !isShuttingDown,
              let reference = state.sessions.first(where: { $0.id == id }) else { return false }
        if reference.worktreePath == path,
           URL(fileURLWithPath: reference.workingDirectory(in: project)).standardizedFileURL.path ==
            URL(fileURLWithPath: target).standardizedFileURL.path { return true }
        if reference.hasBoundRuntime {
            guard await waitForSessionDefaults(for: { defaultRuntimeID }),
                  storageError == nil, !isShuttingDown else { return false }
            guard let runtimeID = defaultRuntimeID else {
                source.executionError = String(localized: "请先在「设置 → 智能体」中添加或启用智能体。", bundle: #bundle)
                return false
            }
            var newSession = makeNewSession(in: project.id, runtimeID: runtimeID)
            newSession.worktreePath = path
            newSession.draft = source.controller.draft
            newSession.draftFiles = source.controller.draftFiles
            newSession.mode = source.controller.mode
            guard await saveSnapshot(applying: { $0.sessions.append(newSession) }) else { return false }
            if state.selectedSessionID == id { await select(newSession.id) }
            return true
        }

        if let controller = execution(for: id) {
            guard isIdle(controller), await closeExecution(id) else {
                source.executionError = controller.failure?.detail ?? String(localized: "请等待会话空闲后再更改工作目录。", bundle: #bundle)
                return false
            }
        }
        guard !isShuttingDown else { return false }
        return await saveSnapshot(applying: { snapshot in
            guard let index = snapshot.sessions.firstIndex(where: { $0.id == id }) else { return }
            snapshot.sessions[index].worktreePath = path
        })
    }

    /// Establish a supervised connection without changing the viewed session.
    @discardableResult public func activate(_ id: UUID) async -> Bool {
        guard initialized, !isOperating(on: id), storageError == nil,
              let reference = state.sessions.first(where: { $0.id == id }),
              reference.handoff?.delivered != false, reference.workContinuation?.delivered != false else { return false }
        sessionOperations.insert(id)
        presentations[id]?.handoffPreviewToken = nil
        defer { endOperation(id) }
        return await openExecution(id)
    }

    public func canActivateACPComposerControls(for id: UUID) -> Bool {
        guard initialized, !isShuttingDown, storageError == nil, !isOperating(on: id),
              isReadyViewedSession(id),
              let reference = state.sessions.first(where: { $0.id == id && $0.archivedAt == nil }),
              reference.isACPRuntime, isRuntimeAvailable(reference.runtimeID),
              !reference.hasBoundRuntime, reference.handoff == nil, reference.workContinuation?.delivered != false,
              !reference.submissions.contains(where: \.needsReview),
              let view = presentations[id], view.executionIssue == nil else { return false }
        return view.controller.canConnect
    }

    /// Discover this draft's Agent controls without sending a prompt or prompting for login.
    @discardableResult public func activateACPComposerControls(for id: UUID) async -> Bool {
        guard canActivateACPComposerControls(for: id) else { return false }
        sessionOperations.insert(id)
        defer { endOperation(id) }
        return await openExecution(id, purpose: .composerControls)
    }

    private func endOperation(_ id: UUID) {
        if presentations[id]?.controller.connection == .disconnected {
            activeExecutionIDs.remove(id)
            executionLaunches.removeValue(forKey: id)
        }
        sessionOperations.remove(id)
        finishRetirementWhenPossible(id)
    }

    private func canReclaimRuntime(_ controller: SessionController, for reference: SessionReference) -> Bool {
        guard controller.canReclaimIdleRuntime, reference.submissions.isEmpty else { return false }
        // Resume only when there is durable history, or nothing to resume yet.
        return !reference.hasNonResumableACPHistory &&
            (controller.transcript.isEmpty || (reference.resumableSession == true && reference.runtimeSessionID != nil))
    }

    public func canReleaseForTaskTools(_ reference: SessionReference) -> Bool {
        guard !isOperating(on: reference.id), let controller = execution(for: reference.id) else { return false }
        return canReclaimRuntime(controller, for: reference)
    }

    public func retireACPExecutions(for agents: Set<String>) {
        let ids = state.sessions.filter { agents.contains($0.runtimeID) && $0.isACPRuntime && activeExecutionIDs.contains($0.id) }.map(\.id)
        retireExecutions(ids)
    }

    public func retireACPExecutions(withRuntimeIDs ids: Set<UUID>) {
        let targets = executionIDs.filter { id in
            guard let instance = execution(for: id)?.runtimeInstanceID else { return false }
            return ids.contains(instance)
        }
        retireExecutions(targets)
    }

    private func retireExecutions(_ ids: [UUID]) {
        retiringExecutions.formUnion(ids)
        for id in ids { finishRetirementWhenPossible(id) }
    }

    public func retirementRequiresConfirmation(_ id: UUID) -> Bool {
        retiringExecutions.contains(id) && archiveRequiresConfirmation(id)
    }

    public func confirmRetirement(_ id: UUID) async {
        guard retirementRequiresConfirmation(id), !isOperating(on: id) else { return }
        _ = await disconnect(id)
    }

    private func finishRetirementWhenPossible(_ id: UUID) {
        guard retiringExecutions.contains(id) else { return }
        guard let controller = execution(for: id) else { retiringExecutions.remove(id); return }
        guard !isOperating(on: id), retirementTasks[id] == nil,
              let reference = state.sessions.first(where: { $0.id == id }),
              canReclaimRuntime(controller, for: reference) else { return }
        retirementTasks[id] = Task { [weak self] in
            guard let self else { return }
            defer { self.retirementTasks[id] = nil }
            guard self.retiringExecutions.contains(id), !self.isOperating(on: id),
                  let active = self.execution(for: id), self.canReclaimRuntime(active, for: reference) else { return }
            _ = await self.disconnect(id)
        }
    }

    private func matchesLaunchConfiguration(_ id: UUID, directory: String) -> Bool {
        executionLaunches[id]?.canonicalDirectory == Self.canonicalPath(directory)
    }

    private func validatedExecutionDirectory(for reference: SessionReference, in project: ProjectRecord,
                                             view: SessionPresentation) async -> String? {
        let directoryPath = reference.workingDirectory(in: project)
        if reference.worktreePath == nil, Self.canonicalPath(directoryPath) != Self.canonicalPath(project.path) {
            view.executionError = String(localized: "历史工作目录与当前位置不同。旧会话可只读查看；请在当前位置新建会话。", bundle: #bundle)
            return nil
        }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directoryPath, isDirectory: &directory), directory.boolValue else {
            view.executionError = String(localized: "工作目录不可用：\(directoryPath)", bundle: #bundle)
            return nil
        }
        if let path = reference.worktreePath {
            let registeredPath = URL(fileURLWithPath: path).standardizedFileURL.path
            guard URL(fileURLWithPath: directoryPath).standardizedFileURL.path == registeredPath,
                  await validateWorktree(project.path, directoryPath) else {
                view.executionError = String(localized: "工作树不可用：\(path)", bundle: #bundle)
                return nil
            }
        }
        return directoryPath
    }

    private enum ExecutionPurpose { case execution, history, composerControls }

    private func openExecution(_ id: UUID, purpose: ExecutionPurpose = .execution) async -> Bool {
        recheckHandoffCleanup(id)
        guard let reference = state.sessions.first(where: { $0.id == id && $0.archivedAt == nil }),
              let project = state.projects.first(where: { $0.id == reference.projectID }) else { return false }
        let view = presentation(id)
        view.executionError = nil
        if retiringExecutions.contains(id), execution(for: id) != nil {
            view.executionError = String(localized: "ACP 智能体配置已经更改，请等待会话释放后重试。", bundle: #bundle)
            return false
        }
        guard !isHandoffCleanupPending(for: id) else {
            view.executionIssue = Self.handoffCleanupIssue
            return false
        }
        guard let directoryPath = await validatedExecutionDirectory(for: reference, in: project, view: view),
              !isShuttingDown else { return false }

        let active = execution(for: id)
        if let controller = active {
            if matchesLaunchConfiguration(id, directory: directoryPath) || controller.phase.isActive || !controller.queue.isEmpty {
                if controller.isPreparingACPComposerControls {
                    guard purpose == .execution else { return true }
                    guard matchesLaunchConfiguration(id, directory: directoryPath), isIdle(controller),
                          await applyInitialExecutionConfiguration(reference, to: view, afterDiscovery: true) else { return false }
                    return await persistExecution(id)
                }
                if isIdle(controller), let desired = reference.pendingSelection { return await applySelection(desired, to: id) }
                return true
            }
        }
        if let issue = Self.acpResumeIssue(for: reference) {
            view.executionIssue = issue
            return false
        }
        if let controller = active {
            guard controller.connection != .blocked, controller.phase != .uncertain, !controller.commandPending,
                  controller.interactions.isEmpty, !controller.replying,
                  await closeExecution(id) else {
                view.executionError = controller.failure?.detail ?? String(localized: "请先确认此会话的运行时已清理。", bundle: #bundle)
                return false
            }
        }

        guard !isShuttingDown else { return false }
        activeExecutionIDs.insert(id)
        await refreshHistory(id)
        guard isExecutable(view),
              let current = state.sessions.first(where: { $0.id == id }),
              let currentProject = state.projects.first(where: { $0.id == current.projectID }) else { return false }

        // Re-verify target directory and worktree ownership after async validation and history loading.
        var verifiedDirectory = current.workingDirectory(in: currentProject)
        var verifiedCanonical = Self.canonicalPath(verifiedDirectory)
        var verifiedDirFlag: ObjCBool = false
        guard verifiedCanonical == Self.canonicalPath(directoryPath),
              FileManager.default.fileExists(atPath: verifiedDirectory, isDirectory: &verifiedDirFlag), verifiedDirFlag.boolValue else {
            view.executionError = String(localized: "工作目录不可用：\(verifiedDirectory)", bundle: #bundle)
            return false
        }
        if current.worktreePath == nil, verifiedCanonical != Self.canonicalPath(currentProject.path) {
            view.executionError = String(localized: "历史工作目录与当前位置不同。旧会话可只读查看；请在当前位置新建会话。", bundle: #bundle)
            return false
        }
        if let path = current.worktreePath {
            guard verifiedCanonical == URL(fileURLWithPath: verifiedDirectory).standardizedFileURL.path,
                  await validateWorktree(currentProject.path, verifiedDirectory) else {
                view.executionError = String(localized: "工作树不可用：\(verifiedDirectory)", bundle: #bundle)
                return false
            }
            guard !isShuttingDown,
                  let recheckedSession = state.sessions.first(where: { $0.id == id }),
                  let recheckedProject = state.projects.first(where: { $0.id == recheckedSession.projectID }) else { return false }
            verifiedDirectory = recheckedSession.workingDirectory(in: recheckedProject)
            verifiedCanonical = Self.canonicalPath(verifiedDirectory)
            var recheckedDirFlag: ObjCBool = false
            guard recheckedSession.worktreePath == path,
                  verifiedCanonical == Self.canonicalPath(directoryPath),
                  verifiedCanonical == URL(fileURLWithPath: verifiedDirectory).standardizedFileURL.path,
                  FileManager.default.fileExists(atPath: verifiedDirectory, isDirectory: &recheckedDirFlag), recheckedDirFlag.boolValue else {
                view.executionError = String(localized: "工作树不可用：\(verifiedDirectory)", bundle: #bundle)
                return false
            }
        }

        let launch = WorkspaceRuntimeLaunch(
            workingDirectory: verifiedDirectory,
            canonicalDirectory: verifiedCanonical,
            handoffCleanupID: current.isACPRuntime && current.awaitingFirstDelivery ? UUID() : nil,
            isWorkExecution: purpose == .execution
        )
        executionLaunches[id] = launch
        view.controller.reconnectingACPHistory = current.isACPRuntime && current.runtimeSessionID != nil
        let runtime = runtimeFactory(currentProject, current, launch)
        var openingPrepared = false
        defer {
            if purpose == .execution && !openingPrepared { workOpeningFinished?(current, runtime.instanceID, false) }
        }
        let scope = HistorySegment(sessionID: id, segmentID: current.segmentID)
        let binding = historyWriter.map { WorkspaceHistoryWriter.Binding(segment: scope, runtimeID: current.runtimeID, writer: $0) }
        view.verifiedHistoryInstance = nil
        view.replayRead?.cancel()
        view.replayRead = nil
        view.replayRevision = nil
        if let binding {
            view.controller.onHistoryChange = { [weak self, weak view] child, messages, turns, replay, partial in
                var change = WorkspaceHistoryWriter.Change(child: child, messages: messages, turns: turns,
                                                          replay: replay, partial: partial)
                for index in change.messages.indices where !change.messages[index].files.isEmpty {
                    change.messages[index].projectDirectory = URL(fileURLWithPath: currentProject.path)
                    change.messages[index].worktreeDirectory = URL(fileURLWithPath: launch.canonicalDirectory)
                }
                binding.observe(change)
                if replay, let self, let view {
                    view.replayRevision = UUID()
                    if view.verifiedHistoryInstance != nil, view.replayRead == nil {
                        Task { _ = await self.applyCommittedReplay(view, scope: scope) }
                    }
                }
            }
        }
        await view.controller.connect(
            runtime,
            recordedTurns: current.recordedTurns ?? [],
            recordedMessages: current.recordedMessages ?? [],
            historyOnly: purpose != .execution,
            composerControlsOnly: purpose == .composerControls
        )
        guard view.controller.connection == .connected else {
            view.controller.onHistoryChange = nil
            view.executionError = view.controller.failure?.detail ?? String(localized: "连接失败。", bundle: #bundle)
            return false
        }
        if let expected = current.runtimeSessionID, !sameRemoteSessionID(view.controller.session?.id, expected) {
            view.controller.onHistoryChange = nil
            view.executionError = String(localized: "执行会话标识与历史绑定不一致，没有发送任务。", bundle: #bundle)
            _ = await closeExecution(id, force: await view.controller.sharedConnectionImpact() == nil)
            return false
        }
        if let remoteID = view.controller.session?.id {
            binding?.bind(to: remoteID)
            view.verifiedHistoryInstance = runtime.instanceID
            view.controller.bindCanonicalChildren(segment: scope, runtimeID: current.runtimeID, remoteID: remoteID)
        }
        await view.controller.reconcileLoadedSessionHistory()
        guard await applyCommittedReplay(view, scope: scope) else { return false }
        switch purpose {
        case .history: return true
        case .composerControls: return await persistExecution(id)
        case .execution:
            guard await applyInitialExecutionConfiguration(current, to: view), await persistExecution(id) else { return false }
            openingPrepared = true
            return true
        }
    }

    private func applyCommittedReplay(_ view: SessionPresentation, scope: HistorySegment) async -> Bool {
        let controller = view.controller
        guard view.replayRevision != nil, let reader = history,
              let instance = view.verifiedHistoryInstance, controller.runtimeInstanceID == instance else { return true }
        if let read = view.replayRead { return await read.value }
        let read = Task { @MainActor in
            defer { if view.verifiedHistoryInstance == instance { view.replayRead = nil } }
            while let revision = view.replayRevision {
                do { try await flushHistory() } catch { reportSaveFailure(); return false }
                guard let reference = state.sessions.first(where: { $0.id == scope.sessionID && $0.segmentID == scope.segmentID })
                else { return false }
                do {
                    let window = try await WorkspaceHistoryWindow(reference: reference, reader: reader, retaining: view.historyWindow)
                    guard !Task.isCancelled, view.verifiedHistoryInstance == instance, controller.runtimeInstanceID == instance,
                          state.sessions.contains(where: { $0.id == scope.sessionID && $0.segmentID == scope.segmentID })
                    else { return false }
                    // A new replay may have arrived while these pages were being read.
                    guard view.replayRevision == revision else { continue }
                    view.historyWindow = window
                    view.earlierHistoryAvailable = window.streams.contains(where: \.hasMore)
                    controller.setCanonicalChildren(window.streams.compactMap { stream in stream.child.map { ($0, stream.messages) } })
                    let root = window.streams.first { $0.segment == scope && $0.child == nil }
                    controller.applyCanonicalReplay(root?.messages ?? [], partial: window.streams.contains(where: \.partial))
                    view.replayRevision = nil
                } catch {
                    view.loadError = String(localized: "无法读取这一段已保存的会话历史。", bundle: #bundle)
                    return false
                }
            }
            return true
        }
        view.replayRead = read
        return await read.value
    }

    private func applyInitialExecutionConfiguration(_ current: SessionReference, to view: SessionPresentation,
                                                    afterDiscovery: Bool = false) async -> Bool {
        let id = current.id
        if current.isACPRuntime,
           let desiredMode = current.runtimeModeID,
           !RuntimeConfigurationID.matches(view.controller.session?.modeID, desiredMode),
           view.controller.supportsModeSelection,
           view.controller.session?.availableModes.isEmpty == true ||
               view.controller.session?.availableModes.contains(where: { RuntimeConfigurationID.matches($0.id, desiredMode) }) == true {
            let applied = await view.controller.setRuntimeMode(desiredMode)
            if afterDiscovery, !applied {
                view.executionError = view.controller.failure?.detail ?? String(localized: "模式切换暂时无法应用。", bundle: #bundle)
                return false
            }
        }
        if let pending = current.pendingSelection { return await applySelection(pending, to: id) }
        if let saved = current.selection, !matchesSelection(saved, session: view.controller.session) {
            if !current.isACPRuntime { return await applySelection(saved, to: id) }
            if view.controller.session?.capabilities.contains(.modelConfiguration) == true,
               let available = try? await view.controller.configurationOptions(),
               available.models.contains(where: { $0.identity == saved.modelIdentity }) {
                let modelOnly = RuntimeSelection(provider: saved.provider, modelID: saved.modelID)
                let changingModel = !matchesSelection(modelOnly, session: view.controller.session)
                if changingModel, !(await applySelection(modelOnly, to: id)) { return false }
                if let thinking = saved.thinking, matchesSelection(modelOnly, session: view.controller.session),
                   !matchesSelection(saved, session: view.controller.session) {
                    // The advertised reasoning levels can change when the Agent selects the saved model.
                    let levels = changingModel ? (try? await view.controller.thinkingLevels()) : available.thinkingLevels
                    if levels?.contains(where: { RuntimeConfigurationID.matches($0, thinking) }) == true { return await applySelection(saved, to: id) }
                }
            }
        }
        return true
    }

    private func persistExecution(_ id: UUID) async -> Bool {
        synchronize(id)
        guard await flush() else { _ = await closeExecution(id); return false }
        return true
    }

    private func isIdle(_ controller: SessionController) -> Bool {
        controller.connection == .connected && controller.phase == .idle &&
            controller.queueIsKnown && controller.queue.isEmpty && controller.interactions.isEmpty &&
            !controller.commandPending && !controller.replying
    }

    private func isExecutable(_ view: SessionPresentation) -> Bool {
        guard !view.loading, view.loadError == nil, view.executionIssue == nil else {
            view.executionError = view.loadError ?? view.executionIssue
            return false
        }
        return true
    }

    private static func acpResumeIssue(for reference: SessionReference) -> String? {
        if reference.remoteHistoryDeleted == true {
            return String(localized: "Agent 历史已删除。原有记录可只读查看。", bundle: #bundle)
        }
        guard reference.hasNonResumableACPHistory else { return nil }
        return String(localized: "该 ACP 会话无法恢复。请新建会话继续，原有历史可只读查看。", bundle: #bundle)
    }

    private static var handoffCleanupIssue: String {
        String(localized: "请先确认此会话的运行时已清理。", bundle: #bundle)
    }

    public func isHandoffCleanupPending(for id: UUID) -> Bool {
        execution(for: id) == nil &&
            state.sessions.first(where: { $0.id == id })?.requiresHandoffCleanupConfirmation == true
    }

    @discardableResult private func reconcileHandoffCleanup(at index: Int) -> Bool {
        guard let cleanupID = state.sessions[index].handoffCleanupID, verifyHandoffCleanup(cleanupID) else { return false }
        state.sessions[index].handoffCleanupID = nil
        state.sessions[index].releaseUnacceptedACPBinding()
        return true
    }

    private func recheckHandoffCleanup(_ id: UUID) {
        guard isHandoffCleanupPending(for: id),
              let index = state.sessions.firstIndex(where: { $0.id == id }),
              reconcileHandoffCleanup(at: index) else { return }
        presentations[id]?.executionIssue = Self.acpResumeIssue(for: state.sessions[index])
        scheduleSave()
    }

    public func approvalTimeoutRecovery(for id: UUID) -> ApprovalTimeoutRecovery? {
        guard initialized, storageError == nil, !isOperating(on: id), isReadyViewedSession(id),
              viewed?.executionIssue == nil, !retiringExecutions.contains(id),
              let reference = selected, reference.isACPRuntime, reference.archivedAt == nil,
              reference.remoteHistoryDeleted != true, reference.pendingSelection == nil,
              reference.handoff?.delivered != false,
              !reference.submissions.contains(where: { $0.needsReview || $0.delivery == .pending }),
              let controller = execution(for: id), let recovery = controller.approvalTimeoutRecovery,
              let directory = workingDirectory(for: id), matchesLaunchConfiguration(id, directory: directory) else { return nil }
        return recovery
    }

    public func continueAfterApprovalTimeout(_ recovery: ApprovalTimeoutRecovery, in id: UUID) async {
        guard approvalTimeoutRecovery(for: id) == recovery, let controller = execution(for: id),
              let view = viewed, let reference = selected,
              let project = state.projects.first(where: { $0.id == reference.projectID }) else { return }
        sessionOperations.insert(id)
        defer { endOperation(id) }
        view.executionError = nil
        guard let directory = await validatedExecutionDirectory(for: reference, in: project, view: view) else { return }

        func targetIsCurrent() -> Bool {
            guard !isShuttingDown, storageError == nil, !retiringExecutions.contains(id), isReadyViewedSession(id),
                  execution(for: id) === controller, let current = selected, current.projectID == project.id,
                  current.pendingSelection == nil, current.worktreePath == reference.worktreePath,
                  !current.submissions.contains(where: \.needsReview),
                  let currentProject = state.projects.first(where: { $0.id == project.id }),
                  currentProject.path == project.path,
                  current.workingDirectory(in: currentProject) == directory,
                  matchesLaunchConfiguration(id, directory: directory) else { return false }
            var exists: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &exists), exists.boolValue else {
                view.executionError = String(localized: "工作目录不可用：\(directory)", bundle: #bundle)
                return false
            }
            return true
        }

        guard targetIsCurrent(), controller.approvalTimeoutRecovery == recovery else { return }
        acknowledgeUnreadCompletion(for: id)
        let text = String(localized: "请从审批超时中断处继续任务。先核对已完成的工作与当前状态，再处理剩余事项。需要审批时，请重新发起审批。", bundle: #bundle)
        await submit(.init(text: text, mode: .followUp), to: controller, in: id, continuingAfter: recovery, canSendRecovery: {
            if let worktree = reference.worktreePath {
                guard targetIsCurrent() else { return false }
                guard await self.validateWorktree(project.path, directory) else {
                    if targetIsCurrent() {
                        view.executionError = String(localized: "工作树不可用：\(worktree)", bundle: #bundle)
                    }
                    return false
                }
            }
            return targetIsCurrent()
        })
    }

    /// A user-approved semantic intent can use only its original connected, idle work instance.
    public func sendGuidance(_ id: UUID, instance: UUID, prompt: UserPrompt,
                             isValid: @escaping @MainActor () -> Bool) async -> DeliveryState {
        guard initialized, !isOperating(on: id), let controller = execution(for: id),
              controller.canReclaimIdleRuntime, prompt.files.isEmpty, prompt.handoffContext == nil else { return .rejected }
        func matches() -> Bool {
            guard !isShuttingDown, storageError == nil, controller.runtimeInstanceID == instance,
                  execution(for: id) === controller, controller.connection == .connected,
                  let session = state.sessions.first(where: { $0.id == id }), session.archivedAt == nil,
                  session.remoteHistoryDeleted != true, session.pendingSelection == nil,
                  session.handoff?.delivered != false, session.workContinuation?.delivered != false, !session.submissions.contains(where: \.needsReview) else { return false }
            return isValid()
        }
        guard matches() else { return .rejected }
        sessionOperations.insert(id)
        defer { endOperation(id) }
        return await controller.send(prompt, continuingAfter: nil, guidanceCheck: matches)
    }

    public func send(_ id: UUID, submitted: UserPrompt? = nil,
                     canResumeAfterAuthentication: (@MainActor () -> Bool)? = nil,
                     authenticationRequiredBeforeSubmission: (() -> Void)? = nil) async {
        guard initialized, !isOperating(on: id), storageError == nil,
              let reference = state.sessions.first(where: { $0.id == id && $0.archivedAt == nil }) else { return }
        let view = presentation(id)
        guard !reference.submissions.contains(where: \.needsReview),
              reference.handoff?.delivered != false || reference.handoff?.firstSubmissionID == nil,
              reference.workContinuation?.delivered != false || reference.workContinuation?.submissionID == nil else {
            view.executionError = String(localized: "该会话有未核实的发送记录。请先核对执行结果，避免重复操作。", bundle: #bundle)
            return
        }
        if let active = execution(for: id), active.connection == .connected, active.phase.isActive, !active.supportsQueuedPrompts {
            return
        }
        if let active = execution(for: id), reference.pendingSelection != nil, active.phase.isActive || !active.queue.isEmpty {
            view.executionError = String(localized: "当前任务及队列完成后才能使用待应用模型，草稿已保留。", bundle: #bundle)
            return
        }
        let submitted = submitted ?? view.controller.draftPrompt
        guard submitted.hasContent else { return }
        acknowledgeUnreadCompletion(for: id)
        sessionOperations.insert(id)
        view.handoffPreviewToken = nil
        let sendingHandoff = reference.handoff?.delivered == false
        if sendingHandoff { view.setSubmittingHandoff(true) }
        defer {
            if sendingHandoff { view.setSubmittingHandoff(false) }
            endOperation(id)
        }
        let continuation = reference.workContinuation.flatMap { $0.delivered ? nil : $0 }
        var reviewed: String?
        if let continuation {
            do { reviewed = try await confirmedContinuation(continuation, submissionID: nil) }
            catch { view.executionError = error.localizedDescription; return }
        }
        guard await openExecution(id), !isShuttingDown, let controller = execution(for: id) else {
            if !isShuttingDown, !Task.isCancelled, view.controller.failure?.kind == .authentication {
                authenticationRequiredBeforeSubmission?()
            }
            if !isShuttingDown, let handoff = reference.handoff, !handoff.delivered,
               let index = state.sessions.firstIndex(where: { $0.id == id && $0.handoff?.id == handoff.id }),
               state.sessions[index].handoff?.firstSubmissionID == nil {
                state.sessions[index].handoff?.lastSubmissionRejected = true
                scheduleSave()
            }
            return
        }
        if let canResumeAfterAuthentication, (Task.isCancelled || !canResumeAfterAuthentication()) { return }
        var context = reference.handoff.flatMap { $0.delivered ? nil : $0.context }
        var finalCheck: (@MainActor () async -> Bool)?
        if let continuation, let reviewed {
            do {
                guard try await confirmedContinuation(continuation, submissionID: nil) == reviewed else { throw WorkContinuationError.stale }
            } catch { view.executionError = error.localizedDescription; return }
            context = reviewed
            view.continuationSubmissionID = submitted.id
            finalCheck = {
                do {
                    guard try await self.confirmedContinuation(continuation, submissionID: submitted.id) == reviewed else {
                        throw WorkContinuationError.stale
                    }
                    return true
                } catch { view.executionError = error.localizedDescription; return false }
            }
        }
        defer { view.continuationSubmissionID = nil }
        let message = UserPrompt(id: submitted.id, text: submitted.text, mode: submitted.mode,
                                 files: submitted.files, handoffContext: context)
        await submit(message, to: controller, in: id, canResumeAfterAuthentication: canResumeAfterAuthentication, continuationCheck: finalCheck)
    }

    private func submit(_ prompt: UserPrompt, to controller: SessionController, in id: UUID,
                        continuingAfter recovery: ApprovalTimeoutRecovery? = nil,
                        canResumeAfterAuthentication: (@MainActor () -> Bool)? = nil,
                        canSendRecovery: (@MainActor () async -> Bool)? = nil,
                        continuationCheck: (@MainActor () async -> Bool)? = nil) async {
        await controller.send(prompt, continuingAfter: recovery, canSendRecovery: canSendRecovery,
                              canResumeAfterAuthentication: canResumeAfterAuthentication, continuationCheck: continuationCheck)
        synchronize(id)
        _ = await flush()
    }

    private func closeExecution(_ id: UUID, force: Bool = false) async -> Bool {
        guard let controller = execution(for: id) else {
            recheckHandoffCleanup(id)
            return !isHandoffCleanupPending(for: id)
        }
        guard await controller.disconnect(force: force) else { return false }
        controller.onHistoryChange = nil
        presentations[id]?.verifiedHistoryInstance = nil
        activeExecutionIDs.remove(id)
        executionLaunches.removeValue(forKey: id)
        retiringExecutions.remove(id)
        do { try await flushHistory() } catch { reportSaveFailure(); return false }
        return true
    }

    @discardableResult public func disconnect(_ id: UUID, force: Bool = false) async -> Bool {
        guard !sessionOperations.contains(id), !deletingSessionIDs.contains(id) else { return false }
        sessionOperations.insert(id)
        defer { endOperation(id) }
        let closed = await closeExecution(id, force: force)
        let saved = await flush()
        return closed && saved
    }

    public func stop(_ id: UUID) async {
        guard canStop(id), let controller = execution(for: id) else { return }
        await controller.stop()
        _ = await flush()
    }

    public func stopViewedSession() async {
        guard let id = state.selectedSessionID else { return }
        await stop(id)
    }

    public func canStop(_ id: UUID) -> Bool {
        guard !isShuttingDown, let controller = execution(for: id) else { return false }
        return controller.canStop && (!sessionOperations.contains(id) || !controller.interactions.isEmpty)
    }

    public func beginShutdown() {
        isShuttingDown = true
        for task in titleGenerationTasks.values { task.cancel() }
    }
    public func cancelShutdown() {
        isShuttingDown = false
        for id in retiringExecutions { finishRetirementWhenPossible(id) }
    }

    public func disconnectAll(force: Bool = false) async -> Bool {
        if isShuttingDown {
            for task in Array(titleGenerationTasks.values) { await task.value }
        }
        var clean = true
        for id in executionIDs {
            if !(await disconnect(id, force: force)) { clean = false }
        }
        let saved = await flush()
        return clean && saved && sessionOperations.isEmpty && activeExecutionIDs.isEmpty && executionLaunches.isEmpty
    }

    public func reviewSubmission(_ submissionID: UUID, in id: UUID) async {
        guard !isOperating(on: id), let i = state.sessions.firstIndex(where: { $0.id == id }),
              let j = state.sessions[i].submissions.firstIndex(where: { $0.id == submissionID }) else { return }
        state.sessions[i].submissions[j].needsReview = false; _ = await flush()
    }

    public func confirmHandoffDelivery(_ submissionID: UUID, in id: UUID) async {
        guard !isOperating(on: id), storageError == nil,
              let i = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[i].isPendingHandoffSubmission(submissionID),
              let submission = state.sessions[i].submissions.first(where: { $0.id == submissionID && $0.delivery == .unknown }),
              presentation(id).controller.canReviewHandoffSubmission(submissionID) else { return }
        sessionOperations.insert(id)
        defer { endOperation(id) }
        guard await saveSnapshot(applying: { snapshot in
            guard let index = snapshot.sessions.firstIndex(where: { $0.id == id }) else { return }
            let targetModel = snapshot.sessions[index].recordedTurns?.first?.model
                ?? SessionTurnModel(self.presentations[id]?.controller.session)
            if snapshot.sessions[index].workContinuation?.submissionID == submissionID { snapshot.sessions[index].workContinuation?.delivered = true }
            snapshot.sessions[index].handoff?.delivered = true
            snapshot.sessions[index].handoff?.targetModel = targetModel
            var messages = snapshot.sessions[index].recordedMessages ?? []
            if !messages.contains(where: { $0.id == submissionID }) {
                messages.append(.init(id: submissionID, text: submission.text, files: submission.files,
                                      sentAt: submission.sentAt, handoffContext: snapshot.sessions[index].handoff?.context))
                snapshot.sessions[index].recordedMessages = messages
            }
            snapshot.sessions[index].submissions.removeAll { $0.id == submissionID }
        }) else { return }
        presentations[id]?.controller.finishHandoffSubmissionReview(submissionID, delivery: .accepted)
        if let confirmed = state.sessions.first(where: { $0.id == id })?.handoff {
            presentations[id]?.activeHandoffMarker = Self.handoffMarker(confirmed)
        }
    }
    public func restoreReviewedSubmission(_ submissionID: UUID, in id: UUID) async {
        func reviewedSubmission(in reference: SessionReference) -> Int? {
            reference.submissions.firstIndex { $0.id == submissionID && $0.delivery == .unknown && !$0.needsReview }
        }
        guard !isOperating(on: id), storageError == nil else { return }
        recheckHandoffCleanup(id)
        guard !isHandoffCleanupPending(for: id),
              let reference = state.sessions.first(where: { $0.id == id }), reviewedSubmission(in: reference) != nil else { return }
        let view = presentation(id)
        let isFirstHandoff = reference.isFirstHandoffSubmission(submissionID)
        if isFirstHandoff {
            guard reference.isPendingHandoffSubmission(submissionID), view.controller.canReviewHandoffSubmission(submissionID) else { return }
        }
        sessionOperations.insert(id)
        defer { endOperation(id) }
        let needsFreshACP = isFirstHandoff && reference.isACPRuntime && reference.runtimeSessionID != nil && reference.resumableSession != true
        if needsFreshACP {
            let closed = if execution(for: id) != nil {
                await closeExecution(id, force: await view.controller.sharedConnectionImpact() == nil)
            } else {
                await view.controller.disconnect(force: await view.controller.sharedConnectionImpact() == nil)
            }
            guard closed else {
                view.executionError = view.controller.failure?.detail ?? String(localized: "请先确认此会话的运行时已清理。", bundle: #bundle)
                return
            }
        }
        guard let i = state.sessions.firstIndex(where: { $0.id == id }), let j = reviewedSubmission(in: state.sessions[i]),
              !isFirstHandoff || (state.sessions[i].isPendingHandoffSubmission(submissionID) && view.controller.canReviewHandoffSubmission(submissionID)) else { return }
        let submission = state.sessions[i].submissions.remove(at: j)
        if isFirstHandoff {
            state.sessions[i].discardUnacceptedHandoffSubmission(submissionID)
            view.controller.finishHandoffSubmissionReview(submissionID, delivery: .rejected)
        }
        if needsFreshACP {
            state.sessions[i].runtimeSessionID = nil
            state.sessions[i].clearAgentSessionInfo()
            state.sessions[i].resumableSession = nil
            state.sessions[i].canDeleteRemoteHistory = nil
            state.sessions[i].cachedHistoryItems = nil
            state.sessions[i].recordedTurns = nil
            view.executionIssue = nil
            view.executionError = nil
            view.controller.resetForHandoff(to: state.sessions[i].segmentID)
        }
        view.controller.mergeIntoDraft(.init(id: submission.id, text: submission.text,
                                             mode: submission.mode, files: submission.files ?? []))
        _ = await flush()
    }
    public func canConfigureSession(for id: UUID) -> Bool {
        guard !isOperating(on: id), storageError == nil,
              state.sessions.contains(where: { $0.id == id && $0.archivedAt == nil }) else { return false }
        guard let active = execution(for: id) else { return true }
        return !active.phase.isActive && !active.commandPending && active.queue.isEmpty && active.interactions.isEmpty
    }

    public func handoffBlockReason(for id: UUID) -> String? {
        guard initialized, storageError == nil, !isOperating(on: id),
              presentations[id]?.loading != true,
              let reference = state.sessions.first(where: { $0.id == id && $0.archivedAt == nil }),
              reference.hasBoundRuntime else {
            return String(localized: "当前无法切换智能体。", bundle: #bundle)
        }
        if reference.submissions.contains(where: \.needsReview) ||
            (reference.handoff?.delivered == false && reference.handoff?.firstSubmissionID != nil) ||
            (reference.workContinuation?.delivered == false && reference.workContinuation?.submissionID != nil) {
            return String(localized: "请先核对未确认的消息，再切换智能体。", bundle: #bundle)
        }
        if isHandoffCleanupPending(for: id) { return Self.handoffCleanupIssue }
        if let controller = presentations[id]?.controller,
           controller.connection != .disconnected && !controller.canReclaimIdleRuntime {
            return String(localized: "请等待当前运行、排队消息及审批全部结束后再切换。", bundle: #bundle)
        }
        return nil
    }

    public func continuationDirectory(projectID: UUID, sessionID: UUID? = nil) async throws -> String {
        guard let project = state.projects.first(where: { $0.id == projectID }) else { throw WorkContinuationError.missing }
        var path = project.path
        if let sessionID {
            guard let ref = state.sessions.first(where: { $0.id == sessionID && $0.projectID == projectID && $0.archivedAt == nil }),
                  let validated = await validatedExecutionDirectory(for: ref, in: project, view: presentation(sessionID)) else {
                throw WorkContinuationError.directory
            }
            path = validated
        }
        guard let directory = await Self.reviewableACPDirectories([path])?.first,
              state.projects.contains(where: { $0.id == projectID && $0.path == project.path }),
              sessionID.map({ workingDirectory(for: $0) == path }) ?? true else { throw WorkContinuationError.directory }
        return Self.canonicalPath(directory)
    }

    public func confirmedWorkHead(_ candidate: String?, in directory: String) async throws -> String? {
        guard let candidate, [40, 64].contains(candidate.utf8.count),
              candidate.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { return nil }
        guard let head = await inspectWorkHead(directory), head.lowercased() == candidate.lowercased() else {
            throw WorkContinuationError.candidate
        }
        return head.lowercased()
    }

    private func continuationText(_ materials: WorkContinuationSelection, using domain: any TaskWorkspace) async throws -> String {
        guard let snapshot = try await domain.continuitySnapshot(materials.target, directory: materials.directory,
                                                                  access: .init(userIn: materials.target.projectID)),
              snapshot.revision == materials.revision else { throw WorkContinuationError.stale }
        let text = try await materials.rendered(snapshot: snapshot, using: domain)
        let checked = try await confirmedWorkHead(snapshot.candidate, in: materials.directory)
        guard checked == materials.confirmedHead else { throw WorkContinuationError.candidate }
        return text
    }

    public func createContinuationSession(_ materials: WorkContinuationSelection, runtimeID: String,
                                          isCurrent: @MainActor () -> Bool = { true }) async throws -> UUID {
        guard await waitForSessionDefaults(for: { runtimeID }), canManageProjects, let tasks else { throw WorkContinuationError.busy }
        let projectID = materials.target.projectID
        guard let project = state.projects.first(where: { $0.id == projectID }) else { throw WorkContinuationError.missing }
        var worktree: String?
        if Self.canonicalPath(project.path) != materials.directory {
            guard let source = state.sessions.first(where: { $0.projectID == projectID && $0.archivedAt == nil &&
                $0.worktreePath.map(Self.canonicalPath) == materials.directory }),
                  try await continuationDirectory(projectID: projectID, sessionID: source.id) == materials.directory else {
                throw WorkContinuationError.directory
            }
            worktree = materials.directory
        } else if try await continuationDirectory(projectID: projectID) != materials.directory {
            throw WorkContinuationError.directory
        }
        _ = try await continuationText(materials, using: tasks)
        var session = makeNewSession(in: projectID, runtimeID: runtimeID)
        session.worktreePath = worktree
        session.workContinuation = WorkContinuation(materials: materials, recipient: session.activeHistorySegment, runtimeID: runtimeID)
        guard await saveSnapshot(validating: {
            isCurrent() && !Task.isCancelled && self.canManageProjects && self.isRuntimeAvailable(runtimeID) &&
            self.state.projects.contains { $0.id == projectID && $0.path == project.path } &&
            (worktree == nil || self.state.sessions.contains { $0.projectID == projectID && $0.archivedAt == nil && $0.worktreePath.map(Self.canonicalPath) == worktree })
        }, applying: { $0.sessions.append(session) }) else { throw WorkContinuationError.storage }
        return session.id
    }

    public func updateContinuation(_ materials: WorkContinuationSelection?, replacing original: WorkContinuation,
                                   isCurrent: @MainActor () -> Bool = { true }) async throws {
        let id = original.recipient.sessionID
        guard let tasks, !isOperating(on: id), !original.delivered, original.submissionID == nil else { throw WorkContinuationError.busy }
        sessionOperations.insert(id)
        defer { endOperation(id) }
        if materials == nil {
            recheckHandoffCleanup(id)
            guard !isHandoffCleanupPending(for: id) else { throw WorkContinuationError.busy }
            if let ref = state.sessions.first(where: { $0.id == id }), ref.requiresHandoffCleanupConfirmation,
               let active = execution(for: id) {
                guard active.canReclaimIdleRuntime, await closeExecution(id) else { throw WorkContinuationError.busy }
            }
        }
        if let materials {
            guard materials.target == original.materials.target,
                  try await continuationDirectory(projectID: materials.target.projectID, sessionID: id) == materials.directory else {
                throw WorkContinuationError.directory
            }
            _ = try await continuationText(materials, using: tasks)
        }
        guard await saveSnapshot(validating: {
            guard isCurrent(), !Task.isCancelled, let ref = self.state.sessions.first(where: { $0.id == id }) else { return false }
            return ref.archivedAt == nil && ref.workContinuation == original && ref.activeHistorySegment == original.recipient &&
                   (materials == nil || (self.isRuntimeAvailable(original.runtimeID) && ref.runtimeID == original.runtimeID))
        }, applying: { snapshot in
            guard let index = snapshot.sessions.firstIndex(where: { $0.id == id }) else { return }
            snapshot.sessions[index].workContinuation = materials.map {
                WorkContinuation(materials: $0, recipient: original.recipient, runtimeID: original.runtimeID)
            }
        }) else { throw WorkContinuationError.stale }
    }

    private func confirmedContinuation(_ binding: WorkContinuation, submissionID: UUID?) async throws -> String {
        guard let tasks, !isShuttingDown, isRuntimeAvailable(binding.runtimeID) else { throw WorkContinuationError.missing }
        let id = binding.recipient.sessionID
        guard try await continuationDirectory(projectID: binding.materials.target.projectID, sessionID: id) == binding.materials.directory else {
            throw WorkContinuationError.directory
        }
        let text = try await continuationText(binding.materials, using: tasks)
        guard !isShuttingDown, isRuntimeAvailable(binding.runtimeID), !Task.isCancelled,
              let ref = state.sessions.first(where: { $0.id == id && $0.archivedAt == nil }),
              ref.activeHistorySegment == binding.recipient, ref.projectID == binding.materials.target.projectID,
              ref.runtimeID == binding.runtimeID, let current = ref.workContinuation, !current.delivered,
              current.materials == binding.materials, current.recipient == binding.recipient,
              current.runtimeID == binding.runtimeID, current.submissionID == submissionID,
              let project = state.projects.first(where: { $0.id == ref.projectID }),
              Self.canonicalPath(ref.workingDirectory(in: project)) == binding.materials.directory,
              executionLaunches[id] == nil || matchesLaunchConfiguration(id, directory: binding.materials.directory)
        else { throw WorkContinuationError.stale }
        return text
    }

    public func prepareHandoff(for id: UUID, localOnly: Bool = false) async throws -> SessionHandoffPreview {
        recheckHandoffCleanup(id)
        if let reason = handoffBlockReason(for: id) { throw RuntimeFailure(.setup, reason) }
        guard let reference = state.sessions.first(where: { $0.id == id }), let directory = workingDirectory(for: id) else {
            throw RuntimeFailure(.setup, String(localized: "当前无法切换智能体。", bundle: #bundle))
        }
        let view = presentation(id)
        let token = UUID()
        sessionOperations.insert(id)
        defer { endOperation(id) }
        if localOnly {
            try await flushHistory()
            let previous = reference.handoff.flatMap { $0.delivered ? nil : $0 }
            let scope = HistorySegment(sessionID: id, segmentID: previous?.source ?? reference.segmentID)
            let page = try await history?.historyTail(scope, childID: nil, before: nil, limit: 1)
            let coverage: SessionHistoryCoverage = page?.messages.isEmpty != false ? .unavailable :
                (page?.partial == true ? .partial : .available)
            // The handoff saves a segment reference. Historical bodies are only read by explicitly selected anchors.
            let metadata = SessionHistorySnapshot(messages: [], coverage: coverage)
            guard !Task.isCancelled, state.sessions.contains(where: { $0.id == id && $0.segmentID == reference.segmentID }) else {
                throw WorkContinuationError.stale
            }
            view.handoffPreviewToken = token
            return metadata.preview(source: reference.segmentID, agent: previous?.sourceAgent ?? runtimeDisplayName(for: reference.runtimeID),
                                    directory: directory, token: token, retainingHistory: previous == nil, fileHistory: [])
        }
        if let pending = reference.handoff, !pending.delivered {
            if let draft = pending.draft {
                let history = try? await savedHistory(sessionID: id, segmentID: pending.source)
                guard !Task.isCancelled else { throw CancellationError() }
                view.handoffPreviewToken = token
                return SessionHandoffPreview(sourceAgent: pending.sourceAgent, directory: directory,
                                             coverage: history?.coverage ?? .unavailable, draft: draft,
                                             excerpts: history?.handoffExcerpts ?? [], source: reference.segmentID,
                                             history: nil, token: token)
            }
            let snapshot = try await savedHistory(sessionID: id, segmentID: pending.source)
            let fileHistory = await handoffFileHistory(in: reference, including: nil)
            guard !Task.isCancelled else { throw CancellationError() }
            let preview = snapshot.preview(source: reference.segmentID, agent: pending.sourceAgent, directory: directory,
                                           token: token, retainingHistory: false, fileHistory: fileHistory)
            view.handoffPreviewToken = token
            return preview
        }

        let controller = view.controller
        try await flushHistory()
        let local = try await history?.historyTail(.init(sessionID: id, segmentID: reference.segmentID),
                                                   childID: nil, before: nil, limit: 1)
        let reloading = local?.messages.isEmpty != false && reference.isACPRuntime && controller.connection == .disconnected && reference.resumableSession == true &&
            reference.runtimeSessionID != nil && reference.remoteHistoryDeleted != true && isRuntimeAvailable(reference.runtimeID)
        if reloading { _ = await openExecution(id, purpose: .history) }
        try await flushHistory()
        var snapshot = try await savedHistory(sessionID: id, segmentID: reference.segmentID)
        if reloading, controller.connection != .disconnected {
            guard controller.connection == .connected, isIdle(controller), await closeExecution(id) else {
                throw RuntimeFailure(.connection, controller.failure?.detail ?? String(localized: "请先确认此会话的运行时已清理。", bundle: #bundle))
            }
        }
        let storedTurns = state.sessions.first(where: { $0.id == id })?.recordedTurns ?? []
        snapshot.fileChangeRecords = snapshot.fileRecords(including: storedTurns)
        let fileHistory = await handoffFileHistory(in: reference, including: snapshot)
        guard !Task.isCancelled else { throw CancellationError() }
        view.handoffPreviewToken = token
        return snapshot.preview(source: reference.segmentID, agent: runtimeDisplayName(for: reference.runtimeID),
                                directory: directory, token: token, retainingHistory: true, fileHistory: fileHistory)
    }

    private func savedHistory(sessionID: UUID, segmentID: UUID) async throws -> SessionHistorySnapshot {
        guard let history else { throw CocoaError(.featureUnsupported) }
        let scope = HistorySegment(sessionID: sessionID, segmentID: segmentID)
        let page = try await history.historyTail(scope, childID: nil, before: nil, limit: 120)
        let coverage: SessionHistoryCoverage = page.messages.isEmpty ? .unavailable :
            (page.partial || page.hasMore ? .partial : .available)
        var snapshot = SessionHistorySnapshot(messages: page.messages, coverage: coverage)
        var records: [RecordedTurnRecord] = []
        var cursor: Int64?
        while true {
            let turns = try await history.historyTurns(scope, childID: nil, after: cursor, limit: 128)
            guard let last = turns.last else { break }
            records.append(contentsOf: turns.map(\.record))
            cursor = last.ordinal
        }
        snapshot.fileChangeRecords = records
        return snapshot
    }

    private func handoffFileHistory(in reference: SessionReference,
                                    including active: SessionHistorySnapshot?) async -> [SessionHandoffFileHistory] {
        var segments: [SessionHandoffFileHistory] = []
        for segment in reference.frozenSegments ?? [] {
            let history = try? await savedHistory(sessionID: reference.id, segmentID: segment.id)
            segments.append(.init(id: segment.id, coverage: history?.coverage ?? .unavailable,
                                  turns: history?.fileRecords ?? []))
        }
        if let active {
            segments.append(.init(id: reference.segmentID, coverage: active.coverage, turns: active.fileRecords))
        }
        return segments
    }

    @discardableResult public func commitHandoff(_ preview: SessionHandoffPreview, to runtimeID: String,
                                                  selection: RuntimeSelection?, modelName: String?, context: String,
                                                  draft: SessionHandoffDraft? = nil,
                                                  continuation: WorkContinuationSelection? = nil,
                                                  isCurrent: @MainActor () -> Bool = { true }, for id: UUID) async throws -> Bool {
        recheckHandoffCleanup(id)
        if let reason = handoffBlockReason(for: id) { throw RuntimeFailure(.setup, reason) }
        let view = presentation(id)
        guard let source = state.sessions.first(where: { $0.id == id }), source.segmentID == preview.source,
              state.selectedSessionID == id, view.handoffPreviewToken == preview.token,
              workingDirectory(for: id) == preview.directory, runtimeID != source.runtimeID, isRuntimeAvailable(runtimeID) else {
            throw RuntimeFailure(.setup, String(localized: "会话或目标已变化，请重新预览交接。", bundle: #bundle))
        }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: preview.directory, isDirectory: &directory), directory.boolValue else {
            throw RuntimeFailure(.setup, String(localized: "工作目录不可用：\(preview.directory)", bundle: #bundle))
        }

        sessionOperations.insert(id)
        defer { endOperation(id) }
        if let project = state.projects.first(where: { $0.id == source.projectID }) {
            let canonicalDirectory = Self.canonicalPath(preview.directory)
            if let worktree = source.worktreePath {
                guard Self.canonicalPath(worktree) == canonicalDirectory, await validateWorktree(project.path, canonicalDirectory) else {
                    throw RuntimeFailure(.setup, String(localized: "工作树不可用：\(worktree)", bundle: #bundle))
                }
            } else if canonicalDirectory != Self.canonicalPath(project.path) {
                throw RuntimeFailure(.setup, String(localized: "历史工作目录与当前位置不同。旧会话可只读查看；请在当前位置新建会话。", bundle: #bundle))
            }
        }
        if let continuation {
            guard let tasks, continuation.target.projectID == source.projectID,
                  try await continuationDirectory(projectID: source.projectID, sessionID: id) == continuation.directory else {
                throw WorkContinuationError.directory
            }
            _ = try await continuationText(continuation, using: tasks)
            guard isCurrent(), !Task.isCancelled else { throw WorkContinuationError.stale }
        }
        var segments = source.frozenSegments ?? []
        let sourceID: UUID
        if preview.history != nil {
            sourceID = source.segmentID
            segments.append(.init(id: sourceID, runtimeID: source.runtimeID, runtimeSessionID: source.runtimeSessionID,
                                  modelName: source.modelName, selection: source.selection,
                                  modeID: source.runtimeModeID, coverage: preview.coverage, incomingHandoff: source.handoff))
        } else if let previous = source.handoff, !previous.delivered {
            sourceID = previous.source
            // A rejected first submission or observed child can belong to a target
            // which was never handed execution. Retargeting must keep its references.
            try await flushHistory()
            if let reader = history {
                let scope = source.activeHistorySegment
                let root = try await reader.historyTail(scope, childID: nil, before: nil, limit: 1)
                let children = try await reader.historyChildren(scope)
                let turns = try await reader.historyTurns(scope, childID: nil, after: nil, limit: 1)
                if !root.messages.isEmpty || !children.isEmpty || !turns.isEmpty {
                    segments.append(.init(id: source.segmentID, runtimeID: source.runtimeID, runtimeSessionID: source.runtimeSessionID,
                                          modelName: source.modelName, selection: source.selection,
                                          modeID: source.runtimeModeID, coverage: .partial, incomingHandoff: nil))
                }
            }
        } else {
            throw RuntimeFailure(.setup, String(localized: "会话或目标已变化，请重新预览交接。", bundle: #bundle))
        }
        guard view.handoffPreviewToken == preview.token,
              view.controller.connection == .disconnected || view.controller.canReclaimIdleRuntime else {
            throw RuntimeFailure(.setup, String(localized: "会话或目标已变化，请重新预览交接。", bundle: #bundle))
        }
        guard await closeExecution(id) else {
            throw RuntimeFailure(.connection, view.controller.failure?.detail ?? String(localized: "请先确认此会话的运行时已清理。", bundle: #bundle))
        }
        guard !isShuttingDown, isRuntimeAvailable(runtimeID), state.selectedSessionID == id,
              workingDirectory(for: id) == preview.directory else {
            throw RuntimeFailure(.setup, String(localized: "会话或目标已变化，请重新预览交接。", bundle: #bundle))
        }

        let target = makeNewSession(in: source.projectID, runtimeID: runtimeID)
        let handoff = SessionHandoff(id: UUID(), source: sourceID, sourceAgent: preview.sourceAgent,
                                     targetAgent: runtimeDisplayName(for: runtimeID), coverage: preview.coverage,
                                     context: draft?.context ?? context, draft: draft, sentTextContext: draft?.textContext)
        // Only replace runtime-owned fields. Drafts and other conversation fields may change while saving.
        guard await saveSnapshot(validating: {
            isCurrent() && !Task.isCancelled && self.state.selectedSessionID == id && self.isRuntimeAvailable(runtimeID) &&
            self.state.sessions.contains { $0.id == id && $0.segmentID == preview.source && $0.archivedAt == nil }
        }, applying: { snapshot in
            guard let index = snapshot.sessions.firstIndex(where: { $0.id == id }) else { return }
            snapshot.sessions[index].beginHandoff(handoff, target: target, selection: selection, modelName: modelName,
                                                  directory: preview.directory, frozenSegments: segments)
            if let continuation {
                snapshot.sessions[index].workContinuation = WorkContinuation(materials: continuation, recipient: .init(sessionID: id, segmentID: handoff.id), runtimeID: runtimeID)
            }
        }) else { return false }

        view.handoffPreviewToken = nil
        view.readGeneration = UUID()
        view.loading = false
        view.loadError = nil
        view.executionError = nil
        view.executionIssue = nil
        view.activeHandoffMarker = nil
        view.historyWindow = nil
        view.earlierHistoryAvailable = false
        view.controller.resetForHandoff(to: handoff.id)
        await refreshHistory(id)
        return true
    }

    public func updateHandoffContext(_ context: String, draft: SessionHandoffDraft? = nil, for id: UUID) async -> Bool {
        guard handoffBlockReason(for: id) == nil,
              let ref = state.sessions.first(where: { $0.id == id }), ref.workContinuation?.delivered != false,
              let old = ref.handoff, !old.delivered,
              old.firstSubmissionID == nil else { return false }
        sessionOperations.insert(id)
        defer { endOperation(id) }
        return await saveSnapshot { snapshot in
            guard let index = snapshot.sessions.firstIndex(where: { $0.id == id }) else { return }
            snapshot.sessions[index].handoff?.context = draft?.context ?? context
            snapshot.sessions[index].handoff?.draft = draft
            snapshot.sessions[index].handoff?.sentTextContext = draft?.textContext
        }
    }

    private static func handoffMarker(_ handoff: SessionHandoff) -> TranscriptItem {
        let row = TranscriptItem(id: "handoff:\(handoff.id)", kind: .notice,
                                 text: "\(handoff.sourceAgent) → \(handoff.targetAgent)")
        row.handoff = handoff
        return row
    }

    private func canReleaseDraftRuntime(_ id: UUID) -> Bool {
        guard let active = execution(for: id) else {
            return (presentations[id]?.controller.connection ?? .disconnected) == .disconnected
        }
        return active.isPreparingACPComposerControls && active.canReclaimIdleRuntime && active.transcript.isEmpty
    }

    public func canSwitchDraftAgent(for reference: SessionReference) -> Bool {
        reference.workContinuation?.delivered != false && !reference.hasBoundRuntime && reference.archivedAt == nil && canReleaseDraftRuntime(reference.id) &&
            availableRuntimeIDs.contains { $0 != reference.runtimeID }
    }

    @discardableResult public func setSessionRuntime(
        _ runtimeID: String, selection: RuntimeSelection? = nil, modelName: String? = nil, for id: UUID
    ) async -> Bool {
        guard initialized, !isOperating(on: id),
              isRuntimeAvailable(runtimeID),
              let reference = state.sessions.first(where: { $0.id == id && $0.archivedAt == nil }),
              reference.workContinuation?.delivered != false, !reference.hasBoundRuntime, canReleaseDraftRuntime(id) else { return false }
        if reference.runtimeID == runtimeID { return true }
        sessionOperations.insert(id)
        defer { endOperation(id) }
        if execution(for: id) != nil {
            guard await closeExecution(id) else {
                presentation(id).executionError = presentation(id).controller.failure?.detail
                return false
            }
        }
        guard !isShuttingDown, isRuntimeAvailable(runtimeID) else { return false }
        let saved = await saveSnapshot { snapshot in
            guard let index = snapshot.sessions.firstIndex(where: { $0.id == id }),
                  !snapshot.sessions[index].hasBoundRuntime else { return }
            snapshot.sessions[index].runtimeID = runtimeID
            snapshot.sessions[index].selection = nil
            snapshot.sessions[index].modelName = nil
            snapshot.sessions[index].runtimeModeID = nil
            snapshot.sessions[index].resumableSession = nil
            snapshot.sessions[index].cachedHistoryItems = nil
            let initialModel = snapshot.modelPreferences(forRuntime: runtimeID).defaultModel
            snapshot.sessions[index].pendingSelection = selection ?? initialModel.map {
                RuntimeSelection(provider: $0.provider, modelID: $0.modelID)
            }
            snapshot.sessions[index].pendingModelName = selection == nil ? initialModel?.name : modelName
            snapshot.sessions[index].modelSource = selection == nil ? .global : .session
        }
        if saved, let view = presentations[id] {
            view.loadError = nil
            view.executionIssue = nil
            view.executionError = nil
        }
        return saved
    }
    @discardableResult public func setACPMode(_ modeID: String, for id: UUID) async -> Bool {
        guard initialized, canConfigureSession(for: id),
              let reference = state.sessions.first(where: { $0.id == id }),
              reference.isACPRuntime else { return false }
        sessionOperations.insert(id)
        defer { endOperation(id) }
        if let active = execution(for: id), active.connection == .connected {
            guard isIdle(active) else { return false }
            guard await active.setRuntimeMode(modeID) else {
                presentation(id).executionError = active.failure?.detail ?? String(localized: "模式切换暂时无法应用。", bundle: #bundle)
                return false
            }
            if let index = state.sessions.firstIndex(where: { $0.id == id }) {
                state.sessions[index].runtimeModeID = active.session?.modeID ?? modeID
            }
            synchronize(id)
            return await flush()
        }
        return await saveSnapshot { snapshot in
            guard let index = snapshot.sessions.firstIndex(where: { $0.id == id }) else { return }
            snapshot.sessions[index].runtimeModeID = modeID
        }
    }
    public func modelPreferences(forRuntime runtimeID: String) -> WorkspaceModelPreferences {
        state.modelPreferences(forRuntime: runtimeID)
    }
    public func connectedSessionModelCatalogue(for id: UUID) async throws -> [RuntimeModel]? {
        guard let active = try metadataRuntime(for: id, model: nil) else { return nil }
        return try await active.modelCatalogue()
    }

    public func connectedSessionThinkingLevels(for id: UUID, model: RuntimeModel) async throws -> [String]? {
        guard let active = try metadataRuntime(for: id, model: model) else { return nil }
        return try await active.thinkingLevels()
    }

    public func modelCatalogue(for id: UUID) async throws -> [RuntimeModel] {
        if let active = try metadataRuntime(for: id, model: nil) {
            return try await active.modelCatalogue()
        }
        let runtimeID = try sessionRuntimeID(for: id)
        return try await inspectRuntimeModels(runtimeID, nil).models
    }
    private func sessionRuntimeID(for id: UUID) throws -> String {
        guard let session = state.sessions.first(where: { $0.id == id }) else {
            throw RuntimeFailure(.setup, String(localized: "会话已不可用。", bundle: #bundle))
        }
        return session.runtimeID
    }
    public func modelCatalogue(forRuntime runtimeID: String) async throws -> [RuntimeModel] {
        try await inspectRuntimeModels(runtimeID, nil).models
    }

    @discardableResult public func setDefaultModel(_ model: RuntimeModel?, forRuntime runtimeID: String) async -> Bool {
        guard initialized, !isShuttingDown, defaultModelSaves[runtimeID] == nil else { return false }
        let save = Task {
            defer { defaultModelSaves[runtimeID] = nil }
            return await updateModelPreferences(forRuntime: runtimeID, allowing: {
                guard let model else { return true }
                return !$0.hiddenModelIdentities.contains(model.identity)
            }) { $0.defaultModel = model }
        }
        defaultModelSaves[runtimeID] = save
        return await save.value
    }

    @discardableResult public func setFavoriteModel(_ model: RuntimeModel, isFavorite: Bool, forRuntime runtimeID: String) async -> Bool {
        await updateModelPreferences(forRuntime: runtimeID) {
            $0.favorites.removeAll { $0.identity == model.identity }
            if isFavorite { $0.favorites.append(model) }
        }
    }

    @discardableResult public func setModelVisible(_ model: RuntimeModel, isVisible: Bool, forRuntime runtimeID: String) async -> Bool {
        await updateModelPreferences(forRuntime: runtimeID, allowing: {
            isVisible || $0.defaultModel?.identity != model.identity
        }) {
            $0.setVisible(isVisible, model: model)
        }
    }

    private func updateModelPreferences(
        forRuntime runtimeID: String,
        allowing canChange: @escaping (WorkspaceModelPreferences) -> Bool = { _ in true },
        _ change: @escaping (inout WorkspaceModelPreferences) -> Void
    ) async -> Bool {
        guard acpAgents.contains(where: { $0.id == runtimeID }) else { return false }
        var changed = false
        let saved = await saveSnapshot(applying: {
            guard $0.preferences.acpAgents?.contains(where: { $0.id == runtimeID }) == true else { return }
            var byRuntime = $0.modelPreferencesByRuntime ?? [:]
            var preferences = byRuntime[runtimeID] ?? WorkspaceModelPreferences()
            guard canChange(preferences) else { return }
            change(&preferences)
            byRuntime[runtimeID] = preferences
            $0.modelPreferencesByRuntime = byRuntime
            changed = true
        })
        return saved && changed
    }

    public func configurationOptions(for id: UUID, model: RuntimeModel? = nil) async throws -> RuntimeConfigurationOptions {
        if let active = try metadataRuntime(for: id, model: model) {
            return try await active.configurationOptions()
        }
        let runtimeID = try sessionRuntimeID(for: id)
        return try await inspectRuntimeModels(runtimeID, model)
    }

    public func configurationOptions(forRuntime runtimeID: String, model: RuntimeModel? = nil) async throws -> RuntimeConfigurationOptions {
        try await inspectRuntimeModels(runtimeID, model)
    }

    public func thinkingLevels(for id: UUID, model: RuntimeModel) async throws -> [String] {
        if let active = try metadataRuntime(for: id, model: model) {
            return try await active.thinkingLevels()
        }
        let runtimeID = try sessionRuntimeID(for: id)
        return try await inspectRuntimeModels(runtimeID, model).thinkingLevels
    }

    private func metadataRuntime(for id: UUID, model: RuntimeModel?) throws -> SessionController? {
        guard state.sessions.contains(where: { $0.id == id }) else { throw RuntimeFailure(.setup, String(localized: "会话已不可用。", bundle: #bundle)) }
        let directoryMatches = workingDirectory(for: id).map { matchesLaunchConfiguration(id, directory: $0) } ?? false
        if !isOperating(on: id), directoryMatches,
           let active = execution(for: id), active.connection == .connected,
           model == nil || (
               RuntimeConfigurationID.matches(model?.provider, active.session?.provider) &&
               RuntimeConfigurationID.matches(model?.modelID, active.session?.modelID)
           ) {
            return active
        }
        return nil
    }
    @discardableResult public func saveSelection(_ selection: RuntimeSelection, name: String? = nil, for id: UUID) async -> Bool {
        guard !isOperating(on: id), state.sessions.contains(where: { $0.id == id && $0.archivedAt == nil }) else { return false }
        presentation(id).executionError = nil
        sessionOperations.insert(id)
        defer { endOperation(id) }
        let saved = await saveSnapshot { snapshot in
            guard let index = snapshot.sessions.firstIndex(where: { $0.id == id }) else { return }
            snapshot.sessions[index].pendingSelection = selection
            snapshot.sessions[index].pendingModelName = name
            snapshot.sessions[index].modelSource = .session
        }
        guard saved else { return false }
        let directoryMatches = workingDirectory(for: id).map { matchesLaunchConfiguration(id, directory: $0) } ?? false
        if directoryMatches,
           let active = execution(for: id), active.connection == .connected,
           active.phase == .idle, !active.commandPending, active.queue.isEmpty {
            return await applySelection(selection, to: id)
        }
        return true
    }
    private func matchesSelection(_ selection: RuntimeSelection, session: RuntimeSession?) -> Bool {
        RuntimeConfigurationID.matches(session?.provider, selection.provider)
            && RuntimeConfigurationID.matches(session?.modelID, selection.modelID)
            && (selection.thinking == nil || RuntimeConfigurationID.matches(session?.thinking, selection.thinking))
    }
    private func applySelection(_ selection: RuntimeSelection, to id: UUID) async -> Bool {
        guard let active = execution(for: id), let i = state.sessions.firstIndex(where: { $0.id == id }) else { return false }
        // Keep the request through startup readback and failed attempts.
        state.sessions[i].pendingSelection = selection
        guard await active.configure(selection) else {
            presentation(id).executionError = active.failure?.detail ?? String(localized: "模型配置暂时无法应用，草稿已保留。", bundle: #bundle)
            _ = await flush()
            return false
        }
        guard let index = state.sessions.firstIndex(where: { $0.id == id }) else { return false }
        state.sessions[index].pendingSelection = nil
        state.sessions[index].pendingModelName = nil
        if active.isPreparingACPComposerControls, let runtime = active.session {
            storeRuntimeModel(runtime, at: index)
        }
        synchronize(id)
        return await flush()
    }
    public func renameSession(_ id: UUID, to proposedTitle: String) async -> Bool {
        let title = proposedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isShuttingDown, !title.isEmpty,
              state.sessions.contains(where: { $0.id == id && $0.archivedAt == nil }) else { return false }
        let saved = await saveSnapshot { snapshot in
            guard let index = snapshot.sessions.firstIndex(where: { $0.id == id && $0.archivedAt == nil }) else { return }
            snapshot.sessions[index].customTitle = title
        }
        if saved { titleGenerationTasks[id]?.cancel() }
        return saved
    }


    public func runtimeEnvironment(for id: String) -> [String: String] {
        state.runtimeEnvironments?[id] ?? [:]
    }

    @discardableResult public func setRuntimeEnvironment(_ values: [String: String], for id: String) async -> Bool {
        guard !isShuttingDown else { return false }
        let saved = await saveSnapshot { snapshot in
            guard let index = snapshot.preferences.acpAgents?.firstIndex(where: { $0.id == id }) else { return }
            if snapshot.preferences.acpAgents?[index].onboardingStatus == .loginRequired,
               snapshot.runtimeEnvironments?[id] ?? [:] != values {
                snapshot.preferences.acpAgents?[index].onboardingStatus = .unconfirmed
            }
            var environments = snapshot.runtimeEnvironments ?? [:]
            environments[id] = values.isEmpty ? nil : values
            snapshot.runtimeEnvironments = environments.isEmpty ? nil : environments
        }
        return saved && runtimeEnvironment(for: id) == values
    }

    public func insertACPAgent(_ profile: RuntimeAgentProfile) async -> Bool {
        guard !isShuttingDown, RuntimeAgentProfile.isACPRuntimeID(profile.id) else { return false }
        var inserted = false
        let saved = await saveSnapshot { snapshot in
            var agents = snapshot.preferences.acpAgents ?? []
            guard !agents.contains(where: { $0.id == profile.id ||
                $0.executablePath == profile.executablePath && $0.arguments == profile.arguments &&
                $0.toolSearchPaths == profile.toolSearchPaths
            }) else { return }
            agents.append(profile)
            snapshot.preferences.acpAgents = agents
            snapshot.preferences.defaultRuntimeID = snapshot.preferences.resolvedDefaultRuntimeID
            inserted = true
        }
        return saved && inserted
    }

    public enum InsertedAgentActivation {
        case activated, executableChanged, saveFailed
    }

    public func activateInsertedACPAgent(
        _ staged: RuntimeAgentProfile, ifVerified isVerified: @escaping @MainActor () -> Bool
    ) async -> InsertedAgentActivation {
        guard !isShuttingDown, !staged.enabled else { return .saveFailed }
        var attempted = false
        var applied = false
        let saved = await saveSnapshot { [self] snapshot in
            applied = false
            guard !isShuttingDown, isVerified(),
                  let index = snapshot.preferences.acpAgents?.firstIndex(of: staged) else { return }
            snapshot.preferences.acpAgents?[index].enabled = true
            snapshot.preferences.defaultRuntimeID = snapshot.preferences.resolvedDefaultRuntimeID
            attempted = true
            applied = true
        }
        guard saved else { return .saveFailed }
        if applied { return .activated }
        // The persisted attempt may have outlived its verification while the store was writing.
        if attempted, !(await saveSnapshot()) { return .saveFailed }
        return .executableChanged
    }

    public func completeACPAgentOnboarding(_ profile: RuntimeAgentProfile, executable: RuntimeACPExecutableApproval,
                                           canAdmit: @MainActor () -> Bool,
                                           matchesVerifiedTarget: @escaping @MainActor () -> Bool) async -> Bool {
        guard profile.onboardingStatus != nil else { return false }
        var attempted = false
        var applied = false
        let saved = await saveSnapshot(validating: { !self.isShuttingDown && canAdmit() }) { snapshot in
            applied = false
            guard matchesVerifiedTarget(), let index = snapshot.preferences.acpAgents?.firstIndex(of: profile) else { return }
            // The persisted promotion remains pinned to the tested binary across relaunch, even if the file changes during I/O.
            snapshot.preferences.acpAgents?[index].executableApproval = executable
            snapshot.preferences.acpAgents?[index].onboardingStatus = nil
            snapshot.preferences.defaultRuntimeID = snapshot.preferences.resolvedDefaultRuntimeID
            attempted = true
            applied = true
        }
        guard saved else { return false }
        if attempted, !applied { _ = await saveSnapshot() }
        return applied
    }

    public func connectedSessionCount(forAgent id: String) -> Int {
        state.sessions.count { reference in
            reference.runtimeID == id && execution(for: reference.id)?.connection == .connected
        }
    }

    @discardableResult public func removeACPAgent(id: String) async -> Bool {
        guard !isShuttingDown, RuntimeAgentProfile.isACPRuntimeID(id) else { return false }
        return await saveSnapshot { snapshot in
            snapshot.preferences.acpAgents?.removeAll { $0.id == id }
            if snapshot.preferences.acpAgents?.isEmpty == true { snapshot.preferences.acpAgents = nil }
            snapshot.preferences.defaultRuntimeID = snapshot.preferences.resolvedDefaultRuntimeID
            snapshot.runtimeEnvironments?.removeValue(forKey: id)
            if snapshot.runtimeEnvironments?.isEmpty == true { snapshot.runtimeEnvironments = nil }
        }
    }

    public func setPreferences(_ preferences: WorkspacePreferences) { state.preferences = preferences; scheduleSave() }
    public func setACPAgents(_ agents: [RuntimeAgentProfile]) {
        var seen = Set<String>()
        let normalized = agents.filter { profile in
            RuntimeAgentProfile.isACPRuntimeID(profile.id) && seen.insert(profile.id).inserted
        }
        state.preferences.acpAgents = normalized.isEmpty ? nil : normalized
        if let configured = state.preferences.defaultRuntimeID,
           !normalized.contains(where: { $0.id == configured && $0.enabled }) {
            state.preferences.defaultRuntimeID = nil
        }
        scheduleSave()
    }
    public func setDefaultRuntimeID(_ id: String) {
        if !acpAgents.contains(where: { $0.id == id && $0.enabled }) {
            state.preferences.defaultRuntimeID = nil
        } else {
            state.preferences.defaultRuntimeID = id
        }
        scheduleSave()
    }
    @discardableResult public func flush() async -> Bool {
        await saveSnapshot()
    }

    /// Apply a staged change to the saved snapshot, then publish it to the live state.
    private func saveSnapshot(applying change: ((inout WorkspaceSnapshot) -> Void)? = nil) async -> Bool {
        await saveSnapshot(validating: { true }, applying: change)
    }

    private func saveSnapshot(validating validate: () -> Bool, deletion: ProjectDeletionSummary? = nil,
                              onDeletionConflict: (() -> Void)? = nil, applying change: ((inout WorkspaceSnapshot) -> Void)?) async -> Bool {
        guard initialized else { return false }
        if savingSnapshot {
            await withCheckedContinuation { snapshotWaiters.append($0) }
        } else {
            savingSnapshot = true
        }
        defer {
            if snapshotWaiters.isEmpty { savingSnapshot = false }
            else { snapshotWaiters.removeFirst().resume() }
        }
        do { try await flushHistory() }
        catch { reportSaveFailure(); return false }
        guard validate() else { return false }
        autosave?.cancel()
        autosave = nil
        for id in dirtyDrafts {
            guard let controller = presentations[id]?.controller,
                  let index = state.sessions.firstIndex(where: { $0.id == id }) else { continue }
            state.sessions[index].draft = controller.draft
            state.sessions[index].draftFiles = controller.draftFiles.isEmpty ? nil : controller.draftFiles
        }
        dirtyDrafts.removeAll()
        state.revision += 1
        var snapshot = state
        change?(&snapshot)
        do {
            try await store.save(snapshot, confirming: deletion)
            // Other sessions can still change while the store is writing.
            change?(&state)
            storageError = nil
            return true
        } catch is ProjectDeletionConflict {
            onDeletionConflict?()
            return false
        } catch {
            reportSaveFailure()
            return false
        }
    }
    public func toolLocation(for item: TranscriptItem, in sessionID: UUID) -> HistoryToolLocation? {
        guard let view = presentations[sessionID], let tool = item.tool,
              view.controller.transcript.contains(where: { $0 === item }) || view.frozenTranscript.contains(where: { $0 === item }) else { return nil }
        if let ref = item.historyReference, ref.segment.sessionID == sessionID, ref.childID == nil { return .message(ref) }
        return liveToolLocation(toolID: tool.id, childID: nil, in: view)
    }

    public func childToolLocation(for item: HistoryItem, child: RuntimeSubagent, in sessionID: UUID) -> HistoryToolLocation? {
        guard let view = presentations[sessionID], let tool = item.tool else { return nil }
        if let reference = view.controller.committedChildReference(item, in: child) {
            guard reference.segment.sessionID == sessionID else { return nil }
            return .message(reference)
        }
        guard let remoteChildID = view.controller.liveChildSourceID(child) else { return nil }
        return liveToolLocation(toolID: tool.id, childID: remoteChildID, in: view)
    }

    private func liveToolLocation(toolID: String, childID: String?, in view: SessionPresentation) -> HistoryToolLocation? {
        guard let instance = view.verifiedHistoryInstance, view.controller.runtimeInstanceID == instance,
              let remote = view.controller.session?.id, let session = state.sessions.first(where: { $0.id == view.id })
        else { return nil }
        return .runtime(.init(segment: session.activeHistorySegment, runtimeID: session.runtimeID,
                              remoteSessionID: remote, childID: childID, toolID: toolID))
    }

    public func savedToolOutput(at location: HistoryToolLocation) async throws -> RuntimeTool.ReceivedOutput? {
        guard let history else { return nil }
        switch location {
        case .message(let reference):
            return try await history.historyMessage(reference)?.item.tool?.historicalOutput
        case .runtime(let source):
            do { try await flushHistory() }
            catch {
                reportSaveFailure()
                if let committed = try await history.historyTool(source)?.item.tool?.historicalOutput { return committed }
                throw error
            }
            return try await history.historyTool(source)?.item.tool?.historicalOutput
        }
    }

    private func flushHistory() async throws {
        guard let historyWriter else { return }
        for id in executionIDs { presentations[id]?.controller.flushHistoryChanges() }
        try await historyWriter.flush()
    }

    private func reportSaveFailure() {
        storageError = String(localized: "本地保存失败，已阻止新任务。会话状态和草稿仍在内存中，请修复存储后重试保存。", bundle: #bundle)
    }
    private func scheduleSave() {
        guard initialized else { return }
        autosave?.cancel()
        autosave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.autosave = nil
            _ = await self.flush()
        }
    }
    private func trimHistoryCache(keeping id: UUID) {
        let candidates = state.sessions.sorted { $0.lastViewed > $1.lastViewed }.map(\.id)
        let keep = Set(candidates.prefix(4)).union([id]).union(activeExecutionIDs).union(sessionOperations)
        for (key, presentation) in presentations where !keep.contains(key) && presentation.controller.connection == .disconnected && !presentation.controller.commandPending {
            presentation.readGeneration = UUID()
            presentation.loading = false
            presentation.historyWindow = nil
            presentation.earlierHistoryAvailable = false
            presentation.controller.showCanonicalHistory([], children: [], partial: false)
            presentation.setFrozenTranscript([], rows: [], segmentIDs: [])
        }
    }
    private func presentation(_ id: UUID) -> SessionPresentation {
        if let value = presentations[id] { return value }
        let view = SessionPresentation(id: id, clock: clock)
        if let reference = state.sessions.first(where: { $0.id == id }) {
            view.controller.timelineSegmentID = reference.activeSegmentID
            if let handoff = reference.handoff, handoff.delivered { view.activeHandoffMarker = Self.handoffMarker(handoff) }
            view.controller.restoreLocalState(draft: reference.draft, mode: reference.mode, recovered: reference.recovered, files: reference.draftFiles ?? [])
        }
        presentations[id] = view
        view.controller.onDraftEdited = { [weak self, weak controller = view.controller] in
            guard let self, let controller, !self.deletingSessionIDs.contains(id),
                  let i = self.state.sessions.firstIndex(where: { $0.id == id }) else { return }
            self.dirtyDrafts.insert(id)
            let hasText = !controller.draft.isEmpty || !controller.draftFiles.isEmpty
            if self.draftIndicators[id] != hasText { self.draftIndicators[id] = hasText }
            if hasText, self.state.sessions[i].sidebarStatus == .settled {
                self.state.sessions[i].processingStatus = .open
            }
            self.scheduleSave()
        }
        view.controller.onSessionInfoUpdated = { [weak self] info in
            guard let self, !self.deletingSessionIDs.contains(id), self.activeExecutionIDs.contains(id),
                  let index = self.state.sessions.firstIndex(where: { $0.id == id && $0.isACPRuntime }),
                  self.state.sessions[index].runtimeSessionID.map({ sameRemoteSessionID($0, info.sessionID) }) != false
            else { return }
            if !sameRemoteSessionID(self.state.sessions[index].agentInfoSessionID, info.sessionID) {
                self.state.sessions[index].clearAgentSessionInfo()
                self.state.sessions[index].agentInfoSessionID = info.sessionID
            }
            self.state.sessions[index].agentTitle = info.title.applying(to: self.state.sessions[index].agentTitle)
            self.state.sessions[index].agentUpdatedAt = info.updatedAt.applying(to: self.state.sessions[index].agentUpdatedAt)
            self.scheduleSave()
        }
        view.controller.onRuntimeActivityChanged = { [weak self] in self?.finishRetirementWhenPossible(id) }
        view.controller.onControlChanged = { [weak self] in
            guard let self else { return }
            let before = self.state.sessions.first { $0.id == id }?.recovered
            self.synchronize(id)
            if self.presentations[id]?.controller.connection == .disconnected, !self.sessionOperations.contains(id) {
                self.activeExecutionIDs.remove(id)
                self.executionLaunches.removeValue(forKey: id)
            }
            self.finishRetirementWhenPossible(id)
            if before != self.state.sessions.first(where: { $0.id == id })?.recovered {
                Task { _ = await self.flush() }
            } else { self.scheduleSave() }
        }
        view.controller.onApprovalRequested = { [weak self, weak controller = view.controller] request in
            guard let controller else { return }
            self?.onLiveApprovalRequested?(id, request, controller)
        }
        view.controller.guidanceBoundary = { [weak self] instance, submission, ended in
            self?.guidanceTurnBoundary?(id, instance, submission, ended)
        }
        view.controller.onTurnFinished = { [weak self, weak controller = view.controller] turn in
            guard let self, let i = self.state.sessions.firstIndex(where: { $0.id == id }) else { return }
            self.presentations[id]?.handoffPreviewToken = nil
            var record = RecordedTurnRecord(
                id: turn.id,
                anchorAssistantTimestampMs: turn.anchorAssistantTimestampMs,
                endAssistantTimestampMs: turn.endAssistantTimestampMs,
                anchorToolCallID: turn.anchorToolCallID,
                anchorUserTimestampMs: turn.anchorUserTimestampMs,
                startedAt: turn.startedAt,
                endedAt: turn.endedAt,
                durationSeconds: turn.durationSeconds,
                status: turn.status,
                fileChanges: turn.fileChanges
            )
            record.model = turn.model
            record.modelChange = turn.modelChange
            record.modelSubmissionID = turn.modelSubmissionID
            var turns = self.state.sessions[i].recordedTurns ?? []
            let existing = turns.firstIndex(where: { $0.id == record.id })
            let confirmedAfterTimeout = existing.map { turns[$0].status == .uncertain && record.endedAt != nil } ?? false
            let publishesOutcome = controller?.isAwaitingStopSettlement != true && (existing == nil || confirmedAfterTimeout)
            if let existing { turns[existing] = record }
            else { turns.append(record) }
            self.state.sessions[i].recordedTurns = turns
            if publishesOutcome {
                if record.status == .completed && !self.isActivelyViewedInForeground(id) {
                    self.state.sessions[i].unreadCompletionTurnID = record.id
                }
                if let path = self.workingDirectory(for: id) {
                    self.completedTurnsByDirectory[path, default: 0] += 1
                }
            }
            self.synchronize(id)
            self.scheduleSave()
            if publishesOutcome { self.onLiveTurnFinished?(id, turn) }
        }
        view.controller.onUserMessageTimestamp = { [weak self] promptID, timestampMs in
            guard let self, let promptID, let i = self.state.sessions.firstIndex(where: { $0.id == id }) else { return }
            var messages = self.state.sessions[i].recordedMessages ?? []
            // If acknowledgement is still pending, resolveSubmission reads the timestamp from this input's row.
            guard let j = messages.firstIndex(where: { $0.id == promptID }) else { return }
            messages[j].messageTimestampMs = timestampMs
            self.state.sessions[i].recordedMessages = messages
            self.scheduleSave()
        }
        view.controller.prepareSubmission = { [weak self, weak controller = view.controller] prompt, preservesDraft in
            guard let self, let controller, let i = self.state.sessions.firstIndex(where: { $0.id == id }), self.storageError == nil else { throw RuntimeFailure(.setup, String(localized: "工作台不可写。", bundle: #bundle)) }
            let opening = self.state.sessions[i]
            if opening.workContinuation?.delivered == false {
                guard self.presentations[id]?.continuationSubmissionID == prompt.id,
                      opening.workContinuation?.submissionID == nil else { throw WorkContinuationError.busy }
                self.state.sessions[i].workContinuation?.submissionID = prompt.id
            }
            let instance = controller.runtimeInstanceID
            let submittedAt = self.clock.now()
            let originalDirectory = self.state.sessions[i].boundWorkingDirectory
            let originalHandoff = self.state.sessions[i].handoff
            let originalCleanupID = self.state.sessions[i].handoffCleanupID
            let originalTitleSubmissionID = self.state.sessions[i].automaticTitleSubmissionID
            let launchCleanupID = self.executionLaunches[id]?.handoffCleanupID
            self.state.sessions[i].boundWorkingDirectory = self.workingDirectory(for: id)
            if self.state.sessions[i].handoff?.delivered == false {
                self.state.sessions[i].handoff?.firstSubmissionID = prompt.id
                self.state.sessions[i].handoff?.lastSubmissionRejected = false
            }
            if opening.awaitingFirstDelivery, let launchCleanupID { self.state.sessions[i].handoffCleanupID = launchCleanupID }
            self.state.sessions[i].submissions.append(.init(prompt, sentAt: submittedAt))
            if self.state.sessions[i].awaitsAutomaticTitle == true && originalTitleSubmissionID == nil {
                self.state.sessions[i].automaticTitleSubmissionID = prompt.id
            }
            self.synchronize(id)
            if !preservesDraft, controller.matchesDraft(prompt) {
                self.state.sessions[i].draft = ""
                self.state.sessions[i].draftFiles = nil
            }
            guard await self.flush() else {
                if let index = self.state.sessions.firstIndex(where: { $0.id == id }) {
                    self.state.sessions[index].submissions.removeAll { $0.id == prompt.id }
                    self.state.sessions[index].boundWorkingDirectory = originalDirectory
                    self.state.sessions[index].handoff = originalHandoff
                    self.state.sessions[index].workContinuation = opening.workContinuation
                    self.state.sessions[index].automaticTitleSubmissionID = originalTitleSubmissionID
                    if self.state.sessions[index].handoffCleanupID == launchCleanupID {
                        self.state.sessions[index].handoffCleanupID = originalCleanupID
                    }
                    self.synchronize(id)
                }
                if let instance { self.workOpeningFinished?(opening, instance, false) }
                throw RuntimeFailure(.setup, String(localized: "提交状态未保存。", bundle: #bundle))
            }
            // An empty session intentionally has no durable remote ID until its first submission.
            // This checkpoint binds it before the Agent can receive the prompt.
            if let instance, self.executionLaunches[id]?.isWorkExecution == true {
                let saved = self.state.sessions.first { $0.id == id }
                let confirmed = saved?.activeHistorySegment == opening.activeHistorySegment &&
                    saved?.runtimeID == opening.runtimeID && saved?.archivedAt == nil &&
                    saved?.runtimeSessionID.map { sameRemoteSessionID(controller.session?.id, $0) } == true &&
                    controller.runtimeInstanceID == instance && controller.connection == .connected && !self.isShuttingDown
                self.workOpeningFinished?(opening, instance, confirmed)
            }
        }
        view.controller.resolveSubmission = { [weak self] promptID, delivery in
            guard let self, let i = self.state.sessions.firstIndex(where: { $0.id == id }), let j = self.state.sessions[i].submissions.firstIndex(where: { $0.id == promptID }) else { return }
            let firstHandoff = self.state.sessions[i].handoff.flatMap { $0.firstSubmissionID == promptID ? $0 : nil }
            let firstContinuation = self.state.sessions[i].workContinuation.flatMap { $0.submissionID == promptID ? $0 : nil }
            if firstHandoff?.delivered == true || firstContinuation?.delivered == true { return }
            let previous = self.state.sessions[i].submissions[j]
            self.state.sessions[i].submissions[j].delivery = delivery
            self.state.sessions[i].submissions[j].acknowledged = [.accepted, .queued, .handled].contains(delivery)
            // synchronize may already have exposed this same unknown outcome for human review.
            self.state.sessions[i].submissions[j].needsReview = delivery == .unknown &&
                (previous.delivery != .unknown || previous.needsReview)
            if firstHandoff != nil || firstContinuation != nil {
                switch delivery {
                case .accepted, .queued, .handled:
                    let targetModel = self.state.sessions[i].recordedTurns?.first?.model
                        ?? SessionTurnModel(self.presentations[id]?.controller.session)
                    if firstContinuation != nil { self.state.sessions[i].workContinuation?.delivered = true }
                    self.state.sessions[i].handoff?.delivered = true
                    self.state.sessions[i].handoff?.targetModel = targetModel
                    if let handoff = self.state.sessions[i].handoff { self.presentations[id]?.activeHandoffMarker = Self.handoffMarker(handoff) }
                case .rejected, .recovered:
                    self.state.sessions[i].discardUnacceptedHandoffSubmission(promptID)
                    let reference = self.state.sessions[i]
                    if reference.recordedMessages?.isEmpty != false && (!reference.isACPRuntime || reference.resumableSession == true) {
                        self.state.sessions[i].runtimeSessionID = nil
                        self.state.sessions[i].clearAgentSessionInfo()
                    }
                default: break
                }
            }
            if delivery == .rejected, self.state.sessions[i].recordedMessages?.isEmpty != false,
               self.state.sessions[i].handoff == nil, self.state.sessions[i].submissions.allSatisfy({ $0.delivery == .rejected }) {
                self.state.sessions[i].boundWorkingDirectory = nil
            }
            if self.state.sessions[i].submissions[j].acknowledged || delivery == .unknown {
                self.state.sessions[i].processingStatus = .open
                self.state.sessions[i].sidebarActivity = .init()
                let sub = self.state.sessions[i].submissions[j]
                let itemTs = self.presentations[id]?.controller.transcript.first(where: { $0.id == "user:\(promptID)" })?.messageTimestampMs
                var messages = self.state.sessions[i].recordedMessages ?? []
                if !messages.contains(where: { $0.id == promptID }) {
                    messages.append(.init(id: promptID, text: sub.text, files: sub.files, sentAt: sub.sentAt,
                                          messageTimestampMs: itemTs, handoffContext: firstHandoff?.context))
                    self.state.sessions[i].recordedMessages = messages
                }
            }
            self.synchronize(id); _ = await self.flush()
        }
        view.controller.onPromptConfirmed = { [weak self] prompt in
            guard let self, let index = self.state.sessions.firstIndex(where: { $0.id == id }) else { return }
            self.considerSessionTitle(for: index, prompt: prompt)
        }
        return view
    }

    private func considerSessionTitle(for index: Int, prompt: UserPrompt) {
        let session = state.sessions[index]
        guard session.awaitsAutomaticTitle == true,
              session.automaticTitleSubmissionID == prompt.id else { return }
        state.sessions[index].awaitsAutomaticTitle = nil

        let settings = sessionTitleSettings
        let id = session.id
        guard titleGenerationIndex(for: id, settings: settings) != nil,
              !prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              settings.mode != .disabled, let generateSessionTitle else {
            scheduleSave()
            return
        }
        titleGenerationTasks[id] = Task { [weak self] in
            defer { self?.titleGenerationTasks[id] = nil }
            guard !Task.isCancelled, await self?.flush() == true,
                  !Task.isCancelled, self?.titleGenerationIndex(for: id, settings: settings) != nil,
                  let result = await generateSessionTitle(settings, prompt.text),
                  !Task.isCancelled, let self, let index = self.titleGenerationIndex(for: id, settings: settings)
            else { return }
            let title = result.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title.count <= 48, !title.contains(where: \.isNewline),
                  !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return }
            self.state.sessions[index].generatedTitle = title
            self.scheduleSave()
        }
    }

    private func titleGenerationIndex(for id: UUID, settings: SessionTitleSettings) -> Int? {
        guard !isShuttingDown, sessionTitleSettings == settings else { return nil }
        return state.sessions.firstIndex {
            $0.id == id && $0.archivedAt == nil && $0.remoteHistoryDeleted != true
                && $0.customTitle == nil && $0.handoff == nil
        }
    }

    private func storeRuntimeModel(_ runtime: RuntimeSession, at index: Int) {
        if let provider = runtime.provider, let model = runtime.modelID {
            state.sessions[index].selection = .init(provider: provider, modelID: model, thinking: runtime.thinking)
            state.sessions[index].modelName = runtime.model
        }
    }

    private func synchronize(_ id: UUID) {
        guard let view = presentations[id], let i = state.sessions.firstIndex(where: { $0.id == id }) else { return }
        let controller = view.controller
        dirtyDrafts.remove(id)
        state.sessions[i].draft = controller.draft; state.sessions[i].mode = controller.mode; state.sessions[i].recovered = controller.recoveredDrafts
        state.sessions[i].draftFiles = controller.draftFiles.isEmpty ? nil : controller.draftFiles
        let wasExecuting = state.sessions[i].wasExecuting
        let executing = controller.phase.isActive && controller.connection != .disconnected
        state.sessions[i].wasExecuting = executing
        if wasExecuting && !executing { state.sessions[i].sidebarActivity = .init() }
        if executing || !controller.recoveredDrafts.isEmpty, state.sessions[i].sidebarStatus == .settled {
            state.sessions[i].processingStatus = .open
        }
        if activeExecutionIDs.contains(id), let runtime = controller.session {
            let hasActiveSubmissions = state.sessions[i].submissions.contains { $0.delivery != .rejected }
            let hasTranscript = controller.transcript.contains { $0.kind != .user || $0.delivery != .rejected }
            let hasRecordedHistory = state.sessions[i].recordedMessages?.isEmpty == false
            let hasActivity = hasActiveSubmissions || hasRecordedHistory ||
                (!controller.isPreparingACPComposerControls && hasTranscript)
            let expected = state.sessions[i].runtimeSessionID
            if expected == nil || sameRemoteSessionID(expected, runtime.id) {
                if let infoID = state.sessions[i].agentInfoSessionID, !sameRemoteSessionID(infoID, runtime.id) {
                    state.sessions[i].clearAgentSessionInfo()
                }
                if hasActivity || expected != nil {
                    state.sessions[i].runtimeSessionID = runtime.id
                    state.sessions[i].resumableSession = runtime.resumable
                    state.sessions[i].canDeleteRemoteHistory = runtime.capabilities.contains(.sessionDelete)
                } else {
                    state.sessions[i].runtimeSessionID = nil
                    state.sessions[i].resumableSession = nil
                }
            }
            if !controller.isPreparingACPComposerControls {
                if let modeID = runtime.modeID { state.sessions[i].runtimeModeID = modeID }
                storeRuntimeModel(runtime, at: i)
            }
            if history == nil && !controller.isPreparingACPComposerControls && !controller.showingCachedHistory && !controller.transcript.isEmpty {
                state.sessions[i].cachedHistoryItems = Self.cachedHistorySnapshot(from: controller.transcript)
            }
        }
        if state.sessions[i].title == "新会话", let first = controller.transcript.first(where: { $0.kind == .user }) {
            let text = first.submission?.text ?? first.text
            let title = text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
            if let title { state.sessions[i].title = String(title.prefix(48)) }
            else if let file = first.submission?.files.first {
                let filename = String(file.lastPathComponent.prefix(45))
                state.sessions[i].title = "查看 " + filename
                state.sessions[i].attachmentTitleFilename = filename
            }
        }
        let final = controller.connection == .connected && controller.phase == .idle && !controller.commandPending
        for j in state.sessions[i].submissions.indices {
            let submission = state.sessions[i].submissions[j]
            if let row = controller.transcript.first(where: { $0.id == "user:\(submission.id)" }), row.delivery != .pending {
                state.sessions[i].submissions[j].delivery = row.delivery
                if row.delivery == .unknown && submission.delivery != .unknown { state.sessions[i].submissions[j].needsReview = true }
                if row.delivery == .rejected {
                    state.sessions[i].recordedMessages?.removeAll { $0.id == submission.id }
                    if state.sessions[i].awaitsAutomaticTitle == true,
                       state.sessions[i].automaticTitleSubmissionID == submission.id {
                        state.sessions[i].automaticTitleSubmissionID = nil
                    }
                }
            }
        }
        let pendingHandoffID = state.sessions[i].handoff.flatMap { $0.delivered ? nil : $0.firstSubmissionID }
        state.sessions[i].submissions.removeAll { submission in
            if pendingHandoffID == submission.id { return false }
            return [.handled, .rejected, .recovered].contains(submission.delivery) || (final && controller.queue.isEmpty && [.accepted, .queued].contains(submission.delivery) && !submission.needsReview)
        }
        if controller.connection == .disconnected, state.sessions[i].isACPRuntime {
            if let cleanupID = executionLaunches[id]?.handoffCleanupID, state.sessions[i].handoffCleanupID == cleanupID {
                state.sessions[i].handoffCleanupID = nil
            }
            if let closedSessionID = controller.session?.id, sameRemoteSessionID(state.sessions[i].runtimeSessionID, closedSessionID) {
                state.sessions[i].releaseUnacceptedACPBinding()
            }
            if state.sessions[i].runtimeSessionID == nil { state.sessions[i].clearAgentSessionInfo() }
            view.executionIssue = Self.acpResumeIssue(for: state.sessions[i])
        }
    }

    private static func cachedHistorySnapshot(from transcript: [TranscriptItem]) -> [CachedTranscriptItem] {
        let items = transcript.reversed().lazy.compactMap { item -> CachedTranscriptItem? in
            if item.kind == .assistant && !item.hasVisibleContent { return nil }
            if item.expiredInteraction != nil { return nil }
            if item.kind == .user && item.delivery == .rejected { return nil }
            let kind: HistoryItemKind
            switch item.kind {
            case .user: kind = .user
            case .assistant: kind = .assistant
            case .tool: kind = .tool
            case .notice: kind = .notice
            }
            return CachedTranscriptItem(
                id: item.id,
                kind: kind,
                text: item.kind == .user ? item.editableText : item.text,
                tool: item.tool,
                sentAt: item.sentAt,
                endedAt: (item.kind == .assistant || item.kind == .tool) ? item.turn?.endedAt : nil,
                files: item.kind == .user && !item.attachedFiles.isEmpty ? item.attachedFiles : nil,
                submissionID: item.kind == .user ? item.submissionID : nil,
                delivery: item.kind == .user && item.delivery != .accepted ? item.delivery : nil,
                compaction: item.compaction,
                sessionMessage: item.sessionMessage,
                audio: item.audio,
                omittedImageCount: item.kind == .assistant ? item.omittedImageCount + item.images.count : nil,
                resources: item.kind == .assistant ? item.resources : nil
            )
        }
        return Array(items.prefix(CachedTranscriptItem.maximumItemCount).reversed())
    }
}
