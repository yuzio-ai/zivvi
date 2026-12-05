import Foundation
import Observation
import OrchestrationCore

enum GuidanceAction: Codable, Equatable {
    case start, complete, review, choosePhase, handoff
    case create(source: HistoryMessageReference, fingerprint: String, agent: String, instance: UUID)

    var command: WorkCommand? {
        switch self {
        case .start: .start
        case .complete: .complete
        default: nil
        }
    }
}

struct GuidanceItem: Codable, Equatable {
    let key: String
    let segment: HistorySegment
    let target: WorkContext
    let revision: Int
    let action: GuidanceAction
}

enum GuidanceState: String, Codable {
    case available, processing, unknown, succeeded, failed, dismissed, invalidated
}

struct GuidanceEntry: Codable, Equatable {
    let item: GuidanceItem
    let operationID: UUID
    var state: GuidanceState
}

/// The workspace launch lock gives the host exclusive ownership of this metadata file.
/// The task store remains the authority on whether an operation committed.
@MainActor @Observable final class GuidanceJournal {
    private let url: URL
    private(set) var entries: [String: GuidanceEntry] = [:]
    private(set) var storageFailed = false
    @ObservationIgnored private var sealedOperations: Set<UUID> = []
    private var unreadable = false

    init(url: URL) {
        self.url = url
        reload()
    }

    func reload(afterAcquiringWorkspaceLock: Bool = false) {
        unreadable = false
        storageFailed = false
        do {
            entries = try JSONDecoder().decode([String: GuidanceEntry].self, from: Data(contentsOf: url))
            entries = entries.mapValues { saved in
                var entry = saved
                if entry.state == .processing { entry.state = .unknown }
                return entry
            }
            if afterAcquiringWorkspaceLock {
                sealedOperations = Set(entries.values.filter { $0.state == .unknown }.map(\.operationID))
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            entries = [:]
        } catch {
            entries = [:]
            unreadable = true
            storageFailed = true
        }
    }

    private func save(_ next: [String: GuidanceEntry]) throws {
        guard !unreadable else { throw CocoaError(.fileReadCorruptFile) }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
            entries = next
            storageFailed = false
        } catch {
            storageFailed = true
            throw error
        }
    }

    @discardableResult private func put(_ item: GuidanceItem, id: UUID, state: GuidanceState) throws -> GuidanceEntry {
        var next = entries
        let entry = GuidanceEntry(item: item, operationID: id, state: state)
        next[item.key] = entry
        try save(next)
        return entry
    }

    /// Re-proposing a source reuses the host's original target and dismissal.
    @discardableResult func offer(_ item: GuidanceItem) throws -> GuidanceEntry {
        guard case let .create(ref, hash, agent, _) = item.action, item.segment == ref.segment,
              ref.childID == nil, item.target.phaseID == nil, item.revision == 0 else { throw WorkRefusal.invalidInput }
        if let existing = entries[item.key] {
            guard case let .create(old, oldHash, oldAgent, _) = existing.item.action, old.segment == ref.segment, old.childID == ref.childID,
                  hash == oldHash, agent == oldAgent, existing.item.target.projectID == item.target.projectID else {
                throw WorkRefusal.operationMismatch
            }
            if existing.state == .available && existing.item.action != item.action {
                let refreshed = GuidanceItem(key: item.key, segment: item.segment, target: existing.item.target,
                                             revision: 0, action: item.action)
                return try put(refreshed, id: existing.operationID, state: .available)
            }
            return existing
        }
        return try put(item, id: UUID(), state: .available)
    }

    @discardableResult func begin(_ item: GuidanceItem) throws -> GuidanceEntry {
        let old = entries[item.key]
        guard old == nil || old?.state == .available || old?.state == .failed else { throw WorkRefusal.invalidTransition }
        if case .create = item.action {
            guard old?.item == item else { throw WorkRefusal.forbidden }
        }
        guard !entries.values.contains(where: {
            $0.item.target == item.target && ($0.state == .processing || $0.state == .unknown)
        }) else { throw WorkRefusal.invalidTransition }
        let operationID = old.flatMap { $0.state == .available ? $0.operationID : nil } ?? UUID()
        return try put(item, id: operationID, state: .processing)
    }

    /// The caller has synchronously revoked its grant or returned from the domain transaction.
    func seal(_ entry: GuidanceEntry) {
        guard let saved = entries[entry.item.key], saved.operationID == entry.operationID,
              saved.state == .unknown || saved.state == .processing else { return }
        sealedOperations.insert(entry.operationID)
    }

    func finish(_ entry: GuidanceEntry, as state: GuidanceState) throws {
        guard let current = entries[entry.item.key], current.operationID == entry.operationID,
              current.item == entry.item else { throw WorkRefusal.operationMismatch }
        if current.state == state { return }
        let pending = current.state == .processing || current.state == .unknown
        guard (pending && [.unknown, .succeeded, .failed, .invalidated].contains(state)) ||
                (current.state == .available && state == .invalidated) else { throw WorkRefusal.invalidTransition }
        try put(current.item, id: current.operationID, state: state)
        if state != .unknown { sealedOperations.remove(current.operationID) }
    }

    func dismiss(_ item: GuidanceItem) throws {
        if let old = entries[item.key] {
            guard old.state != .processing && old.state != .unknown else { throw WorkRefusal.invalidTransition }
        }
        try put(item, id: entries[item.key]?.operationID ?? UUID(), state: .dismissed)
    }

    func prune(sessions: [SessionReference], projects: [ProjectRecord]) throws {
        let ownership = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.projectID) })
        let projects = Set(projects.map(\.id))
        let retained = entries.filter { _, entry in
            projects.contains(entry.item.target.projectID) && ownership[entry.item.segment.sessionID] == entry.item.target.projectID
        }
        if retained.count != entries.count {
            try save(retained)
            sealedOperations.formIntersection(retained.values.map(\.operationID))
        }
    }

    func submit(_ item: GuidanceItem, domain: any TaskWorkspace) async throws {
        guard let command = item.action.command else { throw WorkRefusal.invalidInput }
        let entry = try begin(item)
        let request = WorkRequest(command, target: item.target, expectedRevision: item.revision,
                                  operationID: entry.operationID, reason: String(localized: "用户确认工作建议"))
        let outcome = await domain.submit(request, access: WorkAccess(userIn: item.target.projectID))
        seal(entry)
        try record(outcome, for: entry)
    }

    func record(_ outcome: WorkOutcome, for entry: GuidanceEntry) throws {
        let state: GuidanceState
        switch outcome {
        case .committed(let receipt):
            guard receipt.operationID == entry.operationID, receipt.target == entry.item.target,
                  receipt.revision == entry.item.revision + 1 else {
                try finish(entry, as: .unknown)
                throw WorkRefusal.operationMismatch
            }
            state = .succeeded
        case .conflict: state = .invalidated
        case .rejected: state = .failed
        case .unknown: state = .unknown
        }
        try finish(entry, as: state)
    }

    /// A missing receipt cannot prove a live writer failed. Recovery never resends.
    func recover(_ entry: GuidanceEntry, domain: any TaskWorkspace) async throws {
        guard let current = entries[entry.item.key], current.operationID == entry.operationID,
              current.state == .unknown || current.state == .processing else { return }
        let user = WorkAccess(userIn: entry.item.target.projectID)
        let author: WorkAuthor
        let intent: WorkGuidanceIntent
        switch entry.item.action {
        case let .create(ref, hash, agent, _):
            author = .agent(runtimeID: agent, segment: entry.item.segment, childID: nil)
            intent = .create(WorkEvidence(.message(ref), fingerprint: hash))
        case .start:
            author = .localUser
            intent = .start
        case .complete:
            author = .localUser
            intent = .complete
        default:
            // Opening a view has no durable receipt and no replay on restart.
            try finish(entry, as: .invalidated)
            return
        }
        guard let guided = domain as? any GuidedTaskWorkspace else { throw WorkRefusal.forbidden }
        try await reconcile(entry) {
            try await guided.guidanceOutcome(operationID: entry.operationID, target: entry.item.target,
                                             author: author, intent: intent, access: user)
        }
    }

    func reconcile(_ entry: GuidanceEntry, read: () async throws -> WorkOutcome?) async throws {
        let sealedBeforeRead = sealedOperations.contains(entry.operationID)
        let outcome = try await read()
        guard let saved = entries[entry.item.key], saved.operationID == entry.operationID, saved.item == entry.item,
              saved.state == .processing || saved.state == .unknown else { return }
        if outcome == nil && sealedBeforeRead {
            try finish(entry, as: .failed)
        } else {
            try record(outcome ?? .unknown, for: entry)
        }
    }
}
