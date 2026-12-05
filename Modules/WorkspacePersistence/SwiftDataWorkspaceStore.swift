import Darwin
import Foundation
import SwiftData
import OrchestrationCore

enum WorkspaceSchema: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(3, 0, 0) }
    static var models: [any PersistentModel.Type] { [Library.self, HistoryStreamEntity.self, HistoryMessageEntity.self, HistoryTurnEntity.self, HistoryReceiptEntity.self, WorkTaskRow.self, WorkOperationRow.self, WorkEvidenceRow.self] }
    @Model final class Library {
        @Attribute(.unique) var key: String
        var revision: Int64
        var payload: Data
        init(revision: Int64, payload: Data) { key = "workspace"; self.revision = revision; self.payload = payload }
    }
}

/// Workspace metadata and incrementally updated local history share the same transaction boundary.
/// Only neutral Codable values cross this actor; no SwiftData objects reach views.
public actor SwiftDataWorkspaceStore: WorkspaceStore, CanonicalHistoryStore {
    private let container: ModelContainer
    let assetDirectory: URL
    private let writerLockURL: URL
    private var loadedRevision: Int64?
    private var committedProjects: Set<UUID> = []
    private var committedSessionOwners: [UUID: UUID] = [:]
    private var committedSegments: Set<HistorySegment>?
    private var recordedHandoffs: [HistorySegment: [UUID: DeliveryState]] = [:]
    private var writableSegments: Set<HistorySegment> = []
    private var context: ModelContext?
    var taskTransactionCheckpoint: (@Sendable (TaskTransactionBoundary) throws -> Void)?
    func setTaskCheckpoint(_ checkpoint: (@Sendable (TaskTransactionBoundary) throws -> Void)?) {
        taskTransactionCheckpoint = checkpoint
    }
    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The app launch record lock must never be opened or closed by the store.
        writerLockURL = url.appendingPathExtension("history-writer-lock")
        assetDirectory = url.appendingPathExtension("assets")
        let schema = Schema(versionedSchema: WorkspaceSchema.self)
        let config = ModelConfiguration("Zivvi", schema: schema, url: url, cloudKitDatabase: .none)
        container = try ModelContainer(for: schema, configurations: [config])
    }
    func modelContext() -> ModelContext {
        if let context { return context }
        let created = ModelContext(container); created.autosaveEnabled = false; context = created; return created
    }
    func resetContext() { context = nil }

    // SQLite commits rows atomically. The advisory lock also covers external attachment
    // publication and collection when another store opens the same workspace.
    func lockWrites() throws -> Int32 {
        let fd = open(writerLockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        while flock(fd, LOCK_EX) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        resetContext()
        return fd
    }

    private static func writableSegments(in snapshot: WorkspaceSnapshot) -> Set<HistorySegment> {
        Set(snapshot.sessions.lazy.filter { $0.archivedAt == nil && $0.remoteHistoryDeleted != true }.map(\.activeHistorySegment))
    }

    private static func handoffReceipts(in snapshot: WorkspaceSnapshot) -> [HistorySegment: [UUID: DeliveryState]] {
        var result: [HistorySegment: [UUID: DeliveryState]] = [:]
        for session in snapshot.sessions {
            var receipts: [UUID: DeliveryState] = [:]
            if let handoff = session.handoff {
                if let id = handoff.lastRejectedSubmissionID { receipts[id] = .rejected }
                if handoff.delivered, let id = handoff.firstSubmissionID { receipts[id] = .accepted }
            }
            if let continuation = session.workContinuation {
                if let id = continuation.lastRejectedSubmissionID { receipts[id] = .rejected }
                if continuation.delivered, let id = continuation.submissionID { receipts[id] = .accepted }
            }
            if !receipts.isEmpty { result[session.activeHistorySegment] = receipts }
        }
        return result
    }

    public func load() throws -> WorkspaceSnapshot {
        resetContext()
        let values = try modelContext().fetch(FetchDescriptor<WorkspaceSchema.Library>())
        guard values.count <= 1 else { throw RuntimeStorageError.invalid }
        guard let value = values.first else { return .init() }
        let snapshot = try JSONDecoder().decode(WorkspaceSnapshot.self, from: value.payload)
        guard snapshot.version == WorkspaceSnapshot.currentVersion, snapshot.revision == value.revision else { throw RuntimeStorageError.invalid }
        committedProjects = Set(snapshot.projects.map(\.id))
        committedSessionOwners = try Self.sessionOwners(in: snapshot)
        recordedHandoffs = Self.handoffReceipts(in: snapshot)
        loadedRevision = snapshot.revision
        committedSegments = Set(snapshot.sessions.flatMap(\.historySegments))
        writableSegments = Self.writableSegments(in: snapshot)
        return snapshot
    }
    private static func sessionOwners(in snapshot: WorkspaceSnapshot) throws -> [UUID: UUID] {
        var owners: [UUID: UUID] = [:]
        let projects = Set(snapshot.projects.map(\.id))
        guard projects.count == snapshot.projects.count else { throw RuntimeStorageError.invalid }
        for session in snapshot.sessions {
            guard projects.contains(session.projectID),
                  owners.updateValue(session.projectID, forKey: session.id) == nil else { throw RuntimeStorageError.invalid }
        }
        return owners
    }

    public func save(_ snapshot: WorkspaceSnapshot) throws {
        try saveWorkspace(snapshot, confirming: nil)
    }

    public func save(_ snapshot: WorkspaceSnapshot, confirming deletion: ProjectDeletionSummary?) async throws {
        try saveWorkspace(snapshot, confirming: deletion)
    }

    private func saveWorkspace(_ snapshot: WorkspaceSnapshot, confirming deletion: ProjectDeletionSummary?) throws {
        guard snapshot.version == WorkspaceSnapshot.currentVersion else { throw RuntimeStorageError.invalid }
        let lock = try lockWrites()
        defer { close(lock) }
        let nextSegments = Set(snapshot.sessions.flatMap(\.historySegments))
        let priorSegments: Set<HistorySegment>
        if let committedSegments { priorSegments = committedSegments }
        else { priorSegments = Set(try load().sessions.flatMap(\.historySegments)) }
        let projects = Set(snapshot.projects.map(\.id))
        let owners = try Self.sessionOwners(in: snapshot)
        guard owners.allSatisfy({ id, project in committedSessionOwners[id].map { $0 == project } ?? true }) else {
            throw RuntimeStorageError.invalid
        }
        let receipts = Self.handoffReceipts(in: snapshot)
        let removed = priorSegments.subtracting(nextSegments)
        let active = Self.writableSegments(in: snapshot)
        let context = modelContext()
        do {
            let payload = try JSONEncoder().encode(snapshot)
            let existing = try context.fetch(FetchDescriptor<WorkspaceSchema.Library>())
            guard existing.count <= 1 else { throw RuntimeStorageError.invalid }
            if let record = existing.first {
                // A delayed autosave must not replace a newer durable checkpoint.
                guard snapshot.revision > record.revision, loadedRevision == record.revision else { throw RuntimeStorageError.stale }
                if !removed.isEmpty || !committedProjects.isSubset(of: projects) {
                    let prior = try JSONDecoder().decode(WorkspaceSnapshot.self, from: record.payload)
                    try removeTaskReferences(from: prior, to: snapshot, confirmation: deletion, context: context)
                }
                record.payload = payload; record.revision = snapshot.revision
            } else { context.insert(WorkspaceSchema.Library(revision: snapshot.revision, payload: payload)) }
            for (segment, decisions) in receipts {
                for (submissionID, delivery) in decisions where recordedHandoffs[segment]?[submissionID] != delivery {
                    try recordReceipt(delivery, submissionID: submissionID, segment: segment, context: context)
                }
            }
            for segment in removed { try deleteCanonicalRows(segment, context: context) }
            for segment in active.symmetricDifference(writableSegments).subtracting(removed) {
                try setWritable(active.contains(segment), segment: segment, context: context)
            }
            try context.save()
            if !removed.isEmpty || !committedProjects.isSubset(of: projects) {
                NotificationCenter.default.post(name: .workTasksDidCommit, object: nil)
            }
            loadedRevision = snapshot.revision
            recordedHandoffs = receipts
            committedProjects = projects
            committedSessionOwners = owners
            committedSegments = nextSegments
            writableSegments = active
            for segment in removed { try? FileManager.default.removeItem(at: segmentAssetDirectory(segment)) }
        } catch { context.rollback(); throw error }
    }

    /// Sweep only the UUID directories this store creates. Reading a damaged
    /// index aborts collection, preserving the files for a later recovery.
    public func collectUnreferencedHistoryAssets() throws {
        let lock = try lockWrites()
        defer { close(lock) }
        let manager = FileManager.default
        guard manager.fileExists(atPath: assetDirectory.path) else { return }
        let context = modelContext()
        func directories(_ folder: URL) throws -> [URL] {
            try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                .filter { url in
                    guard UUID(uuidString: url.lastPathComponent) != nil else { return false }
                    let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    return values.isDirectory == true && values.isSymbolicLink != true
                }
        }
        for session in try directories(assetDirectory) {
            for segment in try directories(session) {
                for folder in try directories(segment) {
                    guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
                    let rows = try context.fetch(FetchDescriptor<HistoryMessageEntity>(predicate: #Predicate { $0.id == id }))
                    if rows.isEmpty { try manager.removeItem(at: folder) }
                }
            }
        }
    }
}
enum RuntimeStorageError: Error { case invalid, stale }
