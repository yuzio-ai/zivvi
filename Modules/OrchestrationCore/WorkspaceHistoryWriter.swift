import AgentRuntimeCore
import Foundation

/// Captures accepted events during connection setup, then binds them to the
/// verified endpoint. Only the latest live value per dirty row needs encoding.
@MainActor final class WorkspaceHistoryWriter {
    struct Change {
        let child: HistoryChildSource?
        var messages: [HistoryWrite]
        let turns: [RecordedTurnRecord]
        let replay: Bool
        let partial: Bool
    }

    @MainActor final class Binding {
        let segment: HistorySegment
        let runtimeID: String
        let writer: WorkspaceHistoryWriter
        private var pending: [Change] = []
        private var remoteID: String?

        init(segment: HistorySegment, runtimeID: String, writer: WorkspaceHistoryWriter) {
            self.segment = segment
            self.runtimeID = runtimeID
            self.writer = writer
        }

        func observe(_ change: Change) {
            if let remoteID { writer.append(change, segment: segment, runtimeID: runtimeID, remoteID: remoteID) }
            else { pending.append(change) }
        }

        func bind(to remoteID: String) {
            self.remoteID = remoteID
            for change in pending { observe(change) }
            pending.removeAll()
        }
    }

    private struct Group {
        let segment: HistorySegment
        let runtimeID: String
        let remoteID: String
        var child: HistoryChildSource?
        let replay: Bool
        var partial = false
        var order: [Data] = []
        var messages: [Data: HistoryWrite] = [:]
        var turnOrder: [UUID] = []
        var turns: [UUID: RecordedTurnRecord] = [:]

        mutating func add(_ change: Change) {
            child = change.child
            partial = partial || change.partial
            for message in change.messages {
                let key = Data(message.sourceID.utf8)
                if messages.updateValue(message, forKey: key) == nil { order.append(key) }
            }
            for turn in change.turns {
                if turns.updateValue(turn, forKey: turn.id) == nil { turnOrder.append(turn.id) }
            }
        }

        var batch: HistoryBatch {
            HistoryBatch(segment: segment, runtimeID: runtimeID, remoteSessionID: remoteID, child: child,
                         messages: order.compactMap { messages[$0] }, turns: turnOrder.compactMap { turns[$0] },
                         partial: partial, replay: replay)
        }
    }

    private let store: any CanonicalHistoryStore
    private var groups: [Group] = []
    private var write: Task<Void, Error>?
    private var timer: Task<Void, Never>?
    var onFailure: (() -> Void)?

    init(store: any CanonicalHistoryStore) { self.store = store }

    func append(_ change: Change, segment: HistorySegment, runtimeID: String, remoteID: String) {
        let matches = groups.last.map {
            $0.segment == segment && RuntimeConfigurationID.matches($0.runtimeID, runtimeID) &&
                RuntimeConfigurationID.matches($0.remoteID, remoteID) &&
                RuntimeConfigurationID.matches($0.child?.id, change.child?.id) && $0.replay == change.replay
        } ?? false
        if !matches {
            groups.append(Group(segment: segment, runtimeID: runtimeID, remoteID: remoteID, child: change.child, replay: change.replay))
        }
        groups[groups.count - 1].add(change)
        guard timer == nil else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self else { return }
            self.timer = nil
            do { try await self.flush() } catch { self.onFailure?() }
        }
    }

    func flush() async throws {
        while let write { try await write.value }
        guard !groups.isEmpty else { return }
        let task = Task { @MainActor in
            defer { write = nil }
            while !groups.isEmpty {
                let group = groups.removeFirst()
                do { try await store.commitHistory(group.batch) }
                catch {
                    groups.insert(group, at: 0)
                    throw error
                }
            }
        }
        write = task
        try await task.value
    }
}
