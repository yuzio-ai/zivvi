import Foundation
import AgentRuntimeCore

public extension Notification.Name {
    /// The object contains the exact root assistant references whose committed text changed.
    static let workPlanSourcesDidChange = Notification.Name("Zivvi.WorkPlanSourcesDidChange")
}

/// Local identities are valid independently of the Runtime that supplied their contents.
public struct HistorySegment: Hashable, Codable, Sendable {
    public let sessionID: UUID
    public let segmentID: UUID
    public init(sessionID: UUID, segmentID: UUID) {
        self.sessionID = sessionID
        self.segmentID = segmentID
    }
}

public extension SessionReference {
    var activeHistorySegment: HistorySegment { .init(sessionID: id, segmentID: segmentID) }
    var historySegments: Set<HistorySegment> {
        Set(([segmentID] + (frozenSegments ?? []).map(\.id)).map {
            HistorySegment(sessionID: id, segmentID: $0)
        })
    }
}

public struct HistoryChildSource: Codable, Equatable, Sendable {
    public let id: String
    public let parentID: String
    public let title: String?
    public let state: String?
    public let stopReason: String?
    public init(id: String, parentID: String, title: String?, state: String? = nil, stopReason: String? = nil) {
        self.id = id
        self.parentID = parentID
        self.title = title
        self.state = state
        self.stopReason = stopReason
    }
}

public struct HistoryChild: Codable, Sendable, Identifiable {
    public let segment: HistorySegment
    public let id: UUID
    public let source: HistoryChildSource
    public let runtimeID: String
    public let remoteSessionID: String?
    public init(segment: HistorySegment, id: UUID, source: HistoryChildSource, runtimeID: String, remoteSessionID: String?) {
        self.id = id
        self.segment = segment
        self.source = source
        self.runtimeID = runtimeID
        self.remoteSessionID = remoteSessionID
    }
}

public struct HistoryWrite: Codable, Sendable {
    public static func toolSourceID(_ id: String) -> String { "tool:" + Data(id.utf8).base64EncodedString() }

    public let sourceID: String
    public let item: HistoryItem
    public let turn: RecordedTurnRecord?
    /// Only files chosen in the local submission envelope are eligible for copying.
    public let files: [URL]
    public var projectDirectory: URL?
    public var worktreeDirectory: URL? = nil
    public let submissionID: UUID?
    public let delivery: DeliveryState?
    public let observationID: UUID?
    public let anonymousReplay: Bool

    public init(sourceID: String, item: HistoryItem, turn: RecordedTurnRecord? = nil,
                files: [URL] = [], projectDirectory: URL? = nil, submissionID: UUID? = nil,
                delivery: DeliveryState? = nil, anonymousReplay: Bool = false, observationID: UUID? = nil) {
        self.sourceID = sourceID
        self.item = item
        self.turn = turn
        self.files = files
        self.projectDirectory = projectDirectory
        self.submissionID = submissionID
        self.delivery = delivery
        self.anonymousReplay = anonymousReplay
        self.observationID = observationID
    }
}

public struct HistoryBatch: Sendable {
    public let segment: HistorySegment
    public let runtimeID: String
    public let remoteSessionID: String?
    public var child: HistoryChildSource?
    public var messages: [HistoryWrite]
    public var partial: Bool
    public var replay: Bool
    public var turns: [RecordedTurnRecord]
    public init(segment: HistorySegment, runtimeID: String, remoteSessionID: String?, child: HistoryChildSource? = nil,
                messages: [HistoryWrite] = [], turns: [RecordedTurnRecord] = [], partial: Bool = false, replay: Bool = false) {
        self.segment = segment
        self.runtimeID = runtimeID
        self.remoteSessionID = remoteSessionID
        self.child = child
        self.messages = messages
        self.partial = partial
        self.replay = replay
        self.turns = turns
    }
}

public struct HistoryMessageReference: Codable, Hashable, Sendable {
    public let segment: HistorySegment
    public let childID: UUID?
    public let messageID: UUID
    public init(segment: HistorySegment, childID: UUID?, messageID: UUID) {
        self.segment = segment
        self.childID = childID
        self.messageID = messageID
    }
}

public struct HistoryMessage: Codable, Sendable {
    public let reference: HistoryMessageReference
    public let ordinal: Int64
    public let runtimeID: String
    public let remoteSessionID: String?
    public let sourceID: String
    public private(set) var item: HistoryItem
    public var turn: RecordedTurnRecord?
    public let files: [URL]
    public var missingFiles: [URL]
    public let submissionID: UUID?
    public var delivery: DeliveryState?
    public init(reference: HistoryMessageReference, ordinal: Int64, runtimeID: String, remoteSessionID: String?,
                write: HistoryWrite, files: [URL], missingFiles: [URL]) {
        self.reference = reference
        self.ordinal = ordinal
        self.runtimeID = runtimeID
        self.remoteSessionID = remoteSessionID
        self.sourceID = write.sourceID
        self.item = write.item
        self.turn = write.turn
        self.files = files
        self.missingFiles = missingFiles
        self.submissionID = write.submissionID
        self.delivery = write.delivery
    }
    var presentationProjection: Self {
        var preview = self
        preview.item = item.displayProjection
        return preview
    }

    /// Called only after an exact scoped source-ID match. A replay may add a
    /// suffix or missing media, but cannot remove content or re-author a local prompt.
    public mutating func extendObservedContent(from incoming: HistoryItem) -> Bool {
        guard item.kind == incoming.kind else { return false }
        var consistent = true
        func extendText(_ prior: String, _ next: String) -> String {
            guard next.utf8.starts(with: prior.utf8) else { consistent = false; return prior }
            return next
        }
        func extendList<T: Equatable>(_ prior: [T]?, _ next: [T]?) -> [T]? {
            guard (next ?? []).starts(with: prior ?? []) else { consistent = false; return prior }
            return next ?? prior
        }
        if submissionID == nil { item.text = extendText(item.text, incoming.text) }
        item.images = extendList(item.images, incoming.images)
        item.resources = extendList(item.resources, incoming.resources)
        if item.audio == nil || (incoming.audio?.clips.starts(with: item.audio?.clips ?? []) == true &&
            (incoming.audio?.omittedCount ?? 0) >= (item.audio?.omittedCount ?? 0)) {
            item.audio = incoming.audio ?? item.audio
        } else { consistent = false }
        if var prior = item.tool, let next = incoming.tool, prior.id.utf8.elementsEqual(next.id.utf8) {
            let saved = prior.historicalOutput
            let offered = next.historicalOutput
            if offered.text.utf8.starts(with: saved.text.utf8) && !(offered.truncated && !saved.truncated) {
                // The preview may be a moving tail, so compare the retained bytes first.
                prior.receivedOutput = next.receivedOutput
                prior.output = next.output
                prior.truncated = next.truncated
            } else { consistent = false }
            prior.arguments = extendText(prior.arguments, next.arguments)
            prior.outputImages = extendList(prior.outputImages, next.outputImages) ?? []
            if prior.state == .running || (prior.state == .uncertain && [.completed, .failed, .interrupted].contains(next.state)) {
                prior.state = next.state
            }
            if prior == next { item.tool = next }
            else { item.tool = prior; consistent = false }
        } else if item.tool == nil { item.tool = incoming.tool }
        else if item.tool != incoming.tool { consistent = false }
        if item.sessionMessage == nil { item.sessionMessage = incoming.sessionMessage }
        else if item.sessionMessage != incoming.sessionMessage { consistent = false }
        if item.compaction == nil { item.compaction = incoming.compaction }
        else if item.compaction != incoming.compaction { consistent = false }
        return consistent
    }
}

public struct HistoryPage: Sendable {
    public let messages: [HistoryMessage]
    public let hasMore: Bool
    public let partial: Bool
    public init(messages: [HistoryMessage], hasMore: Bool, partial: Bool) {
        self.messages = messages
        self.hasMore = hasMore
        self.partial = partial
    }
}

public struct HistoryTurnReference: Codable, Hashable, Sendable {
    public let segment: HistorySegment
    public let childID: UUID?
    public let turnID: UUID

    public init(segment: HistorySegment, childID: UUID? = nil, turnID: UUID) {
        self.segment = segment
        self.childID = childID
        self.turnID = turnID
    }
}

public struct HistoryTurn: Sendable {
    public let ordinal: Int64
    public let record: RecordedTurnRecord
    public init(ordinal: Int64, record: RecordedTurnRecord) {
        self.ordinal = ordinal
        self.record = record
    }
}

/// Exact source of a live tool before its durable local message ID is known.
public struct RuntimeHistoryTool: Sendable {
    public let segment: HistorySegment
    public let runtimeID: String
    public let remoteSessionID: String
    public let childID: String?
    public let toolID: String
    public init(segment: HistorySegment, runtimeID: String, remoteSessionID: String, childID: String?, toolID: String) {
        self.segment = segment
        self.runtimeID = runtimeID
        self.remoteSessionID = remoteSessionID
        self.childID = childID
        self.toolID = toolID
    }
}

public enum HistoryToolLocation: Sendable {
    case message(HistoryMessageReference)
    case runtime(RuntimeHistoryTool)
}

public protocol HistoryReader: Sendable {
    func historyPage(_ segment: HistorySegment, childID: UUID?, after: Int64?, limit: Int) async throws -> HistoryPage
    func historyTail(_ segment: HistorySegment, childID: UUID?, before: Int64?, limit: Int) async throws -> HistoryPage
    func historyChildren(_ segment: HistorySegment) async throws -> [HistoryChild]
    func historyMessage(_ ref: HistoryMessageReference) async throws -> HistoryMessage?
    func historyTool(_ source: RuntimeHistoryTool) async throws -> HistoryMessage?
    func historyTurn(_ ref: HistoryTurnReference) async throws -> HistoryTurn?
    func historyTurns(_ segment: HistorySegment, childID: UUID?, after: Int64?, limit: Int) async throws -> [HistoryTurn]
}

public protocol CanonicalHistoryStore: HistoryReader {
    func commitHistory(_ batch: HistoryBatch) async throws
}
