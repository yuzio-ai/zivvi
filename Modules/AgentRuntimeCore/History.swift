import Foundation

/// ACP identifiers are opaque strings. Swift String equality compares canonically equivalent text as equal.
public enum RuntimeConfigurationID {
    public static func matches(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }
}

public struct RuntimeModel: Identifiable, Codable, Sendable, Equatable {
    public var id: String { provider + "/" + modelID }
    public var identity: String { Self.identity(provider: provider, modelID: modelID) }

    public static func identity(provider: String, modelID: String) -> String {
        if !provider.contains("/"), provider.utf8.allSatisfy({ $0 < 128 }), modelID.utf8.allSatisfy({ $0 < 128 }) {
            return provider + "/" + modelID
        }
        // Encoded keys never contain a slash, so they cannot collide with a legacy composite ID.
        let providerKey = Data(provider.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        let modelKey = Data(modelID.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return "model:" + providerKey + "." + modelKey
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.name == rhs.name
    }
    public let provider: String
    public let modelID: String
    public let name: String
    public init(provider: String, modelID: String, name: String) { self.provider = provider; self.modelID = modelID; self.name = name }
}
public struct RuntimeSelection: Codable, Sendable, Equatable {
    public var provider: String
    public var modelID: String
    public var thinking: String?
    public var modelIdentity: String { RuntimeModel.identity(provider: provider, modelID: modelID) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.modelIdentity == rhs.modelIdentity && RuntimeConfigurationID.matches(lhs.thinking, rhs.thinking)
    }

    public init(provider: String, modelID: String, thinking: String? = nil) { self.provider = provider; self.modelID = modelID; self.thinking = thinking }
}
public struct RuntimeConfigurationOptions: Sendable {
    public var models: [RuntimeModel]
    public var thinkingLevels: [String]
    public var modelSelectionDeclared: Bool?
    public var modeCount: Int?
    public init(models: [RuntimeModel], thinkingLevels: [String], modelSelectionDeclared: Bool? = nil, modeCount: Int? = nil) {
        self.models = models
        self.thinkingLevels = thinkingLevels
        self.modelSelectionDeclared = modelSelectionDeclared
        self.modeCount = modeCount
    }
}
public enum HistoryItemKind: String, Sendable, Codable, Equatable { case user, assistant, tool, notice }
public struct RuntimeAudioClip: Sendable, Codable, Equatable {
    public let mimeType: String
    public let data: Data

    public init(mimeType: String, data: Data) {
        self.mimeType = mimeType
        self.data = data
    }
}

public struct RuntimeAudioContent: Sendable, Codable, Equatable {
    public static let maximumBytes = 8 * 1_024 * 1_024
    public static let maximumClips = 8

    public private(set) var clips: [RuntimeAudioClip] = []
    public private(set) var omittedCount = 0

    public init() {}

    public mutating func append(_ clip: RuntimeAudioClip?) {
        let retainedBytes = clips.reduce(0) { $0 + $1.data.count }
        if let clip, clips.count < Self.maximumClips, clip.data.count <= Self.maximumBytes - retainedBytes {
            clips.append(clip)
        } else if omittedCount < Int.max {
            omittedCount += 1
        }
    }

    public var withoutPayloads: Self {
        var copy = Self()
        let omitted = max(0, omittedCount)
        copy.omittedCount = omitted + min(clips.count, Int.max - omitted)
        return copy
    }
}

public struct RuntimeCompaction: Sendable, Codable, Equatable {
    public let id: String
    public let status: String
    public let summary: String
    public let error: String?
    public let images: [Data]

    public let audio: RuntimeAudioContent?

    public init(id: String, status: String, summary: String, error: String?, images: [Data] = [],
                audio: RuntimeAudioContent? = nil) {
        self.id = id
        self.status = status
        self.summary = summary
        self.error = error
        self.images = images
        self.audio = audio
    }

    public var withoutAudioPayloads: Self {
        .init(id: id, status: status, summary: summary, error: error, images: images, audio: audio?.withoutPayloads)
    }
}

public struct RuntimeSessionMessage: Sendable, Codable, Equatable {
    public let id: String
    public let sender: String?
    public let recipient: String?
    public let senderMessageID: String?
    public let recipientMessageID: String?
    public let text: String
    public let images: [Data]

    public let audio: RuntimeAudioContent?

    public init(id: String, sender: String?, recipient: String?, senderMessageID: String?,
                recipientMessageID: String?, text: String, images: [Data], audio: RuntimeAudioContent? = nil) {
        self.id = id
        self.sender = sender
        self.recipient = recipient
        self.senderMessageID = senderMessageID
        self.recipientMessageID = recipientMessageID
        self.text = text
        self.images = images
        self.audio = audio
    }

    public var withoutAudioPayloads: Self {
        .init(id: id, sender: sender, recipient: recipient, senderMessageID: senderMessageID,
              recipientMessageID: recipientMessageID, text: text, images: images, audio: audio?.withoutPayloads)
    }
}

public struct RuntimeSubagent: Sendable, Equatable, Identifiable {
    public let sessionID: String
    public let parentID: String
    public let title: String?
    public let detail: String?
    public var state: String?
    public let stopReason: String?
    public let error: String?
    public var canCancel: Bool
    public private(set) var history: [HistoryItem]
    /// Rows changed by this observation, independent of the read-only display projection.
    public private(set) var historyChanges: [HistoryItem]?
    public let historyIsReplay: Bool
    public private(set) var precedingReplayChanges: [HistoryItem]
    public let legacyPlan: [RuntimePlanEntry]
    public let plans: [RuntimePlan]
    public var booleanOptions: [RuntimeBooleanOption]
    public var selectOptions: [RuntimeSubagentSelection]
    public let usage: RuntimeUsage?
    public let reportedCost: RuntimeReportedCost?
    public var thought: String?
    public let workingDirectory: String?
    public var id: Data { Data(sessionID.utf8) }

    public init(sessionID: String, parentID: String, title: String?, detail: String?, state: String?,
                stopReason: String?, error: String?, canCancel: Bool, history: [HistoryItem],
                legacyPlan: [RuntimePlanEntry], plans: [RuntimePlan], booleanOptions: [RuntimeBooleanOption],
                selectOptions: [RuntimeSubagentSelection], usage: RuntimeUsage?, workingDirectory: String?,
                reportedCost: RuntimeReportedCost? = nil, thought: String? = nil,
                historyChanges: [HistoryItem]? = nil, historyIsReplay: Bool = false,
                precedingReplayChanges: [HistoryItem] = []) {
        self.sessionID = sessionID
        self.parentID = parentID
        self.title = title
        self.detail = detail
        self.state = state
        self.stopReason = stopReason
        self.error = error
        self.canCancel = canCancel
        self.historyChanges = historyChanges
        self.precedingReplayChanges = precedingReplayChanges
        self.historyIsReplay = historyIsReplay
        self.history = history
        self.legacyPlan = legacyPlan
        self.plans = plans
        self.booleanOptions = booleanOptions
        self.selectOptions = selectOptions
        self.usage = usage
        self.reportedCost = reportedCost
        self.thought = thought
        self.workingDirectory = workingDirectory
    }
}

public extension RuntimeSubagent {
    mutating func discardCapturePayloads() {
        historyChanges = nil
        precedingReplayChanges = []
        if history.contains(where: { $0.tool?.receivedOutput != nil }) {
            history = history.map(\.displayProjection)
        }
    }

}

public struct RuntimeReportedCost: Sendable, Equatable {
    public let amount: Double
    public let currency: String

    public init(amount: Double, currency: String) {
        self.amount = amount
        self.currency = currency
    }
}

public struct RuntimeSubagentSelection: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let value: String

    public var identity: Data { Data(id.utf8) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.name == rhs.name && lhs.value == rhs.value
    }

    public init(id: String, name: String, value: String) {
        self.id = id
        self.name = name
        self.value = value
    }
}

public struct RuntimeResourceLink: Sendable, Codable, Equatable {
    public static let maximumPerMessage = 16

    public let uri: String
    public let name: String

    public init?(uri: String, name: String) {
        guard !uri.isEmpty, uri.utf8.count <= 4_096,
              !uri.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        self.uri = uri
        let title = String(name.unicodeScalars.prefix(512)).trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = title.isEmpty ? String(uri.unicodeScalars.prefix(512)) : title
    }
}

public struct HistoryItem: Sendable, Identifiable, Codable, Equatable {
    public let id: String
    public let kind: HistoryItemKind
    /// Exact provider message ID, separate from the ephemeral display row ID.
    public var sourceMessageID: Data?
    public var text: String
    public var tool: RuntimeTool?
    public var sentAt: Date?
    public var messageTimestampMs: Int64?
    public var images: [Data]?
    public var omittedImageCount: Int?
    public var resources: [RuntimeResourceLink]?
    public var audio: RuntimeAudioContent?
    public var compaction: RuntimeCompaction?
    public var sessionMessage: RuntimeSessionMessage?
    public init(id: String, kind: HistoryItemKind, text: String = "", tool: RuntimeTool? = nil, sentAt: Date? = nil,
                messageTimestampMs: Int64? = nil, images: [Data]? = nil, compaction: RuntimeCompaction? = nil,
                sessionMessage: RuntimeSessionMessage? = nil, audio: RuntimeAudioContent? = nil,
                omittedImageCount: Int? = nil, resources: [RuntimeResourceLink]? = nil) {
        self.id = id; self.kind = kind; self.text = text; self.tool = tool; self.sentAt = sentAt; self.messageTimestampMs = messageTimestampMs
        self.images = images
        self.omittedImageCount = omittedImageCount
        self.resources = resources
        self.compaction = compaction
        self.sessionMessage = sessionMessage
        self.audio = audio
    }
    public var displayProjection: Self {
        var preview = self
        preview.tool = tool?.displayProjection
        return preview
    }

    public mutating func appendImage(_ image: Data) {
        if images == nil { images = [] }
        images?.append(image)
    }
}
public struct HistoryTurnInfo: Sendable, Equatable {
    public let id: String
    public let itemIDs: [String]
    public let firstUserItemID: String?
    public let firstUserTimestampMs: Int64?
    public let firstAssistantTimestampMs: Int64?
    public let lastAssistantTimestampMs: Int64?
    public let firstToolCallID: String?
    public let endedAt: Date?
    public let durationSeconds: TimeInterval?
    public let status: TurnStatus
    public let hadAssistantFailure: Bool
    public init(id: String, itemIDs: [String], firstUserItemID: String? = nil,
                firstUserTimestampMs: Int64? = nil, firstAssistantTimestampMs: Int64? = nil, lastAssistantTimestampMs: Int64? = nil,
                firstToolCallID: String? = nil, endedAt: Date? = nil, durationSeconds: TimeInterval? = nil,
                status: TurnStatus, hadAssistantFailure: Bool = false) {
        self.id = id; self.itemIDs = itemIDs; self.firstUserItemID = firstUserItemID; self.firstUserTimestampMs = firstUserTimestampMs
        self.firstAssistantTimestampMs = firstAssistantTimestampMs; self.firstToolCallID = firstToolCallID
        self.lastAssistantTimestampMs = lastAssistantTimestampMs ?? firstAssistantTimestampMs
        self.endedAt = endedAt; self.durationSeconds = durationSeconds; self.status = status
        self.hadAssistantFailure = hadAssistantFailure
    }
}
