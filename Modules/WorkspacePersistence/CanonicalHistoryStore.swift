import Darwin
import Foundation
import SwiftData
import OrchestrationCore

@Model final class HistoryStreamEntity {
    @Attribute(.unique) var sourceKey: String
    @Attribute(.unique) var key: String
    var segment: String
    var child: Data?
    var writable = false
    var initialReplay: UUID?
    var partial = false
    var nextOrdinal: Int64 = 0
    var nextTurn: Int64 = 0

    init(sourceKey: String, key: String, segment: String, child: Data?) {
        self.sourceKey = sourceKey
        self.key = key
        self.segment = segment
        self.child = child
    }
}

@Model final class HistoryMessageEntity {
    #Index<HistoryMessageEntity>([\.stream, \.ordinal], [\.segment])
    @Attribute(.unique) var key: String
    @Attribute(.unique) var id: UUID
    var segment: String
    var stream: String
    var ordinal: Int64
    var turnID: UUID?
    var generation: UUID?
    @Attribute(.externalStorage) var payload: Data
    init(key: String, id: UUID, segment: String, stream: String, ordinal: Int64, payload: Data) {
        self.key = key
        self.id = id
        self.segment = segment
        self.stream = stream
        self.ordinal = ordinal
        self.payload = payload
    }
}

/// Explicit delivery decisions outlive a transient submission and can precede
/// the first confirmed history write for that submission.
@Model final class HistoryReceiptEntity {
    @Attribute(.unique) var key: String
    var segment: String
    var delivery: String
    init(key: String, segment: String, delivery: DeliveryState) {
        self.key = key
        self.segment = segment
        self.delivery = delivery.rawValue
    }
}

@Model final class HistoryTurnEntity {
    #Index<HistoryTurnEntity>([\.stream, \.ordinal], [\.stream, \.incomplete], [\.segment])
    @Attribute(.unique) var key: String
    var segment: String
    var stream: String
    var ordinal: Int64
    var incomplete = false
    var payload: Data

    init(key: String, segment: String, stream: String, ordinal: Int64, payload: Data) {
        self.key = key
        self.segment = segment
        self.stream = stream
        self.ordinal = ordinal
        self.payload = payload
    }
}

private func segmentKey(_ segment: HistorySegment) -> String {
    segment.sessionID.uuidString + "/" + segment.segmentID.uuidString
}

private func streamKey(_ segment: HistorySegment, _ child: UUID?) -> String {
    segmentKey(segment) + "/" + (child?.uuidString ?? "root")
}

// Separators are outside the Base64 alphabet. Nil is distinct from an empty identifier.
private func encoded(_ value: String?) -> String {
    value.map { Data($0.utf8).base64EncodedString() } ?? "~"
}

extension SwiftDataWorkspaceStore {
    func segmentAssetDirectory(_ segment: HistorySegment) -> URL {
        assetDirectory.appending(path: segmentKey(segment), directoryHint: .isDirectory)
    }

    func deleteCanonicalRows(_ segment: HistorySegment, context: ModelContext) throws {
        let key = segmentKey(segment)
        for row in try context.fetch(FetchDescriptor<HistoryMessageEntity>(predicate: #Predicate { $0.segment == key })) { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<HistoryTurnEntity>(predicate: #Predicate { $0.segment == key })) { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<HistoryReceiptEntity>(predicate: #Predicate { $0.segment == key })) { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<HistoryStreamEntity>(predicate: #Predicate { $0.segment == key })) { context.delete(row) }
    }

    func setWritable(_ writable: Bool, segment: HistorySegment, context: ModelContext) throws {
        let scope = segmentKey(segment)
        let query = FetchDescriptor<HistoryStreamEntity>(predicate: #Predicate { $0.sourceKey == scope })
        let stream: HistoryStreamEntity
        if let existing = try context.fetch(query).first { stream = existing }
        else {
            stream = HistoryStreamEntity(sourceKey: scope, key: streamKey(segment, nil), segment: scope, child: nil)
            context.insert(stream)
        }
        stream.writable = writable
    }

    func recordReceipt(_ delivery: DeliveryState, submissionID: UUID, segment: HistorySegment, context: ModelContext) throws {
        let scope = segmentKey(segment)
        let key = scope + ":" + submissionID.uuidString
        let query = FetchDescriptor<HistoryReceiptEntity>(predicate: #Predicate { $0.key == key })
        if let prior = try context.fetch(query).first {
            guard prior.delivery == delivery.rawValue else { throw RuntimeStorageError.invalid }
        } else {
            context.insert(HistoryReceiptEntity(key: key, segment: scope, delivery: delivery))
        }
    }

    public func commitHistory(_ batch: HistoryBatch) throws {
        let lock = try lockWrites()
        defer { close(lock) }
        let context = modelContext()
        do {
            let scopeKey = segmentKey(batch.segment)
            let rootQuery = FetchDescriptor<HistoryStreamEntity>(predicate: #Predicate { $0.sourceKey == scopeKey })
            guard let root = try context.fetch(rootQuery).first, root.writable else { throw RuntimeStorageError.stale }
            let stream = batch.child == nil ? root : try writableStream(batch, context: context)
            var changedPlans = Set<HistoryMessageReference>()
            let existingCount = stream.nextOrdinal
            if batch.replay, existingCount == 0 { stream.initialReplay = batch.messages.first?.observationID }
            if !batch.replay, !batch.messages.isEmpty { stream.initialReplay = nil }
            stream.partial = stream.partial || batch.partial
            let scope = encoded(batch.runtimeID) + "." + encoded(batch.remoteSessionID)
            let childID = try stream.child.map { try JSONDecoder().decode(HistoryChild.self, from: $0).id }
            for write in batch.messages {
                let key = stream.key + ":" + scope + ":" + encoded(write.sourceID)
                let existing = try context.fetch(FetchDescriptor<HistoryMessageEntity>(predicate: #Predicate { $0.key == key })).first
                let continuesObservation = write.observationID != nil && write.observationID == existing?.generation
                if let existing, !continuesObservation, batch.replay || (existing.generation != nil && write.observationID != nil) {
                    // A replay can be truncated, stale or come from a compacted context.
                    // Never replace already committed live content with that projection.
                    var previous = try JSONDecoder().decode(HistoryMessage.self, from: existing.payload)
                    let before = previous.item
                    if !previous.extendObservedContent(from: write.item) { stream.partial = true }
                    if before != previous.item {
                        existing.payload = try JSONEncoder().encode(previous)
                        if childID == nil, before.kind == .assistant, !before.text.utf8.elementsEqual(previous.item.text.utf8) {
                            changedPlans.insert(previous.reference)
                        }
                    }
                    continue
                }
                let extendsInitialReplay = write.observationID != nil && write.observationID == stream.initialReplay
                if existing == nil && write.anonymousReplay && existingCount > 0 && !extendsInitialReplay {
                    stream.partial = true
                    continue
                }
                let id = existing?.id ?? UUID()
                let ref = HistoryMessageReference(segment: batch.segment, childID: childID, messageID: id)
                let previous = try existing.map { try JSONDecoder().decode(HistoryMessage.self, from: $0.payload) }
                guard previous == nil || previous?.item.kind == write.item.kind else { throw RuntimeStorageError.invalid }
                if childID == nil, let previous, previous.item.kind == .assistant,
                   !previous.item.text.utf8.elementsEqual(write.item.text.utf8) { changedPlans.insert(ref) }
                let ordinal = existing?.ordinal ?? stream.nextOrdinal
                let assets = try attachments(for: write, reference: ref, previous: previous)
                var message = HistoryMessage(reference: ref, ordinal: ordinal, runtimeID: batch.runtimeID,
                                             remoteSessionID: batch.remoteSessionID, write: write,
                                             files: assets.files, missingFiles: assets.missing)
                message.turn = nil // The turn is stored once even when it owns many tool results.
                let bytes = try JSONEncoder().encode(message)
                let row: HistoryMessageEntity
                if let existing {
                    existing.payload = bytes
                    row = existing
                } else {
                    row = HistoryMessageEntity(key: key, id: id, segment: stream.segment, stream: stream.key,
                                               ordinal: ordinal, payload: bytes)
                    context.insert(row)
                    stream.nextOrdinal += 1
                }
                row.generation = write.observationID
                if let turn = write.turn {
                    row.turnID = turn.id
                    try upsertTurn(turn, stream: stream, replay: batch.replay)
                }
            }
            for turn in batch.turns { try upsertTurn(turn, stream: stream, replay: batch.replay) }
            let changed = try reconcileTaskEvidence(in: batch.segment, context: context)
            try context.save()
            if changed { NotificationCenter.default.post(name: .workTasksDidCommit, object: nil) }
            if !changedPlans.isEmpty {
                NotificationCenter.default.post(name: .workPlanSourcesDidChange, object: changedPlans)
            }
        } catch {
            context.rollback()
            throw error
        }
    }

    private func writableStream(_ batch: HistoryBatch, context: ModelContext) throws -> HistoryStreamEntity {
        let segment = segmentKey(batch.segment)
        let binding = encoded(batch.runtimeID) + "." + encoded(batch.remoteSessionID)
        let sourceKey = batch.child.map { segment + ":" + binding + ":" + encoded($0.id) } ?? segment
        let existing = try context.fetch(FetchDescriptor<HistoryStreamEntity>(predicate: #Predicate { $0.sourceKey == sourceKey })).first
        if let existing {
            if let child = batch.child, let saved = existing.child {
                let info = try JSONDecoder().decode(HistoryChild.self, from: saved)
                if !info.source.parentID.utf8.elementsEqual(child.parentID.utf8) {
                    throw RuntimeStorageError.invalid
                }
                if !batch.replay {
                    existing.child = try JSONEncoder().encode(HistoryChild(segment: batch.segment, id: info.id, source: child,
                                                                           runtimeID: batch.runtimeID, remoteSessionID: batch.remoteSessionID))
                }
            }
            return existing
        }
        let child = batch.child.map { HistoryChild(segment: batch.segment, id: UUID(), source: $0, runtimeID: batch.runtimeID, remoteSessionID: batch.remoteSessionID) }
        let stream = HistoryStreamEntity(sourceKey: sourceKey, key: streamKey(batch.segment, child?.id), segment: segment,
                                         child: try child.map { try JSONEncoder().encode($0) })
        context.insert(stream)
        return stream
    }

    private func upsertTurn(_ turn: RecordedTurnRecord, stream: HistoryStreamEntity, replay: Bool) throws {
        let key = stream.key + ":" + turn.id.uuidString
        let context = modelContext()
        if let row = try context.fetch(FetchDescriptor<HistoryTurnEntity>(predicate: #Predicate { $0.key == key })).first {
            if !replay {
                row.payload = try JSONEncoder().encode(turn)
                row.incomplete = turn.status == .running || turn.status == .uncertain
            }
        } else {
            let row = HistoryTurnEntity(key: key, segment: stream.segment, stream: stream.key, ordinal: stream.nextTurn,
                                        payload: try JSONEncoder().encode(turn))
            row.incomplete = turn.status == .running || turn.status == .uncertain
            context.insert(row)
            stream.nextTurn += 1
        }
    }

    private func attachments(for write: HistoryWrite, reference: HistoryMessageReference, previous: HistoryMessage?) throws -> (files: [URL], missing: [URL]) {
        if let previous, !previous.files.isEmpty || !previous.missingFiles.isEmpty { return (previous.files, previous.missingFiles) }
        guard !write.files.isEmpty else { return ([], []) }
        guard write.item.kind == .user, write.submissionID != nil else { throw RuntimeStorageError.invalid }
        let manager = FileManager.default
        let roots = [write.projectDirectory, write.worktreeDirectory].compactMap { $0?.standardizedFileURL.resolvingSymlinksInPath() }
        var files: [URL] = []
        var missing: [URL] = []
        for (i, url) in write.files.enumerated() {
            guard url.isFileURL else { missing.append(url); continue }
            let source = url.standardizedFileURL.resolvingSymlinksInPath()
            if !source.pathComponents.starts(with: assetDirectory.resolvingSymlinksInPath().pathComponents),
               roots.contains(where: { source.pathComponents.starts(with: $0.pathComponents) }) {
                files.append(source)
                continue
            }
            guard manager.fileExists(atPath: source.path),
                  try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { missing.append(url); continue }
            let folder = segmentAssetDirectory(reference.segment).appending(path: reference.messageID.uuidString)
                .appending(path: String(i))
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let dest = folder.appendingPathComponent(source.lastPathComponent)
            let temp = folder.appendingPathComponent(UUID().uuidString)
            defer { try? manager.removeItem(at: temp) }
            try manager.copyItem(at: source, to: temp)
            try manager.moveItem(at: temp, to: dest)
            files.append(dest)
        }
        return (files, missing)
    }

    public func historyChildren(_ segment: HistorySegment) throws -> [HistoryChild] {
        resetContext()
        return try children(segment, in: modelContext())
    }

    func children(_ segment: HistorySegment, in context: ModelContext) throws -> [HistoryChild] {
        let key = segmentKey(segment)
        let rows = try context.fetch(FetchDescriptor<HistoryStreamEntity>(predicate: #Predicate { $0.segment == key },
                                                                                  sortBy: [SortDescriptor(\.key)]))
        return try rows.compactMap { try $0.child.map { try JSONDecoder().decode(HistoryChild.self, from: $0) } }
    }

    public func historyTool(_ source: RuntimeHistoryTool) throws -> HistoryMessage? {
        resetContext()
        let context = modelContext()
        let segment = segmentKey(source.segment)
        let binding = encoded(source.runtimeID) + "." + encoded(source.remoteSessionID)
        let origin = source.childID.map { segment + ":" + binding + ":" + encoded($0) } ?? segment
        guard let stream = try context.fetch(FetchDescriptor<HistoryStreamEntity>(
            predicate: #Predicate { $0.sourceKey == origin })).first else { return nil }
        let key = stream.key + ":" + binding + ":" + encoded(HistoryWrite.toolSourceID(source.toolID))
        let query = FetchDescriptor<HistoryMessageEntity>(predicate: #Predicate { $0.key == key })
        return try context.fetch(query).first.map(readMessage)
    }

    public func historyMessage(_ ref: HistoryMessageReference) throws -> HistoryMessage? {
        resetContext()
        return try historyMessage(ref, in: modelContext())
    }

    func historyMessage(_ ref: HistoryMessageReference, in context: ModelContext) throws -> HistoryMessage? {
        let id = ref.messageID
        let stream = streamKey(ref.segment, ref.childID)
        let query = FetchDescriptor<HistoryMessageEntity>(predicate: #Predicate { $0.id == id && $0.stream == stream })
        return try context.fetch(query).first.map(readMessage)
    }

    private func readMessage(_ row: HistoryMessageEntity) throws -> HistoryMessage {
        var message = try JSONDecoder().decode(HistoryMessage.self, from: row.payload)
        message.missingFiles += message.files.filter { !FileManager.default.fileExists(atPath: $0.path) }
        if let id = row.turnID {
            let key = row.stream + ":" + id.uuidString
            let query = FetchDescriptor<HistoryTurnEntity>(predicate: #Predicate { $0.key == key })
            if let saved = try modelContext().fetch(query).first {
                message.turn = try JSONDecoder().decode(RecordedTurnRecord.self, from: saved.payload)
            }
        }
        if message.reference.childID == nil, let submissionID = message.submissionID {
            let key = row.segment + ":" + submissionID.uuidString
            let query = FetchDescriptor<HistoryReceiptEntity>(predicate: #Predicate { $0.key == key })
            if let receipt = try modelContext().fetch(query).first {
                guard let delivery = DeliveryState(rawValue: receipt.delivery) else { throw RuntimeStorageError.invalid }
                message.delivery = delivery
            }
        }
        return message
    }

    public func historyPage(_ segment: HistorySegment, childID: UUID?, after: Int64?, limit: Int) throws -> HistoryPage {
        try page(stream: streamKey(segment, childID), cursor: after ?? -1, limit: limit, reverse: false)
    }

    public func historyTail(_ segment: HistorySegment, childID: UUID?, before: Int64?, limit: Int) throws -> HistoryPage {
        try page(stream: streamKey(segment, childID), cursor: before ?? Int64.max, limit: limit, reverse: true)
    }

    private func page(stream: String, cursor: Int64, limit: Int, reverse: Bool) throws -> HistoryPage {
        resetContext()
        let count = min(256, max(1, limit))
        let predicate: Predicate<HistoryMessageEntity> = reverse
            ? #Predicate { $0.stream == stream && $0.ordinal < cursor }
            : #Predicate { $0.stream == stream && $0.ordinal > cursor }
        var query = FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\.ordinal, order: reverse ? .reverse : .forward)])
        query.fetchLimit = count + 1
        let context = modelContext()
        let rows = try context.fetch(query)
        var messages = try rows.prefix(count).map(readMessage)
        if reverse { messages.reverse() }
        let partial = try historyIsPartial(stream, in: context) || messages.contains(where: { !$0.missingFiles.isEmpty })
        return HistoryPage(messages: messages, hasMore: rows.count > count, partial: partial)
    }

    func historyIsPartial(_ segment: HistorySegment, childID: UUID?, in context: ModelContext) throws -> Bool {
        try historyIsPartial(streamKey(segment, childID), in: context)
    }

    private func historyIsPartial(_ stream: String, in context: ModelContext) throws -> Bool {
        let source = try context.fetch(FetchDescriptor<HistoryStreamEntity>(predicate: #Predicate { $0.key == stream })).first
        var incomplete = FetchDescriptor<HistoryTurnEntity>(predicate: #Predicate { $0.stream == stream && $0.incomplete == true })
        incomplete.fetchLimit = 1
        let hasUnsettledTurn = try !context.fetchIdentifiers(incomplete).isEmpty
        return (source?.partial ?? true) || hasUnsettledTurn
    }

    public func historyTurn(_ ref: HistoryTurnReference) throws -> HistoryTurn? {
        resetContext()
        return try historyTurn(ref, in: modelContext())
    }

    func historyTurn(_ ref: HistoryTurnReference, in context: ModelContext) throws -> HistoryTurn? {
        let key = streamKey(ref.segment, ref.childID) + ":" + ref.turnID.uuidString
        let query = FetchDescriptor<HistoryTurnEntity>(predicate: #Predicate { $0.key == key })
        guard let row = try context.fetch(query).first else { return nil }
        return HistoryTurn(ordinal: row.ordinal, record: try JSONDecoder().decode(RecordedTurnRecord.self, from: row.payload))
    }

    public func historyTurns(_ segment: HistorySegment, childID: UUID?, after: Int64?, limit: Int) throws -> [HistoryTurn] {
        resetContext()
        let stream = streamKey(segment, childID)
        let cursor = after ?? -1
        var query = FetchDescriptor<HistoryTurnEntity>(predicate: #Predicate { $0.stream == stream && $0.ordinal > cursor },
                                                       sortBy: [SortDescriptor(\.ordinal)])
        query.fetchLimit = min(256, max(1, limit))
        return try modelContext().fetch(query).map { HistoryTurn(ordinal: $0.ordinal, record: try JSONDecoder().decode(RecordedTurnRecord.self, from: $0.payload)) }
    }
}
