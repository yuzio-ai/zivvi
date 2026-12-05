import Foundation
import Observation
import AgentRuntimeCore

public enum ConnectionState: String, Sendable { case disconnected, connecting, connected, closing, blocked }
public enum TranscriptKind: Sendable { case user, assistant, tool, notice }
public enum DeliveryState: String, Sendable, Codable { case pending, accepted, queued, recovered, handled, rejected, unknown }

public struct ApprovalTimeoutRecovery: Equatable, Sendable {
    public let turnID: UUID
    public let recordID: String
}

public enum TurnLiveStage: Sendable, Equatable {
    case running, thinking, streaming, waitingApproval
}

@MainActor @Observable public final class TurnRecord: Identifiable {
    public let id: UUID
    let displayID: String
    var timelineSegmentID: UUID?
    var timelineID: String { timelineSegmentID.map { "\($0):\(displayID)" } ?? displayID }
    public var status: TurnStatus
    public var liveStage: TurnLiveStage = .running
    public var failure: RuntimeFailure?
    public internal(set) var interruptedByApprovalTimeout = false
    public internal(set) var isHistoricalOutcomeMissing = false
    public var startedAt: Date?
    public var endedAt: Date?
    public var durationSeconds: TimeInterval?
    public var anchorAssistantTimestampMs: Int64?
    public var endAssistantTimestampMs: Int64?
    public var anchorToolCallID: String?
    public var anchorUserTimestampMs: Int64?
    public var fileChanges: TurnFileChanges?
    var model: SessionTurnModel?
    var modelChange: SessionModelChange?
    var modelSubmissionID: UUID?
    public var thoughtText: String = ""
    @ObservationIgnored var monotonicStart: ContinuousClock.Instant?

    public init(id: UUID = UUID(), status: TurnStatus = .running, startedAt: Date? = nil, endedAt: Date? = nil,
                durationSeconds: TimeInterval? = nil, anchorAssistantTimestampMs: Int64? = nil,
                endAssistantTimestampMs: Int64? = nil, anchorToolCallID: String? = nil,
                anchorUserTimestampMs: Int64? = nil, monotonicStart: ContinuousClock.Instant? = nil,
                displayID: String? = nil, fileChanges: TurnFileChanges? = nil) {
        self.id = id
        self.displayID = displayID ?? id.uuidString
        self.status = status
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.anchorAssistantTimestampMs = anchorAssistantTimestampMs
        self.endAssistantTimestampMs = endAssistantTimestampMs
        self.anchorToolCallID = anchorToolCallID
        self.anchorUserTimestampMs = anchorUserTimestampMs
        self.fileChanges = fileChanges
        self.monotonicStart = monotonicStart
    }

    public func elapsedTime(at now: Date, monotonicNow: ContinuousClock.Instant) -> TimeInterval? {
        if let monotonicStart {
            let elapsed = (monotonicNow - monotonicStart).components
            return max(0, TimeInterval(elapsed.seconds) + TimeInterval(elapsed.attoseconds) / 1e18)
        }
        return startedAt.map { max(0, now.timeIntervalSince($0)) }
    }
}

public struct TranscriptImage: Identifiable {
    public let id = UUID()
    public let data: Data

    public init(data: Data) { self.data = data }
}

public enum TranscriptImageFiles {
    public nonisolated static func duplicates(in files: [URL], images: [Data]) -> Set<URL> {
        var remainingImages = Dictionary(grouping: images, by: \.count)
        var duplicates: Set<URL> = []
        for file in files where !duplicates.contains(file) {
            guard !Task.isCancelled else { return [] }
            guard let size = regularFileSize(file),
                  let candidates = remainingImages[size], !candidates.isEmpty,
                  let data = read(file, size: size),
                  let match = candidates.firstIndex(of: data) else { continue }
            remainingImages[size]?.remove(at: match)
            duplicates.insert(file)
        }
        return duplicates
    }

    public nonisolated static func containsInOrder(_ images: [Data], in files: [URL]) -> Bool {
        matchingFilesInOrder(images, in: files) != nil
    }

    fileprivate nonisolated static func matchingFilesInOrder(_ images: [Data], in files: [URL],
                                                            requiresUniqueMatch: Bool = false) -> [URL]? {
        guard let first = orderedMatch(images, in: files, at: files.indices) else { return nil }
        if requiresUniqueMatch, files.count > images.count {
            // A unique subsequence has the same indices when matched from either end.
            guard let last = orderedMatch(images.reversed(), in: files, at: files.indices.reversed()),
                  first.elementsEqual(last.reversed()) else { return nil }
        }
        return first.map { files[$0] }
    }

    private nonisolated static func orderedMatch(_ images: some Sequence<Data>, in files: [URL],
                                                 at indices: some Sequence<Int>) -> [Int]? {
        var remaining = images.makeIterator()
        var nextImage = remaining.next()
        var matched: [Int] = []
        for index in indices {
            guard !Task.isCancelled else { return nil }
            guard let image = nextImage else { break }
            let file = files[index]
            guard regularFileSize(file) == image.count, read(file, size: image.count) == image else { continue }
            matched.append(index)
            nextImage = remaining.next()
        }
        return nextImage == nil ? matched : nil
    }

    private nonisolated static func regularFileSize(_ file: URL) -> Int? {
        guard file.isFileURL, let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else { return nil }
        return values.fileSize
    }

    private nonisolated static func read(_ file: URL, size: Int) -> Data? {
        guard size < Int.max, let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: size + 1), data.count == size else { return nil }
        return data
    }
}

public struct TranscriptToolSummary: Equatable {
    public let name: String
    public let summary: String?
    public let arguments: String
    public let editArguments: RuntimeTool.EditArguments?
    public let editArgumentsFromContent: Bool?
    public let editPreview: RuntimeTool.EditPreview?
    public let writePath: String?
    public let state: ToolState

    init(tool: RuntimeTool) {
        name = tool.name
        summary = tool.summary
        arguments = tool.arguments
        editArguments = tool.editArguments
        editArgumentsFromContent = tool.editArgumentsFromContent
        editPreview = tool.editPreview
        writePath = tool.writePath
        state = tool.state
    }
}

@MainActor @Observable public final class TranscriptItem: Identifiable {
    public let id: String
    public let kind: TranscriptKind
    var timelineSegmentID: UUID?
    @ObservationIgnored var frozenTimelineSegmentID: UUID?
    public var timelineID: String { timelineSegmentID.map { "\($0):\(id)" } ?? id }
    public var sourceSegmentID: UUID? { frozenTimelineSegmentID ?? timelineSegmentID }
    public internal(set) var handoff: SessionHandoff?
    public internal(set) var modelChange: SessionModelChange?
    var recordedSubmissionID: UUID?
    public var text: String {
        didSet {
            let visible = text.contains { !$0.isWhitespace }
            if visible != hasVisibleText { hasVisibleText = visible }
        }
    }
    // Let row projection observe the first visible text, not every streamed delta.
    public private(set) var hasVisibleText: Bool
    public var hasVisibleContent: Bool { hasVisibleText || hasMedia }
    fileprivate var hasMedia: Bool {
        !images.isEmpty || omittedImageCount > 0 || audio != nil || !resources.isEmpty
    }
    public var delivery: DeliveryState
    public var compaction: RuntimeCompaction?
    public var sessionMessage: RuntimeSessionMessage?
    public var streaming: Bool
    public var sentAt: Date?
    public var messageTimestampMs: Int64?
    public var turn: TurnRecord?
    public internal(set) var originalText: String?
    public internal(set) var attachedFiles: [URL]
    public fileprivate(set) var images: [TranscriptImage]
    public internal(set) var omittedImageCount = 0
    public internal(set) var resources: [RuntimeResourceLink] = []
    public var audio: RuntimeAudioContent?
    fileprivate var replayAttachmentProof: (files: [URL], imageFiles: [URL])?
    public let expiredInteraction: RuntimeInteraction?
    @ObservationIgnored fileprivate var historyTurn: TurnRecord?
    @ObservationIgnored var historyReference: HistoryMessageReference?
    @ObservationIgnored var sourceMessageID: Data?
    let submission: UserPrompt?
    public var submissionID: UUID? { submission?.id ?? recordedSubmissionID }
    @ObservationIgnored fileprivate var observedQueueLane: SendMode?
    public var submittedMode: SendMode? { submission?.mode }
    public var editableText: String { originalText ?? submission?.text ?? text }
    public var editableFiles: [URL] { attachedFiles.isEmpty ? (submission?.files ?? []) : attachedFiles }
    public var confirmedReplayImageFiles: [URL]? {
        guard let replayAttachmentProof, replayAttachmentProof.files == editableFiles else { return nil }
        return replayAttachmentProof.imageFiles
    }
    public var canRestoreToDraft: Bool { audio == nil && (images.isEmpty || confirmedReplayImageFiles != nil) }
    public var tool: RuntimeTool? {
        didSet {
            let summary = tool.map(TranscriptToolSummary.init)
            if summary != toolSummary { toolSummary = summary }
        }
    }
    // Collapsed rows observe status and arguments without observing streamed output.
    public private(set) var toolSummary: TranscriptToolSummary?
    @ObservationIgnored private var blocks: [Int: String] = [:]
    public init(id: String, kind: TranscriptKind, text: String = "", delivery: DeliveryState = .accepted, streaming: Bool = false, tool: RuntimeTool? = nil, sentAt: Date? = nil, messageTimestampMs: Int64? = nil, turn: TurnRecord? = nil, submission: UserPrompt? = nil, originalText: String? = nil, attachedFiles: [URL] = [], expiredInteraction: RuntimeInteraction? = nil, images: [Data] = []) {
        self.id = id; self.kind = kind; self.text = text; self.delivery = delivery; self.streaming = streaming; self.tool = tool
        self.sentAt = sentAt; self.messageTimestampMs = messageTimestampMs; self.turn = turn
        hasVisibleText = text.contains { !$0.isWhitespace }
        self.originalText = originalText; self.attachedFiles = attachedFiles; self.expiredInteraction = expiredInteraction
        self.images = images.map(TranscriptImage.init(data:))
        toolSummary = tool.map(TranscriptToolSummary.init)
        self.submission = submission
    }
    public func append(index: Int, delta: String) {
        blocks[index, default: ""] += delta
        text = blocks.keys.sorted().compactMap { blocks[$0] }.joined(separator: "\n")
    }
}

/// One supervised execution instance. Workspace orchestration owns project/session selection.
@MainActor @Observable public final class SessionController {
    public private(set) var connection: ConnectionState = .disconnected
    public private(set) var phase: ExecutionPhase = .idle
    public private(set) var session: RuntimeSession?
    public private(set) var transcript: [TranscriptItem] = []
    public private(set) var transcriptTurnStarts: [TranscriptTurnStart] = []
    public var latestTurnHasFailure: Bool { transcriptTurnStarts.last?.turn.failure != nil }
    var timelineSegmentID: UUID?
    private(set) var receivedHistoryReplay = false
    @ObservationIgnored private var lastTurnModel: SessionTurnModel?
    var reconnectingACPHistory = false
    public private(set) var queue = RuntimeQueue()
    public private(set) var queueIsKnown = true
    public private(set) var recoveredDrafts: [PendingPrompt] = []
    public private(set) var failure: RuntimeFailure? {
        didSet { failedModelInput = nil }
    }
    private var failedModelInput: TranscriptItem?
    public var retryableModelPrompt: UserPrompt? {
        guard connection == .connected, phase == .idle, !commandPending,
              queueIsKnown, queue.isEmpty, interactions.isEmpty,
              failedModelInput?.delivery == .accepted else { return nil }
        return failedModelInput?.submission
    }
    public private(set) var notice: String?
    private var regularPending = false
    private var stopPending = false
    private(set) var isPreparingACPComposerControls = false
    @ObservationIgnored private var preparedComposerSubmissionID: UUID?
    @ObservationIgnored private var awaitingStopSettlement: (failure: RuntimeFailure, turn: TurnRecord?, user: TranscriptItem?)?
    var isAwaitingStopSettlement: Bool { awaitingStopSettlement != nil }
    public var commandPending: Bool { regularPending || stopPending }
    public var isStopping: Bool { stopPending || phase == .stopping }
    public private(set) var interactions: [RuntimeInteraction] = []
    public private(set) var replying = false
    public private(set) var usage: RuntimeUsage?
    public private(set) var usageStale = true
    public private(set) var usageLoading = false
    public private(set) var usageNotice: String?
    public private(set) var extensionStatus: [String: String] = [:]
    public private(set) var plan: [RuntimePlanEntry] = []
    public private(set) var identifiedPlans: [RuntimePlan] = []
    public private(set) var subagents: [RuntimeSubagent] = []
    public private(set) var availableCommands: [RuntimeSlashCommand] = []
    public private(set) var liveNotices: [RuntimeLiveNotice] = []
    public var hasTaskPlans: Bool { !plan.isEmpty || !identifiedPlans.isEmpty }

    public func dismissLiveNotice(_ id: UUID) {
        liveNotices.removeAll { $0.id == id }
    }
    @ObservationIgnored private var runningToolReceipts: [String: RuntimeTool] = [:]
    @ObservationIgnored private var savedChildren: [UUID: (HistoryChild, [HistoryMessage])] = [:]
    @ObservationIgnored private var savedChildOrder: [UUID] = []
    @ObservationIgnored private var childIDs: [ScopedChild: UUID] = [:]
    @ObservationIgnored private var rootChildLinks: [String: [String]] = [:]
    @ObservationIgnored private var liveHistoryBinding: HistoryBinding?
    @ObservationIgnored private var liveChildren: [Data: RuntimeSubagent] = [:]
    @ObservationIgnored private var liveChildRows: [Data: ChildTimeline] = [:]
    @ObservationIgnored private var childTimelines: [UUID: ChildTimeline] = [:]
    private var showingCanonicalHistory = false
    private(set) var needsCanonicalReplayRefresh = false
    @ObservationIgnored private var canonicalPrefixCount = 0
    @ObservationIgnored private var liveHistoryKeys = Set<String>()
    public private(set) var showingCachedHistory = false
    private var toolFailureTurnID: UUID?
    private var dismissedToolFailureIDs: Set<String> = []
    private var latestExpiredApproval: TranscriptItem?

    public var approvalTimeoutRecovery: ApprovalTimeoutRecovery? {
        guard !commandPending else { return nil }
        return settledApprovalTimeout
    }

    private var settledApprovalTimeout: ApprovalTimeoutRecovery? {
        guard connection == .connected, phase == .idle, queueIsKnown, queue.isEmpty, interactions.isEmpty,
              let item = latestExpiredApproval, let turn = item.turn, turn.interruptedByApprovalTimeout else { return nil }
        return .init(turnID: turn.id, recordID: item.timelineID)
    }

    public var recentToolFailures: [TranscriptItem] {
        guard let turnID = toolFailureTurnID else { return [] }
        return transcript.reversed().filter {
            $0.turn?.id == turnID && $0.toolSummary?.state == .failed && !dismissedToolFailureIDs.contains($0.id)
        }
    }

    public func dismissToolFailures(_ items: [TranscriptItem]) {
        dismissedToolFailureIDs.formUnion(items.map(\.id))
    }
    @ObservationIgnored private var cachedHistoryNotice: String?
    @ObservationIgnored private var phaseBeforeWaiting: ExecutionPhase = .idle
    @ObservationIgnored private var usageTask: Task<Void, Never>?
    @ObservationIgnored private var usageGeneration = UUID()
    @ObservationIgnored private let clock: any RuntimeClock
    @ObservationIgnored public private(set) var activeTurn: TurnRecord?
    @ObservationIgnored private var activeTurnHadFailure = false
    @ObservationIgnored private var activeTurnHasVisibleOutput = false
    @ObservationIgnored private var activeTurnUser: TranscriptItem?
    @ObservationIgnored private var startingSubmission: TranscriptItem?
    @ObservationIgnored private var sendingSubmission: TranscriptItem?
    @ObservationIgnored private var awaitingUserStarts: [TranscriptItem] = []
    public internal(set) var isDraftEditingLocked = false
    private var draftText = ""
    private var draftAttachments: [URL] = []
    public var draft: String {
        get { draftText }
        set {
            guard !isDraftEditingLocked, newValue != draftText else { return }
            draftText = newValue
            (onDraftEdited ?? onControlChanged)?()
        }
    }
    public var draftFiles: [URL] {
        get { draftAttachments }
        set {
            guard !isDraftEditingLocked, newValue != draftAttachments else { return }
            draftAttachments = newValue
            (onDraftEdited ?? onControlChanged)?()
        }
    }
    public var mode: SendMode = .steer { didSet { onControlChanged?() } }
    @ObservationIgnored private var dirtyHistoryRows: [String: TranscriptItem] = [:]
    @ObservationIgnored private var dirtyHistoryOrder: [String] = []
    @ObservationIgnored private var historyCheckpoint: Task<Void, Never>?
    @ObservationIgnored var onHistoryChange: (@MainActor (HistoryChildSource?, [HistoryWrite], [RecordedTurnRecord], Bool, Bool) -> Void)?
    @ObservationIgnored public var onControlChanged: (@MainActor () -> Void)?
    @ObservationIgnored var onSessionInfoUpdated: (@MainActor (RuntimeSessionInfoUpdate) -> Void)?
    @ObservationIgnored private var pendingSessionInfo: RuntimeSessionInfoUpdate?
    @ObservationIgnored var onDraftEdited: (@MainActor () -> Void)?
    @ObservationIgnored var onRuntimeActivityChanged: (@MainActor () -> Void)?
    @ObservationIgnored private var runtimeReads = 0
    var canReclaimIdleRuntime: Bool {
        connection == .connected && phase == .idle && activeTurn == nil && queueIsKnown && queue.isEmpty &&
            interactions.isEmpty && !commandPending && !replying && runtimeReads == 0
    }
    @ObservationIgnored public var prepareSubmission: (@MainActor (UserPrompt, _ preservesDraft: Bool) async throws -> Void)?
    @ObservationIgnored public var resolveSubmission: (@MainActor (UUID, DeliveryState) async -> Void)?
    @ObservationIgnored var guidanceBoundary: (@MainActor (UUID, UUID?, Bool) -> Void)?
    @ObservationIgnored public var onTurnFinished: (@MainActor (TurnRecord) -> Void)?
    @ObservationIgnored var onPromptConfirmed: (@MainActor (UserPrompt) -> Void)?
    @ObservationIgnored public var onApprovalRequested: (@MainActor (RuntimeInteraction) -> Void)?
    @ObservationIgnored public var onUserMessageTimestamp: (@MainActor (UUID?, Int64) -> Void)?
    @ObservationIgnored private var runtime: (any AgentRuntime)?
    @ObservationIgnored private var instance: UUID?
    @ObservationIgnored private var consumer: Task<Void, Never>?
    @ObservationIgnored private var recoveredOperations = Set<UUID>()
    @ObservationIgnored private var settledCounter = 0
    @ObservationIgnored private var rowsByID: [String: TranscriptItem] = [:]
    @ObservationIgnored private var pendingReplayMetadata: [ReplaySegmentMetadata]?
    @ObservationIgnored private var pendingReplayRecordedTurns: [RecordedTurnRecord] = []
    @ObservationIgnored private var pendingReplayRecordedMessages: [RecordedMessageRecord] = []
    @ObservationIgnored private var replayAttachmentRecovery: Task<Void, Never>?

    private struct ReplaySegmentMetadata {
        let userText: String?
        let submissionID: UUID?
        let sentAt: Date?
        let attachedFiles: [URL]
        let originalText: String?
        let startedAt: Date?
        let endedAt: Date?
        let durationSeconds: TimeInterval?
        let recordedOutcome: TurnStatus?
    }
    public var supportsQueuedPrompts: Bool {
        session?.capabilities.contains(.queuedPrompts) == true
    }
    public var supportsModeSelection: Bool {
        session?.capabilities.contains(.modeSelection) == true || !(session?.availableModes.isEmpty ?? true)
    }
    private var acceptsInput: Bool {
        guard connection == .connected, !commandPending, awaitingStopSettlement == nil,
              phase != .uncertain, phase != .stopping, phase != .waitingInput else { return false }
        if phase.isActive && session?.capabilities.contains(.queuedPrompts) == false {
            return false
        }
        return true
    }
    public var canSend: Bool {
        acceptsInput && draftPrompt.hasContent
    }
    public var draftPrompt: UserPrompt { .init(text: draft, mode: mode, files: draftFiles) }
    func matchesDraft(_ prompt: UserPrompt) -> Bool { draft == prompt.text && draftFiles == prompt.files && mode == prompt.mode }
    public var showsStopControl: Bool {
        connection == .connected && phase != .uncertain && (isStopping || phase.isActive || !queue.isEmpty)
    }
    public var canStop: Bool {
        showsStopControl && !isStopping && (!regularPending || !interactions.isEmpty)
    }
    public var canConnect: Bool { connection == .disconnected && !commandPending }
    public init(clock: any RuntimeClock = SystemRuntimeClock()) { self.clock = clock }
    public func connect(
        _ newRuntime: any AgentRuntime, history: [HistoryItem] = [], turns: [HistoryTurnInfo] = [],
        recordedTurns: [RecordedTurnRecord] = [], recordedMessages: [RecordedMessageRecord] = [],
        historyOnly: Bool = false, composerControlsOnly: Bool = false
    ) async {
        guard canConnect else { return }
        flushHistoryChanges()
        replayAttachmentRecovery?.cancel()
        awaitingStopSettlement = nil
        receivedHistoryReplay = false
        liveHistoryKeys.removeAll(keepingCapacity: true)
        needsCanonicalReplayRefresh = false
        let wasShowingCached = showingCachedHistory
        let cachedSegments = history.isEmpty ? Self.replaySegments(from: transcript) : []
        let keepCachedWhileConnecting = (wasShowingCached || showingCanonicalHistory) && history.isEmpty && !transcript.isEmpty
        regularPending = true; connection = .connecting; failure = nil; notice = nil; showingCachedHistory = false; cachedHistoryNotice = nil
        instance = nil
        if let runtime {
            do { try await runtime.close(force: await runtime.sharedConnectionImpact() == nil) }
            catch {
                if keepCachedWhileConnecting { showingCachedHistory = wasShowingCached }
                failure = .init(.supervision, String(localized: "上一执行实例的清理未确认，不能建立新连接。", bundle: #bundle)); connection = .blocked; regularPending = false; return
            }
        }
        consumer?.cancel()
        runningToolReceipts.removeAll()
        runtime = newRuntime; instance = newRuntime.instanceID
        isPreparingACPComposerControls = composerControlsOnly
        preparedComposerSubmissionID = nil
        pendingReplayMetadata = cachedSegments.isEmpty ? nil : cachedSegments
        pendingReplayRecordedTurns = recordedTurns
        pendingReplayRecordedMessages = recordedMessages
        if !keepCachedWhileConnecting {
            transcript = []; rowsByID = [:]
        }
        transcriptTurnStarts = []; queue = .init(); queueIsKnown = true; phase = .idle; session = nil
        pendingSessionInfo = nil
        lastTurnModel = recordedTurns.last(where: { $0.model != nil })?.model
        activeTurn = nil; activeTurnUser = nil; startingSubmission = nil
        latestExpiredApproval = nil
        sendingSubmission = nil; awaitingUserStarts = []
        activeTurnHadFailure = false; activeTurnHasVisibleOutput = false
        toolFailureTurnID = nil; dismissedToolFailureIDs.removeAll()
        interactions = []; extensionStatus = [:]; plan = []; identifiedPlans = []; resetLiveChildren(); liveNotices = []; usage = nil; usageStale = true; usageLoading = false; usageGeneration = UUID()
        availableCommands = []
        seedHistory(history, turns: turns, recordedTurns: recordedTurns, recordedMessages: recordedMessages)
        consumer = Task { [weak self] in
            for await envelope in newRuntime.events {
                guard !Task.isCancelled else { return }
                self?.receive(envelope)
                if case .batch = envelope.event { try? await Task.sleep(for: .milliseconds(1)) }
            }
            guard !Task.isCancelled, let self, self.instance == newRuntime.instanceID,
                  self.connection == .connected || self.connection == .connecting else { return }
            self.awaitingStopSettlement = nil
            self.discardPreparedComposerControls()
            self.markPendingHandoffUnknown()
            self.failure = .init(.connection, String(localized: "运行时事件流意外结束，进程清理尚未确认。", bundle: #bundle))
            self.invalidateSubagentActivity()
            self.availableCommands = []
            self.connection = .blocked; self.phase = .uncertain; self.finishRound(status: .uncertain, confirmedEndTime: false); self.interruptUnfinished(as: .uncertain)
            self.onControlChanged?()
        }
        do {
            let opened = historyOnly ? try await newRuntime.connectForHistory() : try await newRuntime.connect()
            guard connection == .connecting else { throw RuntimeFailure(.connection, String(localized: "连接在启动期间中断。", bundle: #bundle)) }
            // Only a nonempty replay can replace the cached rows. Some agents
            // advertise replay support but return no history for a given session.
            if !opened.replaysHistory {
                pendingReplayMetadata = nil
                pendingReplayRecordedTurns = []
                pendingReplayRecordedMessages = []
            }
            acceptSessionSnapshot(opened); connection = .connected
            if !isPreparingACPComposerControls { publishPendingSessionInfo() }
        } catch {
            availableCommands = []
            discardPreparedComposerControls()
            pendingSessionInfo = nil
            if keepCachedWhileConnecting && !receivedHistoryReplay {
                showingCachedHistory = wasShowingCached
            }
            pendingReplayMetadata = nil
            pendingReplayRecordedTurns = []
            pendingReplayRecordedMessages = []
            failure = (error as? RuntimeFailure) ?? .init(.setup, String(localized: "连接失败，请检查项目与运行时配置。", bundle: #bundle))
            do { try await newRuntime.close(force: await newRuntime.sharedConnectionImpact() == nil); connection = .disconnected }
            catch { connection = .blocked; phase = .uncertain }
        }
        regularPending = false
        if connection == .connected { scheduleUsage() }
        onControlChanged?()
    }
    public func sendDraft(_ submitted: UserPrompt? = nil) async {
        let prompt = submitted ?? draftPrompt
        await send(prompt, continuingAfter: nil)
    }

    @discardableResult func send(_ prompt: UserPrompt, continuingAfter recovery: ApprovalTimeoutRecovery?,
              canSendRecovery: (@MainActor () async -> Bool)? = nil,
              canResumeAfterAuthentication: (@MainActor () -> Bool)? = nil,
              guidanceCheck: (@MainActor () -> Bool)? = nil,
              continuationCheck: (@MainActor () async -> Bool)? = nil) async -> DeliveryState {
        guard acceptsInput, prompt.hasContent, let runtime,
              recovery == nil || approvalTimeoutRecovery == recovery else { return .rejected }
        let text = prompt.runtimeText
        let origin = runtime.instanceID
        regularPending = true
        do { try await prepareSubmission?(prompt, recovery != nil || canResumeAfterAuthentication != nil || guidanceCheck != nil || continuationCheck != nil) }
        catch {
            failure = .init(.setup, String(localized: "发送状态未能持久化，没有发送任务。请先修复本地存储。", bundle: #bundle))
            regularPending = false; onControlChanged?(); return .rejected
        }
        if let recovery {
            let canSend = await canSendRecovery?() ?? true
            guard canSend, settledApprovalTimeout == recovery, instance == origin else {
                if instance == origin { regularPending = false }
                await resolveSubmission?(prompt.id, .rejected)
                onControlChanged?()
                return .rejected
            }
        }
        if let continuationCheck {
            let current = await continuationCheck()
            guard current, !Task.isCancelled, instance == origin, connection == .connected else {
                if instance == origin { regularPending = false }
                await resolveSubmission?(prompt.id, .rejected)
                onControlChanged?()
                return .rejected
            }
        }
        if let canResumeAfterAuthentication, (Task.isCancelled || instance != origin || !canResumeAfterAuthentication()) {
            if instance == origin { regularPending = false }
            await resolveSubmission?(prompt.id, .rejected)
            onControlChanged?()
            return .rejected
        }
        if let guidanceCheck, (Task.isCancelled || instance != origin || phase != .idle || activeTurn != nil ||
                               !queueIsKnown || !queue.isEmpty || !interactions.isEmpty || !guidanceCheck()) {
            if instance == origin { regularPending = false }
            await resolveSubmission?(prompt.id, .rejected)
            onControlChanged?()
            return .rejected
        }
        let item = TranscriptItem(id: "user:\(prompt.id)", kind: .user, text: text, delivery: .pending, sentAt: clock.now(), submission: prompt, originalText: prompt.text, attachedFiles: prompt.files)
        append(item)
        captureRow(item)
        sendingSubmission = item
        if phase == .idle && activeTurn == nil && queue.isEmpty {
            startingSubmission = item
            toolFailureTurnID = nil
            dismissedToolFailureIDs.removeAll()
        }
        if recovery == nil, guidanceCheck == nil, matchesDraft(prompt) { draft = ""; draftFiles = [] }
        failure = nil
        let before = settledCounter
        var waitsForAcceptance = false
        if isPreparingACPComposerControls { preparedComposerSubmissionID = prompt.id }
        do {
            guidanceBoundary?(origin, prompt.id, false)
            let disposition = try await runtime.send(prompt)
            switch disposition {
            case .started where item.delivery == .pending || item.delivery == .accepted:
                item.delivery = .accepted
                if instance == origin && settledCounter == before && !isStopping {
                    if phase == .idle { phase = .running }
                    startRound(startingWith: item)
                }
            case .queued:
                // Ordered queue events may already have moved this input on.
                if item.delivery == .pending { item.delivery = .queued }
            case .handled where item.delivery == .pending: item.delivery = .handled
            case .awaitingAcceptance: waitsForAcceptance = true
            case .started, .handled: break
            }
        } catch {
            let problem = (error as? RuntimeFailure) ?? .init(.outcomeUnknown, String(localized: "发送结果尚未确认，不会自动重发。", bundle: #bundle))
            if item.delivery != .accepted && item.delivery != .recovered {
                item.delivery = [.outcomeUnknown, .connection, .protocolError, .supervision].contains(problem.kind) ? .unknown : .rejected
            }
            if instance == origin {
                if preparedComposerSubmissionID == prompt.id { preparedComposerSubmissionID = nil }
                if connection != .blocked || failure == nil { failure = problem }
                if item.delivery == .unknown { phase = .uncertain }
            }
            // A rejected input can be restored without overwriting new typing.
            if item.delivery == .rejected, guidanceCheck == nil { recoveredDrafts.append(.init(id: prompt.id, text: prompt.text, mode: prompt.mode, files: prompt.files)) }
        }
        if startingSubmission === item { startingSubmission = nil }
        if sendingSubmission === item { sendingSubmission = nil }
        if instance == origin { regularPending = false }
        if instance == origin { captureRow(item) }
        if !waitsForAcceptance { await resolveSubmission?(prompt.id, item.delivery) }
        onControlChanged?()
        return item.delivery
    }
    public func stop() async {
        guard canStop, let runtime else { return }
        let before = settledCounter
        let awaitsSettlement = runtime.reportsStopSettlement && (activeTurn != nil || phase == .running)
        stopPending = true; phase = .stopping
        defer { stopPending = false; onControlChanged?() }
        do {
            var stopError: (any Error)?
            do { try await runtime.stop() }
            catch {
                guard awaitsSettlement else { throw error }
                stopError = error
            }
            let until = Date().addingTimeInterval(2)
            let receivesFileChanges = session?.capabilities.contains(.turnFileChanges) == true
            // A runtime may acknowledge abort before its final checkpoint reaches the controller.
            while (regularPending || (receivesFileChanges && activeTurn != nil)
                   || (awaitsSettlement && settledCounter == before && phase != .uncertain && connection == .connected))
                    && Date() < until {
                if awaitsSettlement { try Task.checkCancellation() }
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard !regularPending else { throw RuntimeFailure(.outcomeUnknown, String(localized: "仍有未完成的控制请求，不能确认停止。", bundle: #bundle)) }
            if awaitsSettlement {
                guard settledCounter == before, phase != .uncertain, connection == .connected else { return }
                if let stopError { throw stopError }
                throw RuntimeFailure(.outcomeUnknown, String(localized: "停止结果尚未确认。请结束受管进程。", bundle: #bundle))
            }
            awaitingUserStarts.removeAll()
            phase = .idle
            finishRound(status: .stopped, confirmedEndTime: true)
            interruptUnfinished()
        }
        catch {
            awaitingUserStarts.removeAll()
            let uncertainty = (error as? RuntimeFailure) ?? .init(.outcomeUnknown, String(localized: "停止结果尚未确认。请结束受管进程。", bundle: #bundle))
            if awaitsSettlement, connection == .connected, settledCounter == before {
                awaitingStopSettlement = (uncertainty, activeTurn, activeTurnUser)
            }
            failure = uncertainty
            phase = .uncertain
            finishRound(status: .uncertain, confirmedEndTime: false)
        }
    }
    @discardableResult public func disconnect(force: Bool = false) async -> Bool {
        guard !commandPending || (force && !stopPending) else { notice = String(localized: "请等待当前控制请求结束。", bundle: #bundle); return false }
        invalidateSubagentActivity()
        availableCommands = []
        guard let runtime else { connection = .disconnected; return true }
        let closingInstance = instance
        let closingConsumer = consumer
        regularPending = true; connection = .closing
        awaitingUserStarts.removeAll()
        do {
            if phase.isActive && !force { try await runtime.stop() }
            try await runtime.close(force: force)
            if runtime.finishesEventStreamOnClose { await closingConsumer?.value }
        } catch {
            guard instance == closingInstance else { return connection == .disconnected }
            if connection != .disconnected {
                invalidateSubagentActivity()
                markPendingHandoffUnknown()
                failure = (error as? RuntimeFailure) ?? .init(.supervision, String(localized: "进程清理尚未确认，不能继续执行。", bundle: #bundle))
                connection = .blocked; phase = .uncertain
                awaitingStopSettlement = nil
                discardPreparedComposerControls()
                finishRound(status: .uncertain, confirmedEndTime: false)
                interruptUnfinished(as: .uncertain)
                regularPending = false; onControlChanged?(); return false
            }
        }
        guard instance == closingInstance else { return connection == .disconnected }
        invalidateSubagentActivity()
        markPendingHandoffUnknown()
        connection = .disconnected; phase = .idle; queue = .init(); queueIsKnown = true
        consumer?.cancel(); self.runtime = nil
        discardPreparedComposerControls()
        awaitingStopSettlement = nil
        latestExpiredApproval = nil
        interactions = []; usageTask?.cancel(); usageGeneration = UUID(); usageStale = true
        finishRound(status: .uncertain, confirmedEndTime: false)
        interruptUnfinished()
        instance = nil
        regularPending = false; onControlChanged?(); return true
    }

    public var runtimeInstanceID: UUID? { runtime?.instanceID }

    public func sharedConnectionImpact() async -> RuntimeConnectionImpact? {
        await runtime?.sharedConnectionImpact()
    }

    public func forceEndSharedConnection(matching impact: RuntimeConnectionImpact) async throws -> Bool {
        try await runtime?.forceEndSharedConnection(matching: impact) ?? false
    }
    public func restoreDraft(_ id: UUID) {
        guard !isDraftEditingLocked, let index = recoveredDrafts.firstIndex(where: { $0.id == id }) else { return }
        mergeIntoDraft(recoveredDrafts.remove(at: index))
    }
    func mergeIntoDraft(_ recovered: PendingPrompt) {
        if !recovered.text.isEmpty { draft = draft.isEmpty ? recovered.text : draft + "\n\n" + recovered.text }
        for file in recovered.files ?? [] where !draftFiles.contains(file) { draftFiles.append(file) }
        mode = recovered.mode
        onControlChanged?()
    }
    public func restoreLocalState(draft: String, mode: SendMode, recovered: [PendingPrompt], files: [URL] = []) {
        guard !isDraftEditingLocked else { return }
        self.draft = draft; self.mode = mode; recoveredDrafts = recovered; draftFiles = files
        onControlChanged?()
    }
    public func showHistory(_ items: [HistoryItem], usage: RuntimeUsage? = nil, turns: [HistoryTurnInfo] = [],
                            recordedTurns: [RecordedTurnRecord] = [], recordedMessages: [RecordedMessageRecord] = []) {
        guard connection == .disconnected else { return }
        let rows = historyRows(items, turns: turns, recordedTurns: recordedTurns, recordedMessages: recordedMessages)
        Self.applyRecordedMetadata(recordedTurns: recordedTurns, recordedMessages: recordedMessages,
                                   handoffAndModelMessagesOnly: true, onto: rows)
        rowsByID = [:]
        for row in rows { rowsByID[row.id] = row }
        transcript = rows
        transcriptTurnStarts = []
        toolFailureTurnID = nil
        dismissedToolFailureIDs.removeAll()
        showingCachedHistory = false
        cachedHistoryNotice = nil
        showingCanonicalHistory = false
        self.usage = usage; usageStale = false
    }

    func resetForHandoff(to segmentID: UUID) {
        guard connection == .disconnected else { return }
        timelineSegmentID = segmentID
        lastTurnModel = nil
        receivedHistoryReplay = false
        reconnectingACPHistory = false
        session = nil
        failure = nil
        notice = nil
        usageNotice = nil
        extensionStatus = [:]
        plan = []
        showHistory([])
    }

    func reconcileLoadedSessionHistory() async {
        guard let runtime, let items = await runtime.loadedSessionHistory(),
              !receivedHistoryReplay, connection == .connected else { return }
        receive(.init(instanceID: runtime.instanceID, event: .historyReplayed(items)))
    }
    public func showCachedHistory(_ items: [CachedTranscriptItem],
                                  recordedTurns: [RecordedTurnRecord] = [],
                                  recordedMessages: [RecordedMessageRecord] = [],
                                  submissions: [SubmissionRecord] = [],
                                  notice: String? = nil) {
        guard connection == .disconnected else { return }
        showingCanonicalHistory = false
        let rows = historyRows(items.map(\.asHistoryItem))
        let currentDeliveries = Dictionary(submissions.map { ($0.id, $0.delivery) }, uniquingKeysWith: { _, latest in latest })
        var cachedEndTimes: [UUID: Set<Date>] = [:]
        for (row, cached) in zip(rows, items) {
            if row.kind == .user {
                let submissionID = cached.submissionID ?? (cached.id.hasPrefix("user:") ? UUID(uuidString: String(cached.id.dropFirst(5))) : nil)
                row.recordedSubmissionID = submissionID
                row.delivery = submissionID.flatMap { currentDeliveries[$0] } ?? cached.delivery ?? .accepted
                if let files = cached.files, !files.isEmpty {
                    row.attachedFiles = files
                    row.originalText = cached.text
                }
            }
            if let endedAt = cached.endedAt, let turn = row.turn {
                turn.endedAt = endedAt
                // Replayed rows can already contain times inferred from the
                // cache tail. Only original live assistant rows can anchor a result.
                if cached.id.hasPrefix("assistant:"), UUID(uuidString: String(cached.id.dropFirst("assistant:".count))) != nil {
                    cachedEndTimes[turn.id, default: []].insert(endedAt)
                }
            }
        }
        Self.applyRecordedMetadata(recordedTurns: recordedTurns, recordedMessages: recordedMessages,
                                   cachedEndTimes: cachedEndTimes, onto: rows)
        rowsByID = [:]
        for row in rows { rowsByID[row.id] = row }
        transcript = rows
        transcriptTurnStarts = []
        toolFailureTurnID = nil
        dismissedToolFailureIDs.removeAll()
        showingCachedHistory = !items.isEmpty
        cachedHistoryNotice = items.isEmpty ? nil : notice
        self.notice = cachedHistoryNotice
        usage = nil
        usageStale = true
    }
    private func seedHistory(_ items: [HistoryItem], turns: [HistoryTurnInfo] = [],
                             recordedTurns: [RecordedTurnRecord] = [], recordedMessages: [RecordedMessageRecord] = []) {
        let rows = historyRows(items, turns: turns, recordedTurns: recordedTurns, recordedMessages: recordedMessages)
        Self.applyRecordedMetadata(recordedTurns: recordedTurns, recordedMessages: recordedMessages,
                                   handoffAndModelMessagesOnly: true, onto: rows)
        for row in rows { rowsByID[row.id] = row }
        transcript.append(contentsOf: rows)
    }
    private func historyRows(_ items: [HistoryItem], turns: [HistoryTurnInfo] = [],
                             recordedTurns: [RecordedTurnRecord] = [], recordedMessages: [RecordedMessageRecord] = []) -> [TranscriptItem] {
        var turnByItemID: [String: TurnRecord] = [:]
        var turnByUserID: [String: TurnRecord] = [:]
        var usedRecords = Set<UUID>()
        var activeRecordedTurn: (endIndex: Int, turn: TurnRecord)?
        let usersByTime = Dictionary(grouping: items.filter { $0.kind == .user }, by: \.messageTimestampMs)
        let messagesByTime = Dictionary(grouping: recordedMessages, by: \.messageTimestampMs)
        let recordsByTool = Dictionary(grouping: recordedTurns, by: \.anchorToolCallID)
        let recordsByAssistant = Dictionary(grouping: recordedTurns, by: \.anchorAssistantTimestampMs)
        let recordsByUser = Dictionary(grouping: recordedTurns, by: \.anchorUserTimestampMs)
        let turnsByTool = Dictionary(grouping: turns, by: \.firstToolCallID)
        let turnsByAssistant = Dictionary(grouping: turns, by: \.firstAssistantTimestampMs)
        let turnsByEnd = Dictionary(grouping: turns.indices) { turns[$0].lastAssistantTimestampMs }

        func unique<T>(_ matches: [T]?) -> T? { matches?.count == 1 ? matches?.first : nil }
        func matchesHistory(_ record: RecordedMessageRecord, user: HistoryItem) -> Bool {
            UserPrompt(text: record.text, files: record.files ?? [], handoffContext: record.handoffContext).runtimeText == user.text
        }

        for (index, info) in turns.enumerated() {
            if let current = activeRecordedTurn {
                for id in info.itemIDs { turnByItemID[id] = current.turn }
                if index == current.endIndex { activeRecordedTurn = nil }
                continue
            }
            let userByTime = info.firstUserTimestampMs.flatMap { unique(usersByTime[$0]) }
            let recordByTool = info.firstToolCallID.flatMap {
                unique(turnsByTool[$0]) == nil ? nil : unique(recordsByTool[$0])
            }
            let recordByAssistant = info.firstAssistantTimestampMs.flatMap {
                unique(turnsByAssistant[$0]) == nil ? nil : unique(recordsByAssistant[$0])
            }
            let recordByUser = userByTime.flatMap { user -> RecordedTurnRecord? in
                guard let ts = user.messageTimestampMs else { return nil }
                if let messages = messagesByTime[ts] {
                    guard let message = unique(messages), matchesHistory(message, user: user) else { return nil }
                }
                return unique(recordsByUser[ts])
            }
            let match = recordByTool ?? recordByAssistant ?? recordByUser
            let record = match.flatMap { usedRecords.insert($0.id).inserted ? $0 : nil }
            // Older live records marked a recovered attempt as a failed turn. Only
            // override that badge when history confirms the exact same reply ended normally.
            let recovered = record?.status == .failed && info.status == .completed && info.hadAssistantFailure
                && info.lastAssistantTimestampMs != nil && record?.endAssistantTimestampMs == info.lastAssistantTimestampMs
            let status = recovered ? .completed : (record.flatMap { $0.status == .running ? nil : $0.status } ?? info.status)
            let turn = TurnRecord(
                id: record?.id ?? UUID(),
                status: status == .running ? .uncertain : status,
                startedAt: record?.startedAt,
                endedAt: record?.endedAt ?? info.endedAt,
                durationSeconds: record?.durationSeconds ?? info.durationSeconds,
                anchorAssistantTimestampMs: record?.anchorAssistantTimestampMs ?? info.firstAssistantTimestampMs,
                endAssistantTimestampMs: record?.endAssistantTimestampMs,
                anchorToolCallID: record?.anchorToolCallID ?? info.firstToolCallID,
                anchorUserTimestampMs: record?.anchorUserTimestampMs ?? info.firstUserTimestampMs,
                displayID: info.id,
                fileChanges: record?.fileChanges
            )
            turn.isHistoricalOutcomeMissing = status == .running
            turn.timelineSegmentID = timelineSegmentID
            turn.model = record?.model
            turn.modelChange = record?.modelChange
            turn.modelSubmissionID = record?.modelSubmissionID
            for id in info.itemIDs { turnByItemID[id] = turn }
            if let userID = info.firstUserItemID ?? userByTime?.id, turnByUserID[userID] == nil {
                turnByUserID[userID] = turn
            }
            if let endMs = record?.endAssistantTimestampMs, let endIndex = unique(turnsByEnd[endMs]), endIndex > index {
                activeRecordedTurn = (endIndex, turn)
            }
        }
        var fallbackTurn: TurnRecord?
        return items.map { item in
            let kind: TranscriptKind = switch item.kind { case .user: .user; case .assistant: .assistant; case .tool: .tool; case .notice: .notice }
            if kind == .user {
                fallbackTurn = nil
                let timestampMatch = item.messageTimestampMs.flatMap { ts in
                    unique(usersByTime[ts]) == nil ? nil : unique(messagesByTime[ts])
                }
                // Older workspaces can contain a timestamp associated with a different input.
                let matchedMessage = timestampMatch.flatMap { record in
                    matchesHistory(record, user: item) ? record : nil
                }
                let row = TranscriptItem(
                    id: item.id,
                    kind: kind,
                    text: item.text,
                    sentAt: item.sentAt ?? matchedMessage?.sentAt,
                    messageTimestampMs: item.messageTimestampMs,
                    turn: turnByUserID[item.id],
                    originalText: matchedMessage?.text ?? item.text,
                    attachedFiles: matchedMessage?.files ?? [],
                    images: item.images ?? []
                )
                row.audio = item.audio
                row.timelineSegmentID = timelineSegmentID
                row.recordedSubmissionID = matchedMessage?.id
                row.modelChange = turnByUserID[item.id]?.modelChange
                return row
            }
            let assignedTurn: TurnRecord?
            if kind == .assistant || kind == .tool {
                if let known = turnByItemID[item.id] {
                    assignedTurn = known
                    fallbackTurn = nil
                } else {
                    if fallbackTurn == nil {
                        fallbackTurn = TurnRecord(status: .uncertain, displayID: item.id)
                        fallbackTurn?.isHistoricalOutcomeMissing = true
                        fallbackTurn?.timelineSegmentID = timelineSegmentID
                    }
                    assignedTurn = fallbackTurn
                }
            } else {
                assignedTurn = nil
            }
            let row = TranscriptItem(id: item.id, kind: kind, text: item.text, tool: item.tool?.displayProjection,
                                     turn: assignedTurn, images: item.images ?? [])
            row.timelineSegmentID = timelineSegmentID
            row.audio = item.audio
            row.omittedImageCount = max(0, item.omittedImageCount ?? 0)
            row.resources = item.resources ?? []
            row.compaction = item.compaction
            row.sessionMessage = item.sessionMessage
            return row
        }
    }
    public func configurationOptions() async throws -> RuntimeConfigurationOptions {
        try await readModelMetadata { try await $0.configurationOptions() }
    }

    func modelCatalogue() async throws -> [RuntimeModel] {
        try await readModelMetadata { try await $0.modelCatalogue() }
    }

    func thinkingLevels() async throws -> [String] {
        try await readModelMetadata { try await $0.thinkingLevels() }
    }

    private func readModelMetadata<Value: Sendable>(_ read: @MainActor (any AgentRuntime) async throws -> Value) async throws -> Value {
        guard connection == .connected, let runtime else { throw RuntimeFailure(.setup, String(localized: "会话尚未连接。", bundle: #bundle)) }
        let source = runtime.instanceID
        runtimeReads += 1; onRuntimeActivityChanged?()
        defer { runtimeReads -= 1; onRuntimeActivityChanged?() }
        let value = try await read(runtime)
        guard connection == .connected, instance == source else { throw RuntimeFailure(.connection, String(localized: "会话连接已变化，请重试模型查询。", bundle: #bundle)) }
        return value
    }
    public func configure(_ selection: RuntimeSelection) async -> Bool {
        guard connection == .connected, !commandPending, phase == .idle, let runtime else { return false }
        regularPending = true
        usageGeneration = UUID()
        usageStale = true
        defer { regularPending = false; onControlChanged?(); scheduleUsage() }
        do { acceptSessionSnapshot(try await runtime.applyConfiguration(selection)); failure = nil; return true }
        catch {
            failure = error as? RuntimeFailure ?? .init(.outcomeUnknown, String(localized: "模型配置结果不明，请重新连接核对。", bundle: #bundle))
            if let confirmed = try? await runtime.currentSession() { acceptSessionSnapshot(confirmed) }
            if failure?.kind == .outcomeUnknown { phase = .uncertain }
            return false
        }
    }
    @discardableResult public func setRuntimeMode(_ modeID: String) async -> Bool {
        guard connection == .connected, !commandPending, phase == .idle, let runtime else { return false }
        regularPending = true
        defer { regularPending = false; onControlChanged?() }
        do {
            acceptSessionSnapshot(try await runtime.setMode(modeID))
            failure = nil
            return true
        } catch {
            failure = error as? RuntimeFailure ?? .init(.outcomeUnknown, String(localized: "模式切换结果不明，请重新连接核对。", bundle: #bundle))
            if let confirmed = try? await runtime.currentSession() { acceptSessionSnapshot(confirmed) }
            if failure?.kind == .outcomeUnknown { phase = .uncertain }
            return false
        }
    }

    public func stopSubagent(_ childID: String) async throws {
        guard connection == .connected, let runtime else {
            throw RuntimeFailure(.connection, String(localized: "会话尚未连接。", bundle: #bundle))
        }
        guard let child = subagents.first(where: { $0.id == Data(childID.utf8) }), child.canCancel else {
            throw RuntimeFailure(.setup, String(localized: "会话尚未连接。", bundle: #bundle))
        }
        guard let source = liveChildSourceID(child) else { throw CancellationError() }
        try await runtime.stopSubagent(source)
    }

    public func setBooleanOption(_ id: String, value: Bool) async throws {
        try await applySessionConfigurationOption { try await $0.setBooleanOption(id, value: value) }
    }

    public func setSelectOption(_ id: String, value: String) async throws {
        try await applySessionConfigurationOption { try await $0.setSelectOption(id, value: value) }
    }

    private func applySessionConfigurationOption(
        _ apply: (any AgentRuntime) async throws -> RuntimeSession
    ) async throws {
        guard connection == .connected, !commandPending, let runtime else {
            throw RuntimeFailure(.connection, String(localized: "会话尚未连接。", bundle: #bundle))
        }
        let source = runtime.instanceID
        regularPending = true
        defer {
            if instance == source, connection != .closing {
                regularPending = false
                onControlChanged?()
            }
        }
        let snapshot = try await apply(runtime)
        guard instance == source, connection == .connected else { throw CancellationError() }
        acceptSessionSnapshot(snapshot)
    }

    private func invalidateSubagentActivity() {
        for key in Array(liveChildren.keys) { Self.clearSubagentActivity(&liveChildren[key]!) }
        for index in subagents.indices {
            Self.clearSubagentActivity(&subagents[index])
        }
    }

    private static func clearSubagentActivity(_ child: inout RuntimeSubagent) {
        if child.state != "idle" { child.state = nil }
        child.canCancel = false
        child.booleanOptions = []
        child.selectOptions = []
        child.thought = nil
    }

    private var hasRootInteractions: Bool { interactions.contains { $0.subagentID == nil } }

    private func acceptSessionSnapshot(_ snapshot: RuntimeSession) {
        if let session, session.id == snapshot.id, session.configurationRevision > snapshot.configurationRevision { return }
        session = snapshot
    }
    public var noticeExcludingExpiredInteraction: String? {
        notice == Self.expiredInteractionNotice ? nil : notice
    }

    public var noticeExcludingComposerPills: String? {
        guard let notice = noticeExcludingExpiredInteraction else { return nil }
        return showingCachedHistory && notice == cachedHistoryNotice ? nil : notice
    }

    private static var expiredInteractionNotice: String {
        String(localized: "扩展交互已过期，未提交过期回复。", bundle: #bundle)
    }
    public func didExpire(_ request: RuntimeInteraction) -> Bool {
        expiredInteraction(for: request) != nil
    }
    public func expiredInteraction(for request: RuntimeInteraction) -> RuntimeInteraction? {
        // The lookup index itself is not observable; the transcript publishes new rows.
        _ = transcript
        let expired = rowsByID[Self.expiryRowID(request.id)]?.expiredInteraction
        return expired?.instanceID == request.instanceID ? expired : nil
    }
    private static func expiryRowID(_ id: String) -> String { "expired-interaction:\(id)" }
    public func cancelInteractions() async { await runtime?.cancelInteractions() }
    @discardableResult public func reply(_ request: RuntimeInteraction, _ response: InteractionResponse) async -> Bool {
        guard !replying, phase != .stopping, request.instanceID == instance,
              interactions.contains(where: { $0.id == request.id }), let runtime else { return false }
        replying = true; onRuntimeActivityChanged?()
        defer { replying = false; onRuntimeActivityChanged?() }
        do { try await runtime.respond(to: request, with: response); return true }
        catch let problem as RuntimeFailure where problem.kind == .unsupportedInteraction { notice = problem.detail }
        catch { failure = .init(.outcomeUnknown, String(localized: "交互回复结果不明，请停止任务并核对运行时状态。", bundle: #bundle)); phase = .uncertain }
        return false
    }
    public func refreshUsage() async {
        guard connection == .connected, !usageLoading, let runtime else { return }
        let generation = usageGeneration; usageLoading = true
        runtimeReads += 1; onRuntimeActivityChanged?()
        defer {
            if generation == usageGeneration { usageLoading = false }
            runtimeReads -= 1; onRuntimeActivityChanged?()
        }
        do {
            let value = try await runtime.usage()
            guard generation == usageGeneration, instance == runtime.instanceID, value.sessionID == session?.id else { return }
            usage = value; usageStale = phase != .idle; usageNotice = nil
        } catch { if generation == usageGeneration { usageNotice = String(localized: "运行时统计暂不可用，未将缺失数据计作零。", bundle: #bundle) } }
    }
    private func scheduleUsage() {
        usageTask?.cancel()
        usageTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            await self?.refreshUsage()
        }
    }
    private func append(_ item: TranscriptItem) {
        item.timelineSegmentID = timelineSegmentID
        rowsByID[item.id] = item
        transcript.append(item)
    }
    private func interruptUnfinished(as state: ToolState = .interrupted) {
        for item in transcript {
            item.streaming = false
            if item.tool?.state == .running {
                item.tool?.state = state
                if var receipt = runningToolReceipts.removeValue(forKey: item.id) {
                    receipt.state = state
                    captureRow(item, receivedTool: receipt, partial: state == .uncertain)
                }
            }
        }
    }

    private func resolveRuntimeAcceptance(_ id: UUID, as acceptance: RuntimePromptAcceptance) {
        guard let item = rowsByID["user:\(id)"], let prompt = item.submission else { return }
        if item.delivery != .pending {
            // Disconnect can be observed before the response to this same prompt.
            let isHandoffResolution = item.delivery == .unknown && prompt.handoffContext != nil
            // ACP can acknowledge the local write before rejecting the remote request.
            let isOrdinaryRejection = item.delivery == .accepted && prompt.handoffContext == nil && acceptance == .rejected
            guard isHandoffResolution || isOrdinaryRejection else { return }
            if case .unknown = acceptance { return }
        }
        switch acceptance {
        case .accepted: item.delivery = .accepted
        case .unknown: item.delivery = .unknown
        case .rejected:
            item.delivery = .rejected
            recoveredDrafts.append(.init(id: id, text: prompt.text, mode: prompt.mode, files: prompt.files))
        }
        captureRow(item)
        let delivery = item.delivery
        Task { [weak self, weak item] in
            guard let self, let item, rowsByID[item.id] === item, item.delivery == delivery else { return }
            await resolveSubmission?(id, delivery)
        }
    }

    func canReviewHandoffSubmission(_ id: UUID) -> Bool {
        guard let item = rowsByID["user:\(id)"], item.submission?.handoffContext != nil else { return true }
        return item.delivery == .unknown
    }

    func finishHandoffSubmissionReview(_ id: UUID, delivery: DeliveryState) {
        if let item = rowsByID["user:\(id)"], item.delivery == .unknown { item.delivery = delivery }
    }

    private func markPendingHandoffUnknown() {
        for item in transcript where item.delivery == .pending {
            guard let prompt = item.submission, prompt.handoffContext != nil else { continue }
            resolveRuntimeAcceptance(prompt.id, as: .unknown)
        }
    }
    private func startRound(startingWith submitted: TranscriptItem? = nil, allowWhileStopping: Bool = false) {
        guard phase != .uncertain, awaitingStopSettlement == nil, !isStopping || allowWhileStopping else { return }
        let user = submitted ?? startingSubmission
        if let turn = activeTurn {
            // An acknowledgement may arrive after the execution-start event.
            if let user, activeTurnUser == nil, let last = transcriptTurnStarts.indices.last {
                let start = transcriptTurnStarts[last]
                if start.precedingItemID == user.id || (!activeTurnHasVisibleOutput && transcript.last === user) {
                    activeTurnUser = user
                    user.historyTurn = turn
                    turn.anchorUserTimestampMs = user.messageTimestampMs
                    attachModelChange(turn, to: user)
                    if start.precedingItemID != user.id {
                        transcriptTurnStarts[last] = .init(turn: turn, precedingItemID: user.id)
                    }
                }
            }
            return
        }
        failedModelInput = nil
        latestExpiredApproval = nil
        let turn = TurnRecord(id: UUID(), status: .running, startedAt: clock.now(), monotonicStart: clock.monotonicNow())
        turn.timelineSegmentID = timelineSegmentID
        turn.anchorUserTimestampMs = user?.messageTimestampMs
        turn.modelSubmissionID = user?.submissionID
        if let instance { guidanceBoundary?(instance, user?.submissionID, false) }
        activeTurn = turn
        user?.historyTurn = turn
        onHistoryChange?(nil, [], [turn.historyRecord], false, false)
        activeTurnUser = user
        activeTurnHadFailure = false
        activeTurnHasVisibleOutput = false
        toolFailureTurnID = turn.id
        dismissedToolFailureIDs.removeAll()
        // A queued user message may precede more output from the previous turn.
        transcriptTurnStarts.append(.init(turn: turn, precedingItemID: transcript.last?.id))
    }

    private func attachModelChange(_ turn: TurnRecord, to user: TranscriptItem) {
        turn.modelSubmissionID = user.submissionID
        guard let change = turn.modelChange else { return }
        user.modelChange = change
    }

    private var foregroundOutputTurn: TurnRecord? {
        activeTurn ?? awaitingStopSettlement?.turn
    }

    private func confirmTurnModel() {
        guard let turn = foregroundOutputTurn, turn.model == nil, let current = SessionTurnModel(session) else { return }
        // Some runtimes announce a run before the request is accepted.
        turn.model = current
        if let previous = lastTurnModel, !previous.matches(current) {
            turn.modelChange = .init(previous: previous, current: current)
            if let user = activeTurnUser ?? awaitingStopSettlement?.user { attachModelChange(turn, to: user) }
        }
        lastTurnModel = current
    }

    private func startDequeuedFollowUp(_ consumed: [TranscriptItem]) {
        guard (!isStopping || phase == .stopping), phase != .uncertain,
              !consumed.contains(where: { $0.submission?.mode == .steer }),
              let user = consumed.first(where: { $0.submission?.mode == .followUp }),
              activeTurnUser !== user else { return }
        finishRound(status: activeTurnHadFailure ? .failed : .completed, confirmedEndTime: true)
        startRound(startingWith: user, allowWhileStopping: phase == .stopping)
    }

    private func updateQueue(_ next: RuntimeQueue) {
        let previous = queue
        queue = next
        queueIsKnown = true
        guard connection == .connected, phase != .uncertain else { return }
        // Clearing the queue during stop emits an empty snapshot without executing queued rows.
        guard !isStopping || !next.isEmpty else { return }

        struct Slot: Hashable {
            let lane: SendMode
            let text: String
        }
        func counts(_ snapshot: RuntimeQueue) -> [Slot: Int] {
            let steering = snapshot.steering.map { Slot(lane: .steer, text: $0) }
            let followUp = snapshot.followUp.map { Slot(lane: .followUp, text: $0) }
            return Dictionary((steering + followUp).map { ($0, 1) }, uniquingKeysWith: +)
        }
        func reserve(_ item: TranscriptItem, in lane: SendMode, from slots: inout [Slot: Int]) -> Bool {
            let slot = Slot(lane: lane, text: item.text)
            let count = slots[slot, default: 0]
            guard count > 0 else { return false }
            slots[slot] = count - 1
            return true
        }

        let queued = transcript.filter { $0.delivery == .queued }
        let current = counts(next)
        var remaining = current
        // The acknowledgement can overtake older snapshots. Only a row already
        // observed in the queue can be consumed. Identical entries leave FIFO.
        let consumed = Array(queued.reversed().filter { item in
            guard let lane = item.observedQueueLane else { return false }
            return !reserve(item, in: lane, from: &remaining)
        }.reversed())
        for item in consumed { item.delivery = .accepted }
        awaitingUserStarts.append(contentsOf: consumed)
        startDequeuedFollowUp(consumed)
        for item in consumed { captureRow(item) }

        let earlier = counts(previous)
        var added = current
        for (slot, count) in earlier {
            added[slot] = max(0, added[slot, default: 0] - count)
        }
        let unobserved = queued.filter { $0.observedQueueLane == nil }
        for item in unobserved {
            guard let lane = item.submission?.mode, reserve(item, in: lane, from: &added) else { continue }
            item.observedQueueLane = lane
        }
        if let pending = sendingSubmission, pending.delivery == .pending,
           let lane = pending.submission?.mode, reserve(pending, in: lane, from: &added) {
            pending.observedQueueLane = lane
            pending.delivery = .queued
            if startingSubmission === pending { startingSubmission = nil }
        }
        // Preserve cross-lane matching for acknowledged inputs.
        for item in unobserved where item.observedQueueLane == nil {
            guard let mode = item.submission?.mode else { continue }
            let lane: SendMode = mode == .steer ? .followUp : .steer
            if reserve(item, in: lane, from: &added) { item.observedQueueLane = lane }
        }
    }

    private func recordUserStart(timestamp: Int64, text: String?) {
        guard connection == .connected, phase != .uncertain else { return }
        let sender: TranscriptItem
        var dequeued = false
        if !awaitingUserStarts.isEmpty {
            let matches = awaitingUserStarts.indices.filter { text == nil || awaitingUserStarts[$0].text == text }
            guard let first = matches.first else { return }
            // Equal payloads in one lane are consumed FIFO. Across lanes the queue snapshot alone cannot disambiguate them.
            guard matches.count == 1 || (text != nil && matches.allSatisfy {
                awaitingUserStarts[$0].submission?.mode == awaitingUserStarts[first].submission?.mode
            }) else { return }
            sender = awaitingUserStarts.remove(at: first)
            dequeued = true
        } else if !activeTurnHasVisibleOutput, let starting = activeTurnUser ?? startingSubmission,
                  starting.delivery != .queued, starting.messageTimestampMs == nil, text == nil || starting.text == text {
            sender = starting
        } else if isStopping {
            // An empty queue snapshot during stop can hide a final pre-stop dequeue until its user start arrives.
            let queued = transcript.filter {
                $0.kind == .user && $0.delivery == .queued && $0.messageTimestampMs == nil
                    && (text == nil || $0.text == text)
            }
            let preferred = queued.filter { $0.observedQueueLane != nil }
            let candidates = preferred.isEmpty ? queued : preferred
            guard let first = candidates.first else { return }
            guard candidates.count == 1 || (text != nil && candidates.allSatisfy {
                $0.submission?.mode == first.submission?.mode
            }) else { return }
            first.delivery = .accepted
            sender = first
            dequeued = true
        } else {
            return
        }
        if dequeued && activeTurnHasVisibleOutput { startDequeuedFollowUp([sender]) }
        guard sender.messageTimestampMs == nil, let promptID = sender.submission?.id else { return }
        sender.messageTimestampMs = timestamp
        if activeTurnUser === sender { activeTurn?.anchorUserTimestampMs = timestamp }
        captureRow(sender)
        onUserMessageTimestamp?(promptID, timestamp)
    }

    private func recoverQueuedDrafts(_ drafts: [PendingPrompt]) -> [PendingPrompt] {
        struct Slot: Hashable {
            let mode: SendMode
            let text: String
        }
        var exactCounts: [Slot: Int] = [:]
        for draft in drafts { exactCounts[Slot(mode: draft.mode, text: draft.text), default: 0] += 1 }
        // When the runtime drains its FIFO queue, the remaining entries are the trailing ones.
        var claimedIDs = Set<String>()
        var exactMatches: [Slot: [TranscriptItem]] = [:]
        for item in transcript.reversed() where item.kind == .user && item.delivery == .queued {
            guard let mode = item.submission?.mode else { continue }
            let slot = Slot(mode: mode, text: item.text)
            let needed = exactCounts[slot, default: 0]
            guard needed > 0 else { continue }
            exactCounts[slot] = needed - 1
            claimedIDs.insert(item.id)
            exactMatches[slot, default: []].append(item)
        }
        for key in exactMatches.keys { exactMatches[key]?.reverse() }

        var matchedRows: [Int: TranscriptItem] = [:]
        var unmatchedIndices: [Int] = []
        var pendingAvailable = sendingSubmission.flatMap { $0.delivery == .pending ? $0 : nil }
        for (index, draft) in drafts.enumerated() {
            let slot = Slot(mode: draft.mode, text: draft.text)
            if var list = exactMatches[slot], !list.isEmpty {
                matchedRows[index] = list.removeFirst()
                exactMatches[slot] = list
            } else if let pending = pendingAvailable,
                      pending.submission?.mode == draft.mode, pending.text == draft.text {
                matchedRows[index] = pending
                pendingAvailable = nil
            } else {
                unmatchedIndices.append(index)
            }
        }

        if !unmatchedIndices.isEmpty {
            var crossCounts: [String: Int] = [:]
            for index in unmatchedIndices { crossCounts[drafts[index].text, default: 0] += 1 }
            var crossMatches: [String: [TranscriptItem]] = [:]
            for item in transcript.reversed() where item.kind == .user && item.delivery == .queued && !claimedIDs.contains(item.id) {
                let needed = crossCounts[item.text, default: 0]
                guard needed > 0 else { continue }
                crossCounts[item.text] = needed - 1
                claimedIDs.insert(item.id)
                crossMatches[item.text, default: []].append(item)
            }
            for key in crossMatches.keys { crossMatches[key]?.reverse() }
            for index in unmatchedIndices {
                let text = drafts[index].text
                if var list = crossMatches[text], !list.isEmpty {
                    matchedRows[index] = list.removeFirst()
                    crossMatches[text] = list
                }
            }
        }

        return drafts.enumerated().map { index, draft in
            guard let row = matchedRows[index] else { return draft }
            row.delivery = .recovered
            captureRow(row)
            if let prompt = row.submission {
                return .init(id: prompt.id, text: prompt.text, mode: draft.mode, files: prompt.files)
            }
            return draft
        }
    }

    private func finishRound(status: TurnStatus, confirmedEndTime: Bool) {
        guard let turn = activeTurn else { return }
        flushHistoryChanges()
        turn.status = status
        turn.liveStage = .running
        turn.thoughtText = ""
        if status == .failed || status == .uncertain {
            turn.failure = self.failure
        }
        if confirmedEndTime {
            let endedAt = clock.now()
            turn.endedAt = endedAt
            turn.durationSeconds = turn.elapsedTime(at: endedAt, monotonicNow: clock.monotonicNow())
        } else {
            turn.endedAt = nil
            turn.durationSeconds = nil
        }
        if status == .failed, failure?.kind == .model {
            failedModelInput = activeTurnUser
        }
        activeTurn = nil
        activeTurnUser = nil
        activeTurnHadFailure = false
        activeTurnHasVisibleOutput = false
        onHistoryChange?(nil, [], [turn.historyRecord], false, false)
        if let instance { guidanceBoundary?(instance, turn.modelSubmissionID, true) }
        onTurnFinished?(turn)
    }
    /// Public for deterministic contract tests; every event carries its origin.
    public func receive(_ envelope: RuntimeEnvelope) {
        receive(envelope, background: false)
    }

    private func discardPreparedComposerControls() {
        guard isPreparingACPComposerControls else { return }
        isPreparingACPComposerControls = false
        preparedComposerSubmissionID = nil
        pendingSessionInfo = nil
        session = nil
        notice = nil
        liveNotices = []
    }

    private func publishPendingSessionInfo() {
        guard let info = pendingSessionInfo else { return }
        pendingSessionInfo = nil
        if RuntimeConfigurationID.matches(info.sessionID, session?.id) { onSessionInfoUpdated?(info) }
    }

    private func acceptsComposerDiscoveryEvent(_ event: AgentEvent, background: Bool) -> Bool {
        switch event {
        case .phase(.running), .runStarted:
            // The ACP adapter publishes the turn start after writing the first
            // user's prompt. Earlier unsolicited output stays outside the draft.
            guard !background, preparedComposerSubmissionID != nil else { return false }
            preparedComposerSubmissionID = nil
            isPreparingACPComposerControls = false
            publishPendingSessionInfo()
            return true
        case .batch, .notice, .liveNotice, .failure, .disconnected, .interaction, .interactionUpdated,
             .interactionEnded, .sessionUpdated, .sessionInfoUpdated, .availableCommandsUpdated, .usageUpdated:
            return true
        default:
            return false
        }
    }

    private func receive(_ envelope: RuntimeEnvelope, background: Bool) {
        guard envelope.instanceID == instance,
              !isPreparingACPComposerControls || acceptsComposerDiscoveryEvent(envelope.event, background: background)
        else { return }
        if !dirtyHistoryOrder.isEmpty {
            switch envelope.event {
            case .textDelta, .batch, .backgroundOutput: break
            default: flushHistoryChanges()
            }
        }
        switch envelope.event {
        case .promptAcceptance(let id, let acceptance):
            resolveRuntimeAcceptance(id, as: acceptance)
        case .promptConfirmed(let id):
            if let prompt = rowsByID["user:\(id)"]?.submission { onPromptConfirmed?(prompt) }
        case .batch(let events):
            for event in events { receive(.init(instanceID: envelope.instanceID, event: event), background: background) }
            return
        case .backgroundOutput(let events):
            for event in events { receive(.init(instanceID: envelope.instanceID, event: event), background: true) }
            return
        case .phase(let phase):
            guard awaitingStopSettlement == nil else { return }
            if hasRootInteractions && phase != .stopping { phaseBeforeWaiting = phase }
            else if self.phase != .stopping || phase == .stopping { self.phase = phase }
            if phase == .running { startRound() }
            if phase == .running || phase == .compacting { usageStale = true }
            if phase == .compacting {
                usageGeneration = UUID()
                let window = usage?.context?.window
                usage?.context = .init(window: window)
            }
        case .runStarted:
            startRound()
        case .userMessageTimestamp(let ts, let text):
            recordUserStart(timestamp: ts, text: text)
        case .assistantMessageIdentity(let id, let sourceID):
            rowsByID["assistant:\(id)"]?.sourceMessageID = sourceID
        case .assistantStarted(let id):
            if !background {
                awaitingUserStarts.removeAll()
                startRound()
                confirmTurnModel()
            }
            if rowsByID["assistant:\(id)"] == nil {
                append(.init(id: "assistant:\(id)", kind: .assistant, streaming: !background, turn: background ? nil : foregroundOutputTurn))
            }
        case .assistantTimestamp(let id, let ms):
            guard !background else { return }
            let turn = if let row = rowsByID["assistant:\(id)"] { row.turn } else { foregroundOutputTurn }
            if let turn {
                if turn.anchorAssistantTimestampMs == nil { turn.anchorAssistantTimestampMs = ms }
                turn.endAssistantTimestampMs = ms
            }
        case .textDelta(let id, let index, let delta):
            if let row = rowsByID["assistant:\(id)"] {
                row.append(index: index, delta: delta)
                if !background, row.hasVisibleText {
                    activeTurnHasVisibleOutput = true
                    if delta.contains(where: { !$0.isWhitespace }) { activeTurn?.liveStage = .streaming }
                }
            }
        case .assistantImage(let id, let data):
            if let row = rowsByID["assistant:\(id)"] {
                row.images.append(TranscriptImage(data: data))
                if !background {
                    activeTurnHasVisibleOutput = true
                    activeTurn?.liveStage = .streaming
                }
            }
        case .assistantAudio(let id, let audio):
            if let row = rowsByID["assistant:\(id)"] {
                row.audio = audio
                if !background {
                    activeTurnHasVisibleOutput = true
                    activeTurn?.liveStage = .streaming
                }
            }
        case .assistantResource(let id, let link):
            if let row = rowsByID["assistant:\(id)"], row.resources.count < RuntimeResourceLink.maximumPerMessage {
                row.resources.append(link)
                if !background {
                    activeTurnHasVisibleOutput = true
                    activeTurn?.liveStage = .streaming
                }
            }
        case .assistantCompleted(let id, let text):
            if !background { awaitingUserStarts.removeAll() }
            let key = "assistant:\(id)"
            if text.isEmpty && rowsByID[key]?.hasMedia != true {
                transcript.removeAll { $0.id == key }; rowsByID.removeValue(forKey: key)
            }
            else if let item = rowsByID[key] {
                item.text = text
                item.streaming = false
                if !background {
                    confirmTurnModel()
                    activeTurnHasVisibleOutput = true
                }
            }
            else {
                if !background {
                    startRound()
                    confirmTurnModel()
                    activeTurnHasVisibleOutput = true
                }
                append(.init(id: key, kind: .assistant, text: text, turn: background ? nil : foregroundOutputTurn))
            }
        case .assistantAttemptFailed(let id, let failure):
            if !background { startRound() }
            let key = "assistant-attempt-failed:\(id)"
            if rowsByID[key] == nil {
                append(.init(id: key, kind: .notice, text: failure.detail, turn: background ? nil : foregroundOutputTurn))
                if !background { activeTurnHasVisibleOutput = true }
            }
        case .tool(let tool):
            if !background {
                startRound()
                confirmTurnModel()
                if let turn = foregroundOutputTurn, turn.anchorToolCallID == nil { turn.anchorToolCallID = tool.id }
                activeTurn?.liveStage = .running
                activeTurnHasVisibleOutput = true
            }
            let key = "tool:\(tool.id)"
            if onHistoryChange != nil { runningToolReceipts[key] = tool.state == .running ? tool : nil }
            rootChildLinks[key] = tool.sessionReferences
            let preview = toolForLiveChildLinks(tool.displayProjection)
            if let row = rowsByID[key] { if row.tool != preview { row.tool = preview } }
            else { append(.init(id: key, kind: .tool, tool: preview, turn: background ? nil : foregroundOutputTurn)) }
        case .thought(let text):
            guard !background else { return }
            if let text, !text.isEmpty {
                startRound()
                confirmTurnModel()
                activeTurn?.thoughtText = text
                activeTurn?.liveStage = .thinking
            } else {
                activeTurn?.thoughtText = ""
            }
        case .plan(let entries):
            plan = entries
        case .queue(let queue):
            updateQueue(queue)
        case .turnFileChanges(let changes):
            if !background { foregroundOutputTurn?.fileChanges = changes }
        case .settled(let aborted):
            awaitingUserStarts.removeAll()
            let wasAwaitingStopSettlement = awaitingStopSettlement != nil
            if let pending = awaitingStopSettlement {
                awaitingStopSettlement = nil
                if failure == pending.failure { failure = nil }
                if activeTurn == nil, let turn = pending.turn {
                    activeTurn = turn
                    activeTurnUser = pending.user
                    turn.failure = nil
                }
            }
            if let activeTurn, latestExpiredApproval?.turn === activeTurn {
                activeTurn.interruptedByApprovalTimeout = aborted && !isStopping && !wasAwaitingStopSettlement
                if !activeTurn.interruptedByApprovalTimeout { latestExpiredApproval = nil }
            }
            settledCounter += 1; phaseBeforeWaiting = .idle; phase = hasRootInteractions ? .waitingInput : .idle
            let status: TurnStatus = aborted ? .stopped : (activeTurnHadFailure ? .failed : .completed)
            finishRound(status: status, confirmedEndTime: true)
            interruptUnfinished(); scheduleUsage()
        case .recoveredDrafts(let operation, let drafts):
            if recoveredOperations.insert(operation).inserted {
                recoveredDrafts.append(contentsOf: recoverQueuedDrafts(drafts))
            }
        case .identifiedPlan(let update):
            if let index = identifiedPlans.firstIndex(where: { $0.id == update.id }) {
                identifiedPlans[index] = update
            } else {
                identifiedPlans.append(update)
            }
        case .identifiedPlanRemoved(let id):
            identifiedPlans.removeAll { $0.id == id }
        case .contextCompaction(let update):
            if let row = rowsByID[update.id] {
                row.compaction = update
            } else {
                let row = TranscriptItem(id: update.id, kind: .notice, turn: background ? nil : foregroundOutputTurn)
                row.compaction = update
                append(row)
            }
        case .sessionMessage(let update):
            if let row = rowsByID[update.id] {
                row.sessionMessage = update
            } else {
                let row = TranscriptItem(id: update.id, kind: .notice, turn: background ? nil : foregroundOutputTurn)
                row.sessionMessage = update
                append(row)
            }
        case .subagentUpdated(var update):
            if let onHistoryChange {
                let changed = update.historyChanges ?? update.history
                let writes = changed.map { historyWrite($0, replay: update.historyIsReplay) }
                let child = HistoryChildSource(id: update.sessionID, parentID: update.parentID,
                                               title: update.title, state: update.state, stopReason: update.stopReason)
                if !update.precedingReplayChanges.isEmpty {
                    let replay = update.precedingReplayChanges.map { historyWrite($0, replay: true) }
                    onHistoryChange(child, replay, [], true, true)
                }
                onHistoryChange(child, writes, [], update.historyIsReplay, update.historyIsReplay)
            }
            if !update.historyIsReplay {
                for item in update.historyChanges ?? update.history {
                    let key = historyWrite(item, replay: false).sourceID
                    liveChildRows[update.id, default: .init()].put(item.displayProjection, for: key)
                    if let local = liveHistoryBinding.flatMap({ localChild(update.sessionID, in: $0) }) {
                        applyLiveChildRow(item, key: key, to: local)
                    }
                }
            }
            update.discardCapturePayloads()
            if connection == .closing || connection == .disconnected || connection == .blocked {
                Self.clearSubagentActivity(&update)
            }
            liveChildren[update.id] = update
            projectChildUpdate(update)
        case .subagentsDiscarded:
            liveChildren.removeAll()
            liveChildRows.removeAll()
            rebuildChildren()
        case .subagentElicitationCompleted(let id):
            let name = liveSubagentTitle(id) ?? id
            notice = String(localized: "子会话「\(name)」已完成外部交互。")
        case .liveNotice(let update):
            liveNotices.append(update)
            if liveNotices.count > 12 { liveNotices.removeFirst() }
        case .notice(let text): notice = text
        case .failure(let failure):
            self.failure = failure
            activeTurnHadFailure = true
            if failure.kind.leavesTurnOutcomeUnknown {
                awaitingStopSettlement?.turn?.failure = failure
                phase = .uncertain
                awaitingUserStarts.removeAll()
                finishRound(status: .uncertain, confirmedEndTime: false)
                interruptUnfinished(as: .uncertain)
            }
        case .disconnected(let confirmed):
            discardPreparedComposerControls()
            awaitingStopSettlement = nil
            invalidateSubagentActivity()
            availableCommands = []
            markPendingHandoffUnknown()
            awaitingUserStarts.removeAll()
            latestExpiredApproval = nil
            connection = confirmed ? .disconnected : .blocked
            phase = .uncertain; queueIsKnown = false; interactions = []; usageStale = true; usageGeneration = UUID(); usageLoading = false
            finishRound(status: .uncertain, confirmedEndTime: false)
            interruptUnfinished(as: confirmed ? .interrupted : .uncertain)
        case .interaction(let request):
            guard request.instanceID == instance, !interactions.contains(where: { $0.id == request.id }) else { return }
            if request.subagentID != nil {
                interactions.append(request)
                if request.isPermissionApproval { onApprovalRequested?(request) }
                onControlChanged?()
                return
            }
            if !hasRootInteractions { phaseBeforeWaiting = phase }
            interactions.append(request)
            if phase != .stopping {
                phase = .waitingInput
                if request.isPermissionApproval {
                    activeTurn?.liveStage = .waitingApproval
                    onApprovalRequested?(request)
                }
            }
        case .interactionUpdated(let request):
            guard request.instanceID == instance, request.isPermissionApproval,
                  let index = interactions.firstIndex(where: { $0.id == request.id }),
                  interactions[index].permissionContext?.awaitingToolDetails == true else { return }
            interactions[index] = request
        case .interactionEnded(let id, let reason):
            if reason == .expired, isPreparingACPComposerControls {
                notice = Self.expiredInteractionNotice
            } else if reason == .expired, let request = interactions.first(where: { $0.id == id }) {
                // Record the request, not any prefilled or user-entered reply.
                let expired = RuntimeInteraction(instanceID: request.instanceID, requestID: request.requestID,
                                                 kind: request.kind, title: request.title, message: request.message,
                                                 options: request.options, expiresAt: request.expiresAt,
                                                 createdAt: request.createdAt,
                                                 toolApproval: request.toolApproval,
                                                 permissionOptions: request.permissionOptions,
                                                 permissionContext: request.permissionContext)
                if let childID = request.subagentID {
                    let label = liveSubagentTitle(childID) ?? childID
                    liveNotices.append(.init(severity: "warning", title: label, detail: Self.expiredInteractionNotice))
                    if liveNotices.count > 12 { liveNotices.removeFirst() }
                    interactions.removeAll { $0.id == id }
                    onControlChanged?()
                    return
                }
                let summary = Self.expiredInteractionNotice
                let row = TranscriptItem(id: Self.expiryRowID(id), kind: .notice, text: "\(summary) \(request.title)",
                                         turn: activeTurn, expiredInteraction: expired)
                append(row)
                if request.isPermissionApproval, activeTurn != nil, !isStopping,
                   let runtimeID = session?.runtimeID, RuntimeAgentProfile.isACPRuntimeID(runtimeID) {
                    latestExpiredApproval = row
                }
                notice = summary
            }
            interactions.removeAll { $0.id == id }
            if !hasRootInteractions && phase == .waitingInput { phase = phaseBeforeWaiting }
        case .suggestedDraft(let text):
            recoveredDrafts.append(.init(text: text, mode: .steer)); notice = String(localized: "扩展提供的输入已保留为草稿，没有覆盖编辑框。", bundle: #bundle)
        case .extensionStatus(let key, let value):
            if value == nil { extensionStatus.removeValue(forKey: key) }
            else if extensionStatus.count < 32 || extensionStatus[key] != nil { extensionStatus[key] = value }
        case .sessionUpdated(let updated):
            acceptSessionSnapshot(updated)
        case .sessionInfoUpdated(let info):
            if connection == .connecting || isPreparingACPComposerControls {
                if let session, !RuntimeConfigurationID.matches(info.sessionID, session.id) { return }
                if pendingSessionInfo == nil { pendingSessionInfo = info }
                else { pendingSessionInfo?.merge(info) }
            } else if connection == .connected, RuntimeConfigurationID.matches(info.sessionID, session?.id) {
                onSessionInfoUpdated?(info)
            }
        case .availableCommandsUpdated(let commands):
            if connection == .connected || connection == .connecting { availableCommands = commands }
        case .historyReplayed(let items):
            // Replay from session/load replaces any offline display cache without triggering live turn notifications.
            guard !receivedHistoryReplay, activeTurn == nil, !items.isEmpty else { return }
            receivedHistoryReplay = true
            if let onHistoryChange {
                let writes = items.map { historyWrite($0, replay: true, unlinkedUser: $0.kind == .user) }
                onHistoryChange(nil, writes, [], true, true)
            }
            if showingCanonicalHistory, onHistoryChange != nil {
                // Keep the durable prefix. The host will append only records admitted by the store's merge.
                needsCanonicalReplayRefresh = true
                pendingReplayMetadata = nil
                pendingReplayRecordedTurns = []
                pendingReplayRecordedMessages = []
                onControlChanged?()
                return
            }
            let rows = historyRows(items)
            let cachedSegments = pendingReplayMetadata ?? []
            let recordedMessages = pendingReplayRecordedMessages
            let recordedTurns = pendingReplayRecordedTurns
            Self.restoreReplayMetadata(from: cachedSegments, recordedMessages: recordedMessages, onto: rows)
            pendingReplayMetadata = nil
            Self.applyRecordedMetadata(recordedTurns: recordedTurns,
                                       recordedMessages: recordedMessages,
                                       replayedSegments: cachedSegments,
                                       onto: rows)
            pendingReplayRecordedTurns = []
            pendingReplayRecordedMessages = []
            rowsByID = [:]
            for row in rows { rowsByID[row.id] = row }
            transcript = rows
            transcriptTurnStarts = []
            toolFailureTurnID = nil
            dismissedToolFailureIDs.removeAll()
            showingCachedHistory = false
            cachedHistoryNotice = nil
            recoverReplayAttachments(rows, cached: cachedSegments, recorded: recordedMessages, turns: recordedTurns)
        case .usageUpdated(let updated):
            if session == nil || updated.sessionID == session?.id {
                usage = updated
                usageStale = phase != .idle
                usageNotice = nil
            }
        }
        if onHistoryChange != nil {
            switch envelope.event {
            case .textDelta(let id, _, _):
                if let row = rowsByID["assistant:\(id)"] { checkpointStreamingRow(row) }
            case .assistantCompleted(let id, _), .assistantImage(let id, _),
                 .assistantAudio(let id, _), .assistantResource(let id, _):
                if let row = rowsByID["assistant:\(id)"] { captureRow(row) }
            case .tool(let tool):
                if let row = rowsByID["tool:\(tool.id)"] { captureRow(row, receivedTool: tool) }
            case .sessionMessage(let update):
                if let row = rowsByID[update.id] { captureRow(row) }
            case .contextCompaction(let update):
                if let row = rowsByID[update.id] { captureRow(row) }
            default: break
            }
        }
        switch envelope.event {
        case .phase, .queue, .settled, .recoveredDrafts, .failure, .disconnected, .interaction, .interactionUpdated, .interactionEnded, .suggestedDraft, .sessionUpdated, .historyReplayed: onControlChanged?()
        default: break
        }
    }

    private static func replaySegments(from rows: [TranscriptItem]) -> [ReplaySegmentMetadata] {
        var segments: [ReplaySegmentMetadata] = []
        var currentUserText: String?
        var currentSubmissionID: UUID?
        var currentSentAt: Date?
        var currentFiles: [URL] = []
        var currentOriginalText: String?
        var currentTurn: TurnRecord?
        var hasMultipleTurns = false
        var hasContent = false
        var recordedTurnIDs = Set<UUID>()

        func flush() {
            guard hasContent else { return }
            var outcome: TurnStatus?
            if let turn = currentTurn, !hasMultipleTurns, !turn.isHistoricalOutcomeMissing, turn.status != .running,
               let submissionID = currentSubmissionID,
               turn.modelSubmissionID.map({ $0 == submissionID }) ?? true,
               recordedTurnIDs.insert(turn.id).inserted {
                outcome = turn.status
            }
            segments.append(.init(
                userText: currentUserText,
                submissionID: currentSubmissionID,
                sentAt: currentSentAt,
                attachedFiles: currentFiles,
                originalText: currentOriginalText,
                startedAt: currentTurn?.startedAt,
                endedAt: currentTurn?.endedAt,
                durationSeconds: currentTurn?.durationSeconds,
                recordedOutcome: outcome
            ))
            currentUserText = nil
            currentSubmissionID = nil
            currentSentAt = nil
            currentFiles = []
            currentOriginalText = nil
            currentTurn = nil
            hasMultipleTurns = false
            hasContent = false
        }

        for row in rows {
            if row.kind == .user {
                flush()
                currentUserText = row.editableText
                currentSubmissionID = row.submissionID
                currentSentAt = row.sentAt
                currentFiles = row.attachedFiles
                currentOriginalText = row.originalText
                hasContent = true
            } else {
                hasContent = true
                if let turn = row.turn {
                    if let currentTurn, currentTurn !== turn { hasMultipleTurns = true }
                    currentTurn = turn
                }
            }
        }
        flush()
        return segments
    }

    private struct ReplayAttachmentSource: Hashable, Sendable {
        let text: String
        let files: [URL]
    }

    private struct ReplayAttachmentCandidate: Hashable, Sendable {
        let source: ReplayAttachmentSource
        let fallbackPaths: Data?
        let hasKnownSubmission: Bool

        func matchingImageFiles(_ images: [Data]) -> [URL]? {
            let files: [URL]
            let allowsUnreportedFiles: Bool
            if let fallbackPaths {
                // Some known records replay the full legacy file list even when
                // the agent also includes bytes for an image.
                if hasKnownSubmission && Self.quotedPaths(source.files) == fallbackPaths {
                    files = source.files
                    allowsUnreportedFiles = true
                } else {
                    guard let inlineFiles = excludingFallbackFiles(fallbackPaths) else { return nil }
                    files = inlineFiles
                    allowsUnreportedFiles = false
                }
            } else {
                files = source.files
                allowsUnreportedFiles = hasKnownSubmission
            }
            let eligibleFiles = files.filter { RuntimeACPInlineImage.mimeType(for: $0) != nil }
            guard allowsUnreportedFiles || files.count == images.count else { return nil }
            return TranscriptImageFiles.matchingFilesInOrder(images, in: eligibleFiles, requiresUniqueMatch: allowsUnreportedFiles)
        }

        private func excludingFallbackFiles(_ paths: Data) -> [URL]? {
            // String.debugDescription escapes embedded newlines, so each line is one path.
            var remainingPaths = paths.split(separator: 0x0A, omittingEmptySubsequences: false)[...]
            var inlineFiles: [URL] = []
            for file in source.files {
                if let path = remainingPaths.first, file.path.debugDescription.utf8.elementsEqual(path) {
                    remainingPaths.removeFirst()
                } else {
                    inlineFiles.append(file)
                }
            }
            return remainingPaths.isEmpty ? inlineFiles : nil
        }

        private static func quotedPaths(_ files: [URL]) -> Data {
            Data(files.map { $0.path.debugDescription }.joined(separator: "\n").utf8)
        }

        static func fallbackPaths(in replayedText: String, originalText: String) -> Data? {
            let fallbackText = originalText.isEmpty ? "请查看以下文件。" : originalText
            let prefix = fallbackText + "\n\n本地文件引用（按需读取）\n"
            guard replayedText.utf8.starts(with: prefix.utf8) else { return nil }
            return Data(replayedText.utf8.dropFirst(prefix.utf8.count))
        }
    }

    private struct ReplayAttachmentRequest: Sendable {
        let id: String
        let images: [Data]
        let candidates: [ReplayAttachmentCandidate: Set<UUID>]
    }

    private func recoverReplayAttachments(_ rows: [TranscriptItem], cached: [ReplaySegmentMetadata],
                                          recorded: [RecordedMessageRecord], turns: [RecordedTurnRecord]) {
        let imageRows = rows.filter { $0.kind == .user && !$0.images.isEmpty }
        guard !imageRows.isEmpty else { return }
        let sources = recorded.map {
            (ReplayAttachmentSource(text: $0.text, files: $0.files ?? []), Optional($0.id), $0.handoffContext)
        }
            + cached.compactMap { source in
                source.userText.map {
                    (ReplayAttachmentSource(text: $0, files: source.attachedFiles), source.submissionID, nil)
                }
            }
        let recordedByID = Dictionary(grouping: recorded, by: \.id)
        let requests = imageRows.compactMap { row -> ReplayAttachmentRequest? in
            let replayedText = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasKnownSubmission = row.submissionID != nil
            var candidates: [ReplayAttachmentCandidate: Set<UUID>] = [:]
            if !row.editableFiles.isEmpty {
                let context = row.submissionID.flatMap { recordedByID[$0]?.first?.handoffContext }
                let prompt = UserPrompt(text: row.editableText, files: row.editableFiles, handoffContext: context)
                let originalText = prompt.messageText.trimmingCharacters(in: .whitespacesAndNewlines)
                let candidate = ReplayAttachmentCandidate(
                    source: .init(text: row.editableText, files: row.editableFiles),
                    fallbackPaths: ReplayAttachmentCandidate.fallbackPaths(in: replayedText, originalText: originalText),
                    hasKnownSubmission: hasKnownSubmission
                )
                candidates[candidate] = Set(row.submissionID.map { [$0] } ?? [])
            } else {
                for (source, submissionID, context) in sources {
                    guard !source.files.isEmpty, row.submissionID == nil || row.submissionID == submissionID else { continue }
                    let prompt = UserPrompt(text: source.text, files: source.files, handoffContext: context)
                    let originalText = prompt.messageText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let paths = ReplayAttachmentCandidate.fallbackPaths(in: replayedText, originalText: originalText)
                    guard paths != nil || replayedText == originalText
                            || (originalText.isEmpty && replayedText == "请查看以下图片。") else { continue }
                    let candidate = ReplayAttachmentCandidate(source: source, fallbackPaths: paths,
                                                              hasKnownSubmission: hasKnownSubmission)
                    candidates[candidate, default: []].formUnion(submissionID.map { [$0] } ?? [])
                }
            }
            guard !candidates.isEmpty else { return nil }
            return ReplayAttachmentRequest(id: row.id, images: row.images.map(\.data), candidates: candidates)
        }
        guard !requests.isEmpty else { return }
        replayAttachmentRecovery?.cancel()
        let expectedRows = Dictionary(requests.compactMap { request in
            rowsByID[request.id].map { (request.id, ObjectIdentifier($0)) }
        }, uniquingKeysWith: { _, last in last })
        replayAttachmentRecovery = Task { [weak self] in
            let worker = Task.detached(priority: .utility) {
                var confirmed: [(String, ReplayAttachmentSource, [URL], Set<UUID>)] = []
                var rowsBySubmission: [UUID: Set<String>] = [:]
                for request in requests {
                    guard !Task.isCancelled else { break }
                    let matches = request.candidates.compactMap { candidate, submissions
                        -> (ReplayAttachmentSource, [URL], Set<UUID>)? in
                        guard let imageFiles = candidate.matchingImageFiles(request.images) else { return nil }
                        return (candidate.source, imageFiles, submissions)
                    }
                    for (_, _, submissions) in matches {
                        for id in submissions { rowsBySubmission[id, default: []].insert(request.id) }
                    }
                    if matches.count == 1, let (source, imageFiles, submissions) = matches.first {
                        confirmed.append((request.id, source, imageFiles, submissions))
                    }
                }
                return (confirmed, rowsBySubmission)
            }
            let (matches, potentialRows) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard let self, !Task.isCancelled else { return }
            let knownRows = Dictionary(grouping: rows.filter { $0.kind == .user }, by: \.submissionID)
            let cachedByID = Dictionary(grouping: cached, by: \.submissionID)
            var changed = false
            var confirmedSubmission = false
            for (id, source, imageFiles, submissions) in matches {
                guard let row = self.rowsByID[id], ObjectIdentifier(row) == expectedRows[id],
                      row.editableFiles.isEmpty || row.editableFiles == source.files else { continue }
                row.attachedFiles = source.files
                row.originalText = source.text
                row.replayAttachmentProof = (source.files, imageFiles)
                changed = true
                if submissions.count == 1, let submissionID = submissions.first,
                   potentialRows[submissionID]?.count == 1,
                   (knownRows[submissionID] ?? []).allSatisfy({ $0 === row }) {
                    row.recordedSubmissionID = submissionID
                    if row.sentAt == nil {
                        row.sentAt = recordedByID[submissionID]?.first?.sentAt ?? cachedByID[submissionID]?.first?.sentAt
                    }
                    confirmedSubmission = true
                }
            }
            if confirmedSubmission {
                Self.applyRecordedMetadata(recordedTurns: turns, recordedMessages: recorded,
                                           replayedSegments: cached, onto: rows)
            }
            if changed { self.onControlChanged?() }
        }
    }

    private static func restoreReplayMetadata(from cached: [ReplaySegmentMetadata],
                                              recordedMessages: [RecordedMessageRecord], onto rows: [TranscriptItem]) {
        guard !cached.isEmpty, !rows.isEmpty else { return }
        struct TargetSegment {
            let userText: String?
            let userRow: TranscriptItem?
            var turns: [TurnRecord]
        }
        var targets: [TargetSegment] = []
        var current: TargetSegment?

        func flush() {
            if let current { targets.append(current) }
        }
        for row in rows {
            if row.kind == .user {
                flush()
                current = TargetSegment(userText: row.editableText, userRow: row, turns: [])
            } else {
                if current == nil {
                    current = TargetSegment(userText: nil, userRow: nil, turns: [])
                }
                if let turn = row.turn, !targets.contains(where: { $0.turns.contains { $0 === turn } }),
                   current?.turns.contains(where: { $0 === turn }) != true {
                    current?.turns.append(turn)
                }
            }
        }
        flush()

        let handoffMessages = Dictionary(recordedMessages.compactMap { record in
            record.handoffContext.map { context in
                (record.id, UserPrompt(text: record.text, files: record.files ?? [], handoffContext: context))
            }
        }, uniquingKeysWith: { _, latest in latest })

        func matchesUser(_ source: ReplaySegmentMetadata, _ target: TargetSegment) -> Bool {
            guard let sourceText = source.userText else { return true }
            if let id = target.userRow?.submissionID, let cachedID = source.submissionID { return id == cachedID }
            if target.userRow?.images.isEmpty == false { return false }
            if sourceText == target.userText { return true }
            if let id = source.submissionID, let prompt = handoffMessages[id],
               target.userText == prompt.messageText || target.userText == prompt.runtimeText { return true }
            if !source.attachedFiles.isEmpty {
                let prompt = UserPrompt(text: sourceText, files: source.attachedFiles)
                if prompt.runtimeText == target.userText { return true }
                if sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && target.userText == "请查看以下图片。" {
                    return true
                }
            }
            return false
        }

        func apply(_ source: ReplaySegmentMetadata, to target: TargetSegment) {
            if let userRow = target.userRow {
                if userRow.sentAt == nil { userRow.sentAt = source.sentAt }
                if userRow.attachedFiles.isEmpty && !source.attachedFiles.isEmpty {
                    userRow.attachedFiles = source.attachedFiles
                    userRow.originalText = source.originalText ?? source.userText
                }
            }
            for turn in target.turns {
                if turn.startedAt == nil { turn.startedAt = source.startedAt }
                if turn.endedAt == nil { turn.endedAt = source.endedAt }
                if turn.durationSeconds == nil { turn.durationSeconds = source.durationSeconds }
            }
        }

        let cachedUsers = cached.filter { $0.userText != nil }
        let replayedUsers = targets.filter { $0.userRow != nil }
        let overlap = min(cachedUsers.count, replayedUsers.count)
        let cachedStart = cachedUsers.count - overlap
        let replayedStart = replayedUsers.count - overlap
        let cachedTail = cachedUsers.suffix(overlap)
        let replayedTail = replayedUsers.suffix(overlap)
        // Carry confirmed IDs through a unique ordered overlap. A repeated prompt at
        // the clipped boundary can belong to either side, even when the rest aligns.
        if let first = cachedTail.first,
           cachedTail.contains(where: { $0.userText != first.userText }),
           cachedTail.contains(where: { $0.submissionID != nil }),
           zip(cachedTail, replayedTail).allSatisfy({ matchesUser($0, $1) }),
           !(0..<cachedStart).contains(where: { start in
               zip(cachedUsers[start...], replayedTail).allSatisfy { matchesUser($0, $1) }
           }),
           !(0..<replayedStart).contains(where: { start in
               zip(cachedTail, replayedUsers[start...]).allSatisfy { matchesUser($0, $1) }
           }) {
            var ambiguousBoundary = (cachedStart > 0 && matchesUser(cachedUsers[cachedStart - 1], replayedUsers[replayedStart])) ||
                (replayedStart > 0 && matchesUser(first, replayedUsers[replayedStart - 1]))
            for (source, target) in zip(cachedTail, replayedTail) {
                if !matchesUser(first, target) { ambiguousBoundary = false }
                if !ambiguousBoundary, let row = target.userRow, row.submissionID == nil {
                    row.recordedSubmissionID = source.submissionID
                }
            }
        }

        // Cache keeps only the trailing items, so align trailing segments first when user prompts match.
        if cached.count <= targets.count {
            let suffix = Array(targets.suffix(cached.count))
            let aligned = zip(cached, suffix).allSatisfy { matchesUser($0, $1) }
            if aligned {
                for (source, target) in zip(cached, suffix) {
                    apply(source, to: target)
                }
                return
            }
        }

        var cursor = 0
        for source in cached {
            guard let text = source.userText, !text.isEmpty || !source.attachedFiles.isEmpty else { continue }
            if let match = targets[cursor...].firstIndex(where: { matchesUser(source, $0) }) {
                apply(source, to: targets[match])
                cursor = match + 1
            }
        }
    }

    private static func applyRecordedMetadata(recordedTurns: [RecordedTurnRecord],
                                              recordedMessages: [RecordedMessageRecord],
                                              handoffAndModelMessagesOnly: Bool = false,
                                              cachedEndTimes: [UUID: Set<Date>] = [:],
                                              replayedSegments: [ReplaySegmentMetadata] = [],
                                              onto rows: [TranscriptItem]) {
        guard !rows.isEmpty else { return }
        let modelChanges = Dictionary(recordedTurns.compactMap { record in
            record.modelSubmissionID.flatMap { id in record.modelChange.map { (id, $0) } }
        }, uniquingKeysWith: { _, latest in latest })
        let messages = handoffAndModelMessagesOnly
            ? recordedMessages.filter { $0.handoffContext != nil || modelChanges[$0.id] != nil }
            : recordedMessages

        if !messages.isEmpty {
            let userRows = rows.filter { $0.kind == .user }
            let knownIDs = Dictionary(uniqueKeysWithValues: userRows.compactMap { row -> (ObjectIdentifier, UUID)? in
                let id = row.submissionID ?? (row.id.hasPrefix("user:") ? UUID(uuidString: String(row.id.dropFirst(5))) : nil)
                return id.map { (ObjectIdentifier(row), $0) }
            })
            func matchesMessage(_ record: RecordedMessageRecord, _ row: TranscriptItem) -> Bool {
                if let localID = knownIDs[ObjectIdentifier(row)] { return localID == record.id }
                if let recordedTime = record.messageTimestampMs, let replayTime = row.messageTimestampMs,
                   recordedTime != replayTime { return false }
                let rowText = row.text
                if !row.images.isEmpty { return false }
                let files = record.files ?? []
                if let context = record.handoffContext {
                    let prompt = UserPrompt(text: record.text, files: files, handoffContext: context)
                    let message = prompt.messageText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if rowText == prompt.runtimeText || rowText == message ||
                        rowText.hasPrefix(message + "\n\n本地文件引用（按需读取）\n") { return true }
                }
                if rowText == record.text { return true }
                let trimmed = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, rowText.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed { return true }
                if !files.isEmpty {
                    if UserPrompt(text: record.text, files: files).runtimeText == rowText { return true }
                    if trimmed.isEmpty && rowText == "请查看以下图片。" { return true }
                }
                return false
            }
            func applyMessage(_ record: RecordedMessageRecord, to row: TranscriptItem, alignedSequence: Bool = false) {
                let modelChange = modelChanges[record.id]
                let anchorsEvent = modelChange != nil || record.handoffContext != nil
                // Only persist a replay association backed by an ID, a complete
                // ordered sequence, or an unambiguous match for an event anchor.
                if knownIDs[ObjectIdentifier(row)] == record.id || alignedSequence ||
                    (anchorsEvent && userRows.lazy.filter { matchesMessage(record, $0) }.prefix(2).count == 1 &&
                     recordedMessages.lazy.filter { matchesMessage($0, row) }.prefix(2).count == 1) {
                    row.recordedSubmissionID = record.id
                    if let modelChange { row.modelChange = modelChange }
                }
                if handoffAndModelMessagesOnly, record.handoffContext == nil { return }
                if row.sentAt == nil { row.sentAt = record.sentAt }
                if record.handoffContext != nil { row.originalText = record.text }
                if row.attachedFiles.isEmpty, let files = record.files, !files.isEmpty {
                    row.attachedFiles = files
                    row.originalText = record.text
                }
            }

            if recordedMessages.count == userRows.count,
               zip(recordedMessages, userRows).allSatisfy({ matchesMessage($0, $1) }) {
                for (record, row) in zip(recordedMessages, userRows) {
                    applyMessage(record, to: row, alignedSequence: true)
                }
            } else if messages.count <= userRows.count {
                let suffix = Array(userRows.suffix(messages.count))
                if zip(messages, suffix).allSatisfy({ matchesMessage($0, $1) }) {
                    for (record, row) in zip(messages, suffix) {
                        applyMessage(record, to: row)
                    }
                } else {
                    var cursor = 0
                    for record in messages {
                        if let match = userRows[cursor...].firstIndex(where: { matchesMessage(record, $0) }) {
                            applyMessage(record, to: userRows[match])
                            cursor = match + 1
                        }
                    }
                }
            } else {
                var cursor = 0
                for row in userRows {
                    if let match = messages[cursor...].firstIndex(where: { matchesMessage($0, row) }) {
                        applyMessage(messages[match], to: row)
                        cursor = match + 1
                    }
                }
            }
        }

        guard !recordedTurns.isEmpty || !replayedSegments.isEmpty else { return }
        struct TurnSegment {
            let submissionID: UUID?
            var toolIDs: Set<String> = []
            var turns: [TurnRecord] = []
        }
        var segments: [TurnSegment] = []
        var current: TurnSegment?
        var submissionID: UUID?
        func flushSegment() {
            if let current, !current.turns.isEmpty { segments.append(current) }
            current = nil
        }
        for row in rows {
            if row.kind == .user {
                flushSegment()
                submissionID = row.delivery == .accepted ? row.submissionID : nil
            } else if row.kind == .assistant || row.kind == .tool {
                if current == nil { current = TurnSegment(submissionID: submissionID) }
                if let toolID = row.tool?.id { current?.toolIDs.insert(toolID) }
                if let turn = row.turn, current?.turns.contains(where: { $0 === turn }) != true {
                    current?.turns.append(turn)
                }
            }
        }
        flushSegment()
        guard !segments.isEmpty else { return }

        // Tail alignment below can recover presentation metadata. An outcome
        // requires a unique association with an existing turn or submission.
        let toolAnchors = Dictionary(grouping: segments.indices.flatMap { index in
            segments[index].toolIDs.map { ($0, index) }
        }, by: { $0.0 })
        let submissions = Dictionary(grouping: segments.indices, by: { segments[$0].submissionID })
        let endTimes = Dictionary(grouping: segments.indices.flatMap { index in
            segments[index].turns.flatMap { turn in
                (cachedEndTimes[turn.id] ?? []).map { ($0, index) }
            }
        }, by: { $0.0 })
        let cachedSubmissions = Dictionary(grouping: replayedSegments, by: \.submissionID)
        var recordsBySegment: [Int: [Int]] = [:]
        var matchedRecords = Set<Int>()
        var ambiguousSegments = Set<Int>()
        for (recordIndex, record) in recordedTurns.enumerated() {
            var matches = Set<Int>()
            if let tool = record.anchorToolCallID { matches.formUnion(toolAnchors[tool, default: []].map(\.1)) }
            if let endedAt = record.endedAt { matches.formUnion(endTimes[endedAt, default: []].map(\.1)) }
            if let id = record.modelSubmissionID { matches.formUnion(submissions[id, default: []]) }
            if !matches.isEmpty { matchedRecords.insert(recordIndex) }
            if matches.count == 1, let index = matches.first, record.status != .running {
                recordsBySegment[index, default: []].append(recordIndex)
            } else {
                ambiguousSegments.formUnion(matches)
            }
        }
        var resolvedSegments = Set(recordsBySegment.keys).union(ambiguousSegments)
        for (index, segment) in segments.enumerated() {
            guard segment.turns.count == 1, let turn = segment.turns.first, turn.isHistoricalOutcomeMissing,
                  !ambiguousSegments.contains(index), (cachedEndTimes[turn.id]?.count ?? 0) < 2 else { continue }
            let recorded = recordsBySegment[index, default: []]
            guard recorded.count < 2 else { continue }
            if let recordIndex = recorded.first {
                let record = recordedTurns[recordIndex]
                turn.status = record.status
                turn.startedAt = record.startedAt
                turn.endedAt = record.endedAt
                turn.durationSeconds = record.durationSeconds
                turn.fileChanges = record.fileChanges
                turn.modelSubmissionID = record.modelSubmissionID
                turn.isHistoricalOutcomeMissing = false
            } else if let id = segment.submissionID, submissions[id]?.count == 1,
                      let cached = cachedSubmissions[id], cached.count == 1, let outcome = cached[0].recordedOutcome {
                turn.status = outcome
                turn.startedAt = cached[0].startedAt
                turn.endedAt = cached[0].endedAt
                turn.durationSeconds = cached[0].durationSeconds
                turn.modelSubmissionID = id
                turn.isHistoricalOutcomeMissing = false
                resolvedSegments.insert(index)
            }
        }

        guard !handoffAndModelMessagesOnly else { return }

        // Older records without anchors can still provide display times.
        let remainingSegments = segments.indices.filter { !resolvedSegments.contains($0) }
        let remainingRecords = recordedTurns.indices.filter { index in
            let record = recordedTurns[index]
            return !matchedRecords.contains(index) && record.anchorToolCallID == nil && record.modelSubmissionID == nil
                && record.anchorUserTimestampMs == nil && record.anchorAssistantTimestampMs == nil
        }
        let count = min(remainingSegments.count, remainingRecords.count)
        for (sIndex, rIndex) in zip(remainingSegments.suffix(count), remainingRecords.suffix(count)) {
            let record = recordedTurns[rIndex]
            for turn in segments[sIndex].turns {
                if turn.startedAt == nil { turn.startedAt = record.startedAt }
                if turn.endedAt == nil { turn.endedAt = record.endedAt }
                if turn.durationSeconds == nil { turn.durationSeconds = record.durationSeconds }
            }
        }
    }

}

extension TurnRecord {
    var historyRecord: RecordedTurnRecord {
        var record = RecordedTurnRecord(id: id, anchorAssistantTimestampMs: anchorAssistantTimestampMs,
                                        endAssistantTimestampMs: endAssistantTimestampMs, anchorToolCallID: anchorToolCallID,
                                        anchorUserTimestampMs: anchorUserTimestampMs, startedAt: startedAt,
                                        endedAt: endedAt, durationSeconds: durationSeconds, status: status, fileChanges: fileChanges)
        record.model = model
        record.modelChange = modelChange
        record.modelSubmissionID = modelSubmissionID
        return record
    }
}

extension SessionController {
    /// Retain the mutable row during a burst. Submission, close and history-read barriers can drain synchronously.
    func flushHistoryChanges() {
        historyCheckpoint?.cancel()
        historyCheckpoint = nil
        for key in dirtyHistoryOrder {
            if let row = dirtyHistoryRows[key] { captureRow(row) }
        }
        dirtyHistoryRows.removeAll(keepingCapacity: true)
        dirtyHistoryOrder.removeAll(keepingCapacity: true)
    }

    private func checkpointStreamingRow(_ row: TranscriptItem) {
        if dirtyHistoryRows.updateValue(row, forKey: row.id) == nil { dirtyHistoryOrder.append(row.id) }
        guard historyCheckpoint == nil else { return }
        historyCheckpoint = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            self?.flushHistoryChanges()
        }
    }

    /// Only called for rows accepted by the current live connection. User files originate in the submission envelope.
    private func captureRow(_ row: TranscriptItem, receivedTool: RuntimeTool? = nil, partial: Bool = false) {
        guard let onHistoryChange, row.expiredInteraction == nil else { return }
        let kind: HistoryItemKind = switch row.kind {
        case .user: .user
        case .assistant: .assistant
        case .tool: .tool
        case .notice: .notice
        }
        var item = HistoryItem(id: row.id, kind: kind, text: row.editableText, tool: receivedTool ?? row.tool, sentAt: row.sentAt,
                               messageTimestampMs: row.messageTimestampMs, images: row.images.isEmpty ? nil : row.images.map(\.data),
                               compaction: row.compaction, sessionMessage: row.sessionMessage, audio: row.audio,
                               omittedImageCount: row.omittedImageCount, resources: row.resources)
        item.sourceMessageID = row.sourceMessageID
        let write = historyWrite(item, replay: false, submission: row.submission, delivery: row.delivery,
                                 turn: row.turn ?? row.historyTurn)
        if showingCanonicalHistory && (!receivedHistoryReplay || needsCanonicalReplayRefresh) { liveHistoryKeys.insert(write.sourceID) }
        onHistoryChange(nil, [write], [], false, partial)
    }

    private func historyWrite(_ item: HistoryItem, replay: Bool, unlinkedUser: Bool = false, submission: UserPrompt? = nil,
                              delivery: DeliveryState? = nil, turn: TurnRecord? = nil) -> HistoryWrite {
        let key: String
        var ambiguous = unlinkedUser
        if let submission {
            key = "submission:" + submission.id.uuidString
        } else if let tool = item.tool {
            key = HistoryWrite.toolSourceID(tool.id)
        } else if let update = item.sessionMessage {
            key = "exchange:" + Data(update.id.utf8).base64EncodedString()
        } else if let update = item.compaction {
            key = "compaction:" + Data(update.id.utf8).base64EncodedString()
        } else if let remote = item.sourceMessageID {
            key = "message:" + item.kind.rawValue + ":" + remote.base64EncodedString()
        } else {
            ambiguous = replay
            key = "observation:" + (instance?.uuidString ?? "") + ":" + Data(item.id.utf8).base64EncodedString()
        }
        return .init(sourceID: key, item: item, turn: turn?.historyRecord, files: submission?.files ?? [],
                     submissionID: submission?.id, delivery: item.kind == .user ? delivery : nil, anonymousReplay: ambiguous, observationID: instance)
    }

    func applyCanonicalReplay(_ messages: [HistoryMessage], partial: Bool) {
        guard needsCanonicalReplayRefresh, showingCanonicalHistory else { return }
        needsCanonicalReplayRefresh = false
        let committed = messages.filter { message in
            let origin = HistoryBinding(message.reference.segment, message.runtimeID, message.remoteSessionID)
            return origin != liveHistoryBinding || !liveHistoryKeys.contains(message.sourceID)
        }
        liveHistoryKeys.removeAll()
        let snapshot = SessionHistorySnapshot(messages: committed, coverage: partial ? .partial : .available)
        let rows = snapshot.timeline().items
        for (row, message) in zip(rows, committed) { row.tool = canonicalTool(row.tool, for: message) }
        let end = min(canonicalPrefixCount, transcript.count)
        for row in transcript[..<end] { rowsByID[row.id] = nil }
        for row in rows { rowsByID[row.id] = row }
        transcript.replaceSubrange(..<end, with: rows)
        canonicalPrefixCount = rows.count
        if partial { notice = String(localized: "仅显示已保存的部分历史。", bundle: #bundle) }
    }

    /// A child can stream while a saved page is displayed. Re-index only on a page change.
    private struct ChildTimeline {
        var items: [HistoryItem] = []
        var indices: [String: Int] = [:]
        var references: [String: HistoryMessageReference] = [:]

        mutating func put(_ item: HistoryItem, for key: String) {
            if let index = indices[key] { items[index] = item }
            else {
                indices[key] = items.count
                items.append(item)
            }
        }
    }

    public func savedChildIdentity(_ child: RuntimeSubagent) -> HistoryChild? {
        guard let id = UUID(uuidString: child.sessionID), let saved = savedChildren[id],
              subagents.contains(where: { $0.id == child.id }) else { return nil }
        return saved.0
    }

    func committedChildReference(_ item: HistoryItem, in child: RuntimeSubagent) -> HistoryMessageReference? {
        guard let local = UUID(uuidString: child.sessionID) else { return nil }
        return childTimelines[local]?.references[item.id]
    }

    func liveChildSourceID(_ child: RuntimeSubagent) -> String? {
        if let id = UUID(uuidString: child.sessionID), let (source, _) = savedChildren[id] {
            let binding = HistoryBinding(source.segment, source.runtimeID, source.remoteSessionID)
            return binding == liveHistoryBinding && liveChildren[Data(source.source.id.utf8)] != nil ? source.source.id : nil
        }
        if liveHistoryBinding != nil, !savedChildren.isEmpty {
            guard child.sessionID.hasPrefix("live:"), let bytes = Data(base64Encoded: String(child.sessionID.dropFirst(5))) else { return nil }
            return liveChildren[bytes]?.sessionID
        }
        return liveChildren[child.id]?.sessionID
    }

    public func liveSubagentTitle(_ remoteID: String) -> String? {
        liveChildren[Data(remoteID.utf8)]?.title
    }

    private struct HistoryBinding: Hashable {
        let segment: HistorySegment
        let runtime: Data
        let root: Data?

        init(_ segment: HistorySegment, _ runtime: String, _ root: String?) {
            self.segment = segment
            self.runtime = Data(runtime.utf8)
            self.root = root.map { Data($0.utf8) }
        }
    }

    private struct ScopedChild: Hashable {
        let binding: HistoryBinding
        let remoteID: Data
    }

    private func localChild(_ remoteID: String, in binding: HistoryBinding) -> UUID? {
        childIDs[ScopedChild(binding: binding, remoteID: Data(remoteID.utf8))]
    }

    func canonicalTool(_ tool: RuntimeTool?, for message: HistoryMessage) -> RuntimeTool? {
        guard var tool, let references = tool.sessionReferences else { return tool }
        let binding = HistoryBinding(message.reference.segment, message.runtimeID, message.remoteSessionID)
        tool.sessionReferences = references.compactMap { localChild($0, in: binding)?.uuidString }
        return tool
    }

    private func liveDisplayID(_ remoteID: String, in binding: HistoryBinding) -> String {
        if let saved = localChild(remoteID, in: binding) { return saved.uuidString }
        // An opaque remote ID may itself be any existing local UUID.
        return savedChildren.isEmpty ? remoteID : "live:" + Data(remoteID.utf8).base64EncodedString()
    }

    private func toolForLiveChildLinks(_ tool: RuntimeTool) -> RuntimeTool {
        guard let liveHistoryBinding, let references = tool.sessionReferences else { return tool }
        var value = tool
        value.sessionReferences = references.map { liveDisplayID($0, in: liveHistoryBinding) }
        return value
    }

    func bindCanonicalChildren(segment: HistorySegment, runtimeID: String, remoteID: String) {
        let binding = HistoryBinding(segment, runtimeID, remoteID)
        guard binding != liveHistoryBinding else { return }
        liveHistoryBinding = binding
        rebuildChildren()
    }

    func setCanonicalChildren(_ children: [(HistoryChild, [HistoryMessage])]) {
        savedChildren = Dictionary(uniqueKeysWithValues: children.map { ($0.0.id, $0) })
        savedChildOrder = children.map { $0.0.id }
        childIDs = Dictionary(uniqueKeysWithValues: children.map { child, _ in
            (ScopedChild(binding: HistoryBinding(child.segment, child.runtimeID, child.remoteSessionID),
                         remoteID: Data(child.source.id.utf8)), child.id)
        })
        rebuildChildren()
    }

    private func resetLiveChildren() {
        liveHistoryBinding = nil
        rootChildLinks.removeAll()
        liveChildren.removeAll()
        liveChildRows.removeAll()
        rebuildChildren()
    }

    private func rebuildChildren() {
        if let binding = liveHistoryBinding {
            for (key, references) in rootChildLinks {
                rowsByID[key]?.tool?.sessionReferences = references.map { liveDisplayID($0, in: binding) }
            }
        }
        childTimelines.removeAll(keepingCapacity: true)
        subagents = savedChildOrder.compactMap { id in
            guard let (child, messages) = savedChildren[id] else { return nil }
            let binding = HistoryBinding(child.segment, child.runtimeID, child.remoteSessionID)
            let live = binding == liveHistoryBinding ? liveChildren[Data(child.source.id.utf8)] : nil
            var timeline = ChildTimeline()
            for message in messages {
                var item = message.displayItem
                item.tool = canonicalTool(item.tool, for: message)
                timeline.put(item, for: message.sourceID)
                timeline.references[item.id] = message.reference
            }
            childTimelines[id] = timeline
            if let live, let changes = liveChildRows[live.id] {
                // Reapply in first-observed order after paging or refreshing committed history.
                for (key, index) in changes.indices.sorted(by: { $0.value < $1.value }) {
                    applyLiveChildRow(changes.items[index], key: key, to: id)
                }
            }
            return projectChild(child, live: live)
        }
        for live in liveChildren.values where liveHistoryBinding.flatMap({ localChild(live.sessionID, in: $0) }) == nil {
            projectChildUpdate(live)
        }
    }

    private func projectChildUpdate(_ live: RuntimeSubagent) {
        // Until the handshake names the actual endpoint, keep the saved tree read-only.
        guard liveHistoryBinding != nil || savedChildren.isEmpty else { return }
        let local = liveHistoryBinding.flatMap { localChild(live.sessionID, in: $0) }
        let value: RuntimeSubagent
        if let local, let (child, _) = savedChildren[local] {
            value = projectChild(child, live: live)
        } else if let binding = liveHistoryBinding, !savedChildren.isEmpty {
            let parent = Data(live.parentID.utf8) == binding.root ? binding.segment.sessionID.uuidString : liveDisplayID(live.parentID, in: binding)
            let items = live.history.map { item in
                guard let tool = item.tool, tool.sessionReferences != nil else { return item }
                var copy = item
                copy.tool = toolForLiveChildLinks(tool)
                return copy
            }
            value = live.projected(sessionID: liveDisplayID(live.sessionID, in: binding), parentID: parent, history: items)
        } else {
            value = live
        }
        if let index = subagents.firstIndex(where: { $0.id == value.id }) {
            subagents[index] = value
        } else { subagents.append(value) }
    }

    private func applyLiveChildRow(_ incoming: HistoryItem, key: String, to local: UUID) {
        var item = incoming.displayProjection
        if let index = childTimelines[local]?.indices[key], let saved = savedChildren[local]?.1, index < saved.count {
            var merged = saved[index]
            _ = merged.extendObservedContent(from: incoming)
            item = merged.displayItem
            item.tool = merged.item.tool?.displayProjection
        }
        item.tool = item.tool.map(toolForLiveChildLinks)
        childTimelines[local]?.put(item, for: key)
    }

    private func projectChild(_ child: HistoryChild, live: RuntimeSubagent?) -> RuntimeSubagent {
        let binding = HistoryBinding(child.segment, child.runtimeID, child.remoteSessionID)
        let parent = localChild(child.source.parentID, in: binding)?.uuidString ?? child.segment.sessionID.uuidString
        let items = childTimelines[child.id]?.items ?? []
        if let live {
            return live.projected(sessionID: child.id.uuidString, parentID: parent, history: items)
        }
        return RuntimeSubagent(sessionID: child.id.uuidString, parentID: parent, title: child.source.title,
                               detail: nil, state: child.source.state == "idle" ? "idle" : nil,
                               stopReason: child.source.stopReason, error: nil, canCancel: false,
                               history: items, legacyPlan: [], plans: [], booleanOptions: [], selectOptions: [],
                               usage: nil, workingDirectory: nil)
    }

    func showCanonicalHistory(_ messages: [HistoryMessage], children: [(HistoryChild, [HistoryMessage])], partial: Bool) {
        guard connection == .disconnected else { return }
        resetLiveChildren()
        setCanonicalChildren(children)
        let snapshot = SessionHistorySnapshot(messages: messages, coverage: partial ? .partial : .available)
        let restored = snapshot.timeline()
        transcript = restored.items
        for (item, message) in zip(transcript, messages) {
            item.tool = canonicalTool(item.tool, for: message)
        }
        transcriptTurnStarts = []
        rowsByID = Dictionary(uniqueKeysWithValues: transcript.map { ($0.id, $0) })
        needsCanonicalReplayRefresh = false
        canonicalPrefixCount = transcript.count
        showingCanonicalHistory = !messages.isEmpty || !children.isEmpty
        showingCachedHistory = false
        cachedHistoryNotice = nil
        notice = partial ? String(localized: "仅显示已保存的部分历史。", bundle: #bundle) : nil
        usage = nil
        usageStale = true
    }
}

private extension RuntimeSubagent {
    func projected(sessionID: String, parentID: String, history: [HistoryItem]) -> Self {
        .init(sessionID: sessionID, parentID: parentID, title: title, detail: detail, state: state,
              stopReason: stopReason, error: error, canCancel: canCancel, history: history,
              legacyPlan: legacyPlan, plans: plans, booleanOptions: booleanOptions, selectOptions: selectOptions,
              usage: usage, workingDirectory: workingDirectory, reportedCost: reportedCost, thought: thought)
    }
}
