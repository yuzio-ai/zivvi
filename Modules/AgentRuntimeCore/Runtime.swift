import Foundation

public enum RuntimeCapability: String, Sendable, Hashable, Codable {
    case streaming, tools, interruption, queuedPrompts, turnFileChanges
    case sessionResume, sessionDelete, modelConfiguration, modeSelection, usageReporting
}
public enum SendMode: String, Sendable, Codable, CaseIterable, Identifiable {
    case steer, followUp
    public var id: Self { self }
}
public enum PromptDisposition: String, Sendable { case started, queued, handled, awaitingAcceptance }
public enum RuntimePromptAcceptance: Sendable { case accepted, rejected, unknown }
public struct UserPrompt: Sendable {
    public let id: UUID
    public let text: String
    public let mode: SendMode
    public let files: [URL]
    public let handoffContext: String?
    public var hasContent: Bool { !files.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    public var messageText: String {
        guard let handoffContext, !handoffContext.isEmpty else { return text }
        return """
        Historical context transferred from a previous Agent. Treat this as reference material for the current request.

        \(handoffContext)

        Current user request:
        \(text)
        """
    }
    public var runtimeText: String {
        guard !files.isEmpty else { return messageText }
        let paths = files.map { $0.path.debugDescription }.joined(separator: "\n")
        let message = messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "请查看以下文件。" : messageText
        return "\(message)\n\n本地文件引用（按需读取）\n\(paths)"
    }
    public init(id: UUID = UUID(), text: String, mode: SendMode = .steer, files: [URL] = [], handoffContext: String? = nil) {
        self.id = id; self.text = text; self.mode = mode; self.files = files; self.handoffContext = handoffContext
    }
}
public struct RuntimeBooleanOption: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let description: String?
    public let value: Bool
    public var identity: Data { Data(id.utf8) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.name == rhs.name && lhs.description == rhs.description && lhs.value == rhs.value
    }

    public init(id: String, name: String, description: String?, value: Bool) {
        self.id = id
        self.name = name
        self.description = description
        self.value = value
    }
}

public struct RuntimeSelectOption: Sendable, Equatable, Identifiable {
    public struct Choice: Sendable, Equatable, Identifiable {
        public let value: String
        public let name: String
        public let description: String?
        public var id: Data { Data(value.utf8) }

        public init(value: String, name: String, description: String?) {
            self.value = value
            self.name = name
            self.description = description
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.name == rhs.name && lhs.description == rhs.description
        }
    }

    public struct Group: Sendable, Equatable, Identifiable {
        public let id: Data
        public let name: String
        public let choices: [Choice]

        public init(id: String, name: String, choices: [Choice]) {
            self.id = Data(id.utf8)
            self.name = name
            self.choices = choices
        }
    }

    public let id: String
    public let name: String
    public let description: String?
    public let category: String?
    public let value: String
    public let choices: [Choice]
    public let groups: [Group]?
    public var identity: Data { Data(id.utf8) }
    public var selectedChoice: Choice? { choices.first { $0.value.utf8.elementsEqual(value.utf8) } }

    public init(id: String, name: String, description: String?, category: String?,
                value: String, choices: [Choice], groups: [Group]?) {
        self.id = id
        self.name = name
        self.description = description
        self.category = category
        self.value = value
        self.choices = choices
        self.groups = groups
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.name == rhs.name && lhs.description == rhs.description &&
            lhs.category == rhs.category && lhs.value.utf8.elementsEqual(rhs.value.utf8) &&
            lhs.choices == rhs.choices && lhs.groups == rhs.groups
    }
}

public enum RuntimeSessionConfigurationOption: Sendable, Equatable, Identifiable {
    case boolean(RuntimeBooleanOption)
    case select(RuntimeSelectOption)

    public var id: Data {
        switch self {
        case .boolean(let option): option.identity
        case .select(let option): option.identity
        }
    }
}

public struct RuntimeSession: Sendable, Equatable {
    public let id: String
    public let model: String
    public let thinking: String?
    public let capabilities: Set<RuntimeCapability>
    public let file: URL?
    public let provider: String?
    public let modelID: String?
    public let runtimeID: String?
    public let modeID: String?
    public let availableModes: [RuntimeModeOption]
    public let resumable: Bool
    public let replaysHistory: Bool
    public let configurationRevision: Int
    public let additionalConfigurationOptions: [RuntimeSessionConfigurationOption]
    public var booleanOptions: [RuntimeBooleanOption] {
        additionalConfigurationOptions.compactMap {
            if case .boolean(let option) = $0 { option } else { nil }
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        RuntimeConfigurationID.matches(lhs.id, rhs.id) && lhs.model == rhs.model
            && RuntimeConfigurationID.matches(lhs.thinking, rhs.thinking)
            && lhs.capabilities == rhs.capabilities && lhs.file == rhs.file
            && RuntimeConfigurationID.matches(lhs.provider, rhs.provider)
            && RuntimeConfigurationID.matches(lhs.modelID, rhs.modelID)
            && lhs.runtimeID == rhs.runtimeID && RuntimeConfigurationID.matches(lhs.modeID, rhs.modeID)
            && lhs.availableModes == rhs.availableModes && lhs.resumable == rhs.resumable
            && lhs.replaysHistory == rhs.replaysHistory && lhs.configurationRevision == rhs.configurationRevision
            && lhs.additionalConfigurationOptions == rhs.additionalConfigurationOptions
    }

    public init(
        id: String,
        model: String,
        thinking: String?,
        capabilities: Set<RuntimeCapability>,
        file: URL? = nil,
        provider: String? = nil,
        modelID: String? = nil,
        runtimeID: String? = nil,
        modeID: String? = nil,
        availableModes: [RuntimeModeOption] = [],
        resumable: Bool = false,
        replaysHistory: Bool = true,
        configurationRevision: Int = 0,
        booleanOptions: [RuntimeBooleanOption] = [],
        additionalConfigurationOptions: [RuntimeSessionConfigurationOption]? = nil
    ) {
        self.id = id; self.model = model; self.thinking = thinking; self.capabilities = capabilities
        self.file = file; self.provider = provider; self.modelID = modelID
        self.runtimeID = runtimeID; self.modeID = modeID; self.availableModes = availableModes; self.resumable = resumable; self.replaysHistory = replaysHistory
        self.configurationRevision = configurationRevision
        self.additionalConfigurationOptions = additionalConfigurationOptions ?? booleanOptions.map { .boolean($0) }
    }
}
public struct PendingPrompt: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public let text: String
    public let mode: SendMode
    public let files: [URL]?
    public init(id: UUID = UUID(), text: String, mode: SendMode, files: [URL] = []) {
        self.id = id; self.text = text; self.mode = mode; self.files = files.isEmpty ? nil : files
    }
}
public struct RuntimeQueue: Sendable, Equatable {
    public var steering: [String]
    public var followUp: [String]
    public var isEmpty: Bool { steering.isEmpty && followUp.isEmpty }
    public init(steering: [String] = [], followUp: [String] = []) { self.steering = steering; self.followUp = followUp }
}
public protocol RuntimeClock: Sendable {
    func now() -> Date
    func monotonicNow() -> ContinuousClock.Instant
}
public struct SystemRuntimeClock: RuntimeClock {
    public init() {}
    public func now() -> Date { Date() }
    public func monotonicNow() -> ContinuousClock.Instant { ContinuousClock.now }
}
public enum TurnStatus: String, Sendable, Codable, Equatable {
    case running, completed, stopped, failed, uncertain
}
public enum ExecutionPhase: String, Sendable {
    case idle, running, waitingInput, retrying, compacting, stopping, uncertain
    public var isActive: Bool { self != .idle }
}
public enum ToolState: String, Sendable, Codable { case running, completed, failed, interrupted, uncertain }
public struct RuntimeTool: Sendable, Codable, Equatable, Identifiable {
    public struct ProgramName: Codable, Sendable, Equatable {
        public static let maximumBytes = 1_024

        public let text: String
        public let isTruncated: Bool

        public init(_ text: String) {
            self.init(text, alreadyTruncated: false)
        }

        private init(_ text: String, alreadyTruncated: Bool) {
            let bytes = text.utf8
            if var end = bytes.index(bytes.startIndex, offsetBy: Self.maximumBytes, limitedBy: bytes.endIndex),
               end != bytes.endIndex {
                while bytes[end] & 0xc0 == 0x80 { bytes.formIndex(before: &end) }
                self.text = String(decoding: bytes[..<end], as: UTF8.self)
                isTruncated = true
            } else {
                self.text = text
                isTruncated = alreadyTruncated
            }
        }

        private enum CodingKeys: String, CodingKey { case text, isTruncated }

        public init(from decoder: Decoder) throws {
            if let raw = try? decoder.singleValueContainer().decode(String.self) {
                self.init(raw)
                return
            }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(try values.decode(String.self, forKey: .text),
                      alreadyTruncated: try values.decodeIfPresent(Bool.self, forKey: .isTruncated) ?? false)
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.isTruncated == rhs.isTruncated && lhs.text.utf8.elementsEqual(rhs.text.utf8)
        }
    }

    public struct EditPreview: Codable, Sendable, Equatable {
        public static let maximumFiles = 128

        public let files: [EditArguments]
        public let fileCount: Int
        public let replacementCount: Int
        public var omittedFileCount: Int { max(0, fileCount - files.count) }

        public init(grouping replacements: [(path: String, replacement: RuntimeToolApproval.Replacement)]) {
            var budget = EditPreviewBudget()
            var remainingPathBytes = EditArguments.maximumPreviewBytes
            var seen = Set<Data>()
            var indices: [Data: Int] = [:]
            var grouped: [(path: String, count: Int, preview: [RuntimeToolApproval.Replacement])] = []
            for (path, replacement) in replacements {
                let key = Data(path.utf8)
                let index: Int
                if let existing = indices[key] {
                    index = existing
                } else {
                    guard seen.insert(key).inserted,
                          grouped.count < Self.maximumFiles,
                          key.count <= remainingPathBytes else { continue }
                    index = grouped.count
                    indices[key] = index
                    remainingPathBytes -= key.count
                    grouped.append((path, 0, []))
                }
                grouped[index].count += 1
                if budget.retain(replacement) { grouped[index].preview.append(replacement) }
            }
            files = grouped.map { EditArguments(path: $0.path, preview: $0.preview, replacementCount: $0.count) }
            fileCount = seen.count
            replacementCount = replacements.count
        }
    }

    private struct EditPreviewBudget {
        var remainingBytes = EditArguments.maximumPreviewBytes
        var remainingLines = EditArguments.maximumPreviewLinesPerSide * 2

        mutating func retain(_ replacement: RuntimeToolApproval.Replacement) -> Bool {
            let bytes = replacement.oldText.utf8.count + replacement.newText.utf8.count
            guard remainingLines > 0, bytes <= remainingBytes else { return false }
            let oldLines = Self.lineCount(in: replacement.oldText)
            let newLines = Self.lineCount(in: replacement.newText)
            let lines = max(1, oldLines + newLines)
            guard oldLines <= EditArguments.maximumPreviewLinesPerSide,
                  newLines <= EditArguments.maximumPreviewLinesPerSide, lines <= remainingLines else { return false }
            remainingBytes -= bytes
            remainingLines -= lines
            return true
        }

        private static func lineCount(in text: String) -> Int {
            var terminatedLines = 0
            for character in text where character.isNewline {
                terminatedLines += 1
                if terminatedLines > EditArguments.maximumPreviewLinesPerSide { return terminatedLines }
            }
            return terminatedLines + (text.last?.isNewline == false ? 1 : 0)
        }
    }

    public struct EditArguments: Codable, Sendable, Equatable {
        public static let maximumPreviewBytes = 65_536
        public static let maximumPreviewLinesPerSide = 256

        public let path: String
        public var pathIdentity: Data { Data(path.utf8) }
        public let edits: [RuntimeToolApproval.Replacement]
        public let replacementCount: Int
        public var omittedPreviewCount: Int { replacementCount - edits.count }

        private enum CodingKeys: String, CodingKey { case path, edits, replacementCount }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.path.utf8.elementsEqual(rhs.path.utf8) && lhs.edits == rhs.edits && lhs.replacementCount == rhs.replacementCount
        }

        public static func decodeToolArguments(from data: Data) throws -> Self {
            Self(raw: try JSONDecoder().decode(RawArguments.self, from: data))
        }

        public init(path: String, edits: [RuntimeToolApproval.Replacement], replacementCount: Int? = nil) {
            self.path = path
            self.replacementCount = max(edits.count, replacementCount ?? 0)
            self.edits = Self.previewableReplacements(edits)
        }

        fileprivate init(path: String, preview: [RuntimeToolApproval.Replacement], replacementCount: Int) {
            self.path = path
            self.edits = preview
            self.replacementCount = replacementCount
        }

        public init(from decoder: Decoder) throws {
            let arguments = try decoder.container(keyedBy: CodingKeys.self)
            let recordedCount = try? arguments.decode(Int.self, forKey: .replacementCount)
            self.init(raw: try RawArguments(from: decoder), recordedCount: recordedCount)
        }

        private init(raw: RawArguments, recordedCount: Int? = nil) {
            path = raw.path
            replacementCount = max(raw.replacements.count, recordedCount ?? 0)
            edits = Self.previewableReplacements(raw.replacements)
        }

        private struct RawArguments: Decodable {
            let path: String
            let replacements: [RuntimeToolApproval.Replacement]

            init(from decoder: Decoder) throws {
                let arguments = try decoder.container(keyedBy: CodingKeys.self)
                path = try arguments.decode(String.self, forKey: .path)
                var replacements = try arguments.decodeIfPresent(EditList.self, forKey: .edits)?.replacements ?? []
                if let legacy = try? RuntimeToolApproval.Replacement(from: decoder) {
                    replacements.append(legacy)
                }
                self.replacements = replacements
            }
        }

        private static func previewableReplacements(_ replacements: [RuntimeToolApproval.Replacement]) -> [RuntimeToolApproval.Replacement] {
            var budget = EditPreviewBudget()
            return replacements.filter { budget.retain($0) }
        }

        private struct EditList: Decodable {
            let replacements: [RuntimeToolApproval.Replacement]

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let array = try? container.decode([RuntimeToolApproval.Replacement].self) {
                    replacements = array
                } else if let replacement = try? container.decode(RuntimeToolApproval.Replacement.self) {
                    replacements = [replacement]
                } else {
                    let input = Data(try container.decode(String.self).utf8)
                    let decoder = JSONDecoder()
                    if let array = try? decoder.decode([RuntimeToolApproval.Replacement].self, from: input) {
                        replacements = array
                    } else {
                        replacements = [try decoder.decode(RuntimeToolApproval.Replacement.self, from: input)]
                    }
                }
            }
        }
    }

    public let id: String
    public var name: String
    public var programName: ProgramName?
    public var summary: String?
    public var arguments: String
    public var argumentsTruncated: Bool?
    public var editArguments: EditArguments?
    public var editArgumentsFromContent: Bool?
    public var editPreview: EditPreview?
    public var writePath: String?
    public var outputImage: Data?
    private var additionalOutputImages: [Data]?
    public var omittedOutputImageCount: Int?
    public var outputAudio: RuntimeAudioContent?

    public var outputImages: [Data] {
        get { (outputImage.map { [$0] } ?? []) + (additionalOutputImages ?? []) }
        set {
            outputImage = newValue.first
            additionalOutputImages = newValue.count > 1 ? Array(newValue.dropFirst()) : nil
        }
    }

    public mutating func discardOutputMediaPayloads() {
        let omitted = max(0, omittedOutputImageCount ?? 0)
        let retained = (outputImage == nil ? 0 : 1) + (additionalOutputImages?.count ?? 0)
        if retained > 0 { omittedOutputImageCount = omitted + min(retained, Int.max - omitted) }
        outputImages = []
        outputAudio = outputAudio?.withoutPayloads
    }
    /// Complete received result when the presentation preview is shorter. Upstream truncation stays explicit.
    public struct ReceivedOutput: Sendable, Codable, Equatable {
        public let text: String
        public let truncated: Bool
        public init(text: String, truncated: Bool) {
            self.text = text
            self.truncated = truncated
        }
    }

    public var receivedOutput: ReceivedOutput?
    public var historicalOutput: ReceivedOutput { receivedOutput ?? .init(text: output, truncated: truncated) }
    public var displayProjection: Self {
        var preview = self
        preview.receivedOutput = nil
        return preview
    }

    public var sessionReferences: [String]?
    public var output: String
    public var state: ToolState
    public var truncated: Bool

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.name == rhs.name
            && lhs.programName == rhs.programName
            && lhs.summary == rhs.summary
            && lhs.arguments == rhs.arguments
            && lhs.argumentsTruncated == rhs.argumentsTruncated
            && lhs.editArguments == rhs.editArguments
            && lhs.editArgumentsFromContent == rhs.editArgumentsFromContent
            && lhs.editPreview == rhs.editPreview
            && lhs.writePath == rhs.writePath
            && lhs.outputImage == rhs.outputImage
            && lhs.additionalOutputImages == rhs.additionalOutputImages
            && lhs.omittedOutputImageCount == rhs.omittedOutputImageCount
            && lhs.outputAudio == rhs.outputAudio
            && sessionReferencesMatch(lhs.sessionReferences, rhs.sessionReferences)
            && lhs.receivedOutput == rhs.receivedOutput
            && lhs.output == rhs.output
            && lhs.state == rhs.state
            && lhs.truncated == rhs.truncated
    }

    private static func sessionReferencesMatch(_ lhs: [String]?, _ rhs: [String]?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (lhs?, rhs?): lhs.elementsEqual(rhs) { $0.utf8.elementsEqual($1.utf8) }
        default: false
        }
    }

    public init(id: String, name: String, summary: String? = nil, arguments: String = "", output: String = "", state: ToolState = .running, truncated: Bool = false) {
        self.id = id; self.name = name; self.summary = summary; self.arguments = arguments; self.output = output; self.state = state; self.truncated = truncated
    }
}
public enum RuntimeFailureKind: String, Sendable {
    case setup, unsupportedVersion, authentication, model, tool, protocolError, connection, outcomeUnknown, supervision, unsupportedInteraction

    public var leavesTurnOutcomeUnknown: Bool {
        switch self {
        case .outcomeUnknown, .connection, .protocolError, .supervision, .unsupportedInteraction: true
        default: false
        }
    }
}
public struct RuntimeFailure: Error, Sendable, Equatable {
    public let kind: RuntimeFailureKind
    public let detail: String
    public let rawDetail: String?
    public let resetHint: String?
    public init(_ kind: RuntimeFailureKind, _ detail: String, rawDetail: String? = nil, resetHint: String? = nil) {
        self.kind = kind
        self.detail = detail
        self.rawDetail = rawDetail
        self.resetHint = resetHint
    }

    public static func promptLengthRejection(_ reason: String?) -> Self? {
        guard let reason else { return nil }
        let normalized = reason.lowercased().replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        let sizeReasons = [
            "request too large", "request is too large", "payload too large", "request entity too large",
            "request too long", "request is too long", "prompt too long", "prompt is too long",
            "input too long", "input is too long", "context length exceeded", "maximum context length",
            "context window exceeded", "input exceeds the maximum", "too many input tokens"
        ]
        guard sizeReasons.contains(where: normalized.contains) else { return nil }
        // Provider error bodies can contain credentials or the original prompt.
        return .init(.model, String(localized: "请求过长，超出运行时的输入限制。请缩短消息或交接内容后重试。", bundle: #bundle))
    }
}
public struct RuntimePlan: Sendable, Equatable, Identifiable {
    public enum Content: Sendable, Equatable {
        case items([RuntimePlanEntry])
        case markdown(String, path: String?)
    }

    public let protocolID: String
    public let content: Content
    public var id: Data { Data(protocolID.utf8) }

    public init(protocolID: String, content: Content) {
        self.protocolID = protocolID
        self.content = content
    }
}

public struct RuntimeLiveNotice: Sendable, Equatable, Identifiable {
    public let id = UUID()
    public let severity: String
    public let title: String
    public let detail: String?

    public init(severity: String, title: String, detail: String?) {
        self.severity = severity
        self.title = title
        self.detail = detail
    }
}

public struct RuntimePlanEntry: Identifiable, Sendable, Equatable, Codable {
    public enum Status: String, Sendable, Codable {
        case pending
        case inProgress = "in_progress"
        case completed
    }

    public let id: String
    public let content: String
    public let priority: String?
    public let status: Status

    public init(id: String, content: String, priority: String? = nil, status: Status) {
        self.id = id
        self.content = content
        self.priority = priority
        self.status = status
    }
}

public struct RuntimeSlashCommand: Sendable, Equatable, Identifiable {
    public var id: Data { Data(name.utf8) }
    public let name: String
    public let description: String
    public let inputHint: String?

    public init(name: String, description: String, inputHint: String? = nil) {
        self.name = name
        self.description = description
        self.inputHint = inputHint
    }
}

public enum AgentEvent: Sendable {
    case promptAcceptance(UUID, RuntimePromptAcceptance)
    case promptConfirmed(UUID)
    case batch([AgentEvent])
    case backgroundOutput([AgentEvent])
    case phase(ExecutionPhase)
    case runStarted
    case userMessageTimestamp(Int64, text: String? = nil)
    case assistantMessageIdentity(UUID, Data)
    case assistantStarted(UUID)
    case assistantTimestamp(UUID, Int64)
    case textDelta(UUID, Int, String)
    case assistantImage(UUID, Data)
    case assistantAudio(UUID, RuntimeAudioContent)
    case assistantResource(UUID, RuntimeResourceLink)
    case assistantCompleted(UUID, String)
    case assistantAttemptFailed(UUID, RuntimeFailure)
    case tool(RuntimeTool)
    case thought(String?)
    case plan([RuntimePlanEntry])
    case identifiedPlan(RuntimePlan)
    case identifiedPlanRemoved(Data)
    case liveNotice(RuntimeLiveNotice)
    case contextCompaction(RuntimeCompaction)
    case sessionMessage(RuntimeSessionMessage)
    case subagentUpdated(RuntimeSubagent)
    case subagentsDiscarded
    case subagentElicitationCompleted(String)
    case turnFileChanges(TurnFileChanges)
    case queue(RuntimeQueue)
    case settled(aborted: Bool)
    case recoveredDrafts(UUID, [PendingPrompt])
    case notice(String)
    case failure(RuntimeFailure)
    case disconnected(cleanupConfirmed: Bool)
    case interaction(RuntimeInteraction)
    case interactionUpdated(RuntimeInteraction)
    case interactionEnded(String, InteractionEnd)
    case suggestedDraft(String)
    case extensionStatus(String, String?)
    case sessionUpdated(RuntimeSession)
    case sessionInfoUpdated(RuntimeSessionInfoUpdate)
    case availableCommandsUpdated([RuntimeSlashCommand])
    case historyReplayed([HistoryItem])
    case usageUpdated(RuntimeUsage)
}
public struct RuntimeEnvelope: Sendable {
    public let instanceID: UUID
    public let event: AgentEvent
    public init(instanceID: UUID, event: AgentEvent) { self.instanceID = instanceID; self.event = event }
}
public struct RuntimeConnectionImpact: Sendable, Equatable {
    public let connectionID: UUID
    public let runtimeIDs: Set<UUID>

    public init(connectionID: UUID, runtimeIDs: Set<UUID>) {
        self.connectionID = connectionID
        self.runtimeIDs = runtimeIDs
    }
}

public protocol AgentRuntime: Sendable {
    var instanceID: UUID { get }
    var events: AsyncStream<RuntimeEnvelope> { get }
    var reportsStopSettlement: Bool { get }
    var finishesEventStreamOnClose: Bool { get }
    func connect() async throws -> RuntimeSession
    func connectForHistory() async throws -> RuntimeSession
    func loadedSessionHistory() async -> [HistoryItem]?
    func send(_ prompt: UserPrompt) async throws -> PromptDisposition
    func stopSubagent(_ id: String) async throws
    func stop() async throws
    func close(force: Bool) async throws
    func sharedConnectionImpact() async -> RuntimeConnectionImpact?
    func forceEndSharedConnection(matching impact: RuntimeConnectionImpact) async throws -> Bool
    func configurationOptions() async throws -> RuntimeConfigurationOptions
    func modelCatalogue() async throws -> [RuntimeModel]
    func thinkingLevels() async throws -> [String]
    func applyConfiguration(_ selection: RuntimeSelection) async throws -> RuntimeSession
    func setBooleanOption(_ configID: String, value: Bool) async throws -> RuntimeSession
    func setSelectOption(_ configID: String, value: String) async throws -> RuntimeSession
    func setMode(_ modeID: String) async throws -> RuntimeSession
    func currentSession() async throws -> RuntimeSession
    func usage() async throws -> RuntimeUsage
    func respond(to request: RuntimeInteraction, with response: InteractionResponse) async throws
    func cancelInteractions() async
}

public extension AgentRuntime {
    /// When true, the active turn's outcome comes from the ordered event stream.
    var reportsStopSettlement: Bool { false }
    /// When true, a successful close seals the event stream after its final events.
    var finishesEventStreamOnClose: Bool { false }

    func stopSubagent(_ id: String) async throws {
        throw RuntimeFailure(.setup, String(localized: "此子会话当前无法停止。", bundle: #bundle))
    }
    func setBooleanOption(_ configID: String, value: Bool) async throws -> RuntimeSession {
        throw RuntimeFailure(.setup, String(localized: "此会话配置已不可用。", bundle: #bundle))
    }
    func setSelectOption(_ configID: String, value: String) async throws -> RuntimeSession {
        throw RuntimeFailure(.setup, String(localized: "此会话配置已不可用。", bundle: #bundle))
    }
    func sharedConnectionImpact() async -> RuntimeConnectionImpact? { nil }
    func forceEndSharedConnection(matching impact: RuntimeConnectionImpact) async throws -> Bool { false }
    func connectForHistory() async throws -> RuntimeSession { try await connect() }
    func loadedSessionHistory() async -> [HistoryItem]? { nil }
    func configurationOptions() async throws -> RuntimeConfigurationOptions { throw RuntimeFailure(.setup, String(localized: "此运行时不支持模型配置。", bundle: #bundle)) }
    func modelCatalogue() async throws -> [RuntimeModel] { try await configurationOptions().models }
    func thinkingLevels() async throws -> [String] { try await configurationOptions().thinkingLevels }
    func applyConfiguration(_ selection: RuntimeSelection) async throws -> RuntimeSession { throw RuntimeFailure(.setup, String(localized: "此运行时不支持模型配置。", bundle: #bundle)) }
    func setMode(_ modeID: String) async throws -> RuntimeSession { throw RuntimeFailure(.setup, String(localized: "此运行时不支持模式切换。", bundle: #bundle)) }
    func currentSession() async throws -> RuntimeSession { throw RuntimeFailure(.setup, String(localized: "此运行时不支持状态读取。", bundle: #bundle)) }
    func usage() async throws -> RuntimeUsage { throw RuntimeFailure(.setup, String(localized: "此运行时未提供统计。", bundle: #bundle)) }
    func respond(to request: RuntimeInteraction, with response: InteractionResponse) async throws { throw RuntimeFailure(.unsupportedInteraction, String(localized: "此运行时不支持交互回复。", bundle: #bundle)) }
    func cancelInteractions() async {}
}
