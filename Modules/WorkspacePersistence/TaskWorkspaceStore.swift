import CryptoKit
import Darwin
import Foundation
import OrchestrationCore
import SwiftData

@Model final class WorkTaskRow {
    @Attribute(.unique) var id: UUID
    var projectID: UUID
    var revision: Int
    /// A tombstone reserves a deleted task's identity.
    var payload: Data?
    init(_ task: WorkTask, payload: Data?) {
        id = task.id
        projectID = task.projectID
        revision = task.revision
        self.payload = payload
    }
}

@Model final class WorkOperationRow {
    @Attribute(.unique) var id: UUID
    var projectID: UUID
    var taskID: UUID
    var fingerprint: Data
    var owner: Data
    var guidanceWitness: Data?
    var phaseID: UUID?
    var outcome: Data
    init(_ request: WorkRequest, result: WorkOutcome, fingerprint: Data, owner: Data, guidanceWitness: Data?) throws {
        id = request.operationID
        projectID = request.target.projectID
        taskID = request.target.taskID
        phaseID = request.target.phaseID
        outcome = try JSONEncoder().encode(result)
        self.fingerprint = fingerprint
        self.guidanceWitness = guidanceWitness
        self.owner = owner
    }
}

/// Only active evidence needs a reverse lookup on the incremental history writer path.
@Model final class WorkEvidenceRow {
    #Index<WorkEvidenceRow>([\.segmentID], [\.taskID])
    var taskID: UUID
    var segmentID: UUID
    init(taskID: UUID, segmentID: UUID) { self.taskID = taskID; self.segmentID = segmentID }
}

struct WorkWitness {
    let digest: String
    var execution: WorkExecutionState?
}

extension SwiftDataWorkspaceStore: GuidedTaskWorkspace, WorkContinuityReading {
    private func snapshot(in context: ModelContext) throws -> WorkspaceSnapshot {
        try context.fetch(FetchDescriptor<WorkspaceSchema.Library>()).first.map {
            try JSONDecoder().decode(WorkspaceSnapshot.self, from: $0.payload)
        } ?? WorkspaceSnapshot()
    }

    private func authorize(_ access: WorkAccess, target: WorkContext?, in snapshot: WorkspaceSnapshot) throws {
        guard target == nil || target?.projectID == access.projectID,
              snapshot.projects.contains(where: { $0.id == access.projectID }) else { throw WorkRefusal.forbidden }
        if case let .agent(runtimeID, segment, child) = access.author {
            guard let bound = access.binding, let target, target.taskID == bound.taskID,
                  bound.phaseID == nil || bound.phaseID == target.phaseID,
                  snapshot.preferences.acpAgents?.contains(where: { $0.id == runtimeID && $0.enabled }) == true,
                  let session = snapshot.sessions.first(where: { $0.id == segment.sessionID && $0.projectID == bound.projectID }),
                  session.runtimeID == runtimeID, session.activeHistorySegment == segment,
                  session.archivedAt == nil, session.remoteHistoryDeleted != true else { throw WorkRefusal.forbidden }
            if let child, try !children(segment, in: modelContext()).contains(where: { $0.id == child && $0.runtimeID == runtimeID }) {
                throw WorkRefusal.forbidden
            }
        }
    }

    private func digest<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try Data(SHA256.hash(data: encoder.encode(value)))
    }

    func taskRow(_ id: UUID, in context: ModelContext) throws -> WorkTaskRow? {
        try context.fetch(FetchDescriptor<WorkTaskRow>(predicate: #Predicate { $0.id == id })).first
    }

    private func operationRow(_ id: UUID, in context: ModelContext) throws -> WorkOperationRow? {
        try context.fetch(FetchDescriptor<WorkOperationRow>(predicate: #Predicate { $0.id == id })).first
    }

    private struct GuidedCreate: Encodable {
        let request: WorkRequest
        let source: HistoryMessageReference
        let fingerprint: String
    }

    public func submit(_ request: WorkRequest, access: WorkAccess) -> WorkOutcome {
        submit(request, access: access, guidance: nil)
    }

    public func submitGuidedCreate(_ request: WorkRequest, source: HistoryMessageReference,
                                   fingerprint: String, access: WorkAccess) -> WorkOutcome {
        let evidence = GuidedCreate(request: request, source: source, fingerprint: fingerprint)
        return submit(request, access: access, guidance: evidence)
    }

    public func planFingerprint(_ ref: HistoryMessageReference, access: WorkAccess) throws -> String? {
        let fd = try lockWrites()
        defer { close(fd) }
        return try access.whileAuthorized {
            let context = modelContext()
            let workspace = try snapshot(in: context)
            try authorize(access, target: access.binding, in: workspace)
            if case .agent(_, let segment, let child) = access.author {
                guard ref.segment == segment, child == nil else { throw WorkRefusal.forbidden }
            }
            guard let session = workspace.sessions.first(where: { $0.projectID == access.projectID && $0.activeHistorySegment == ref.segment &&
                $0.archivedAt == nil && $0.remoteHistoryDeleted != true }) else { throw WorkRefusal.historyUnavailable }
            return try assistantFingerprint(ref, session: session, in: context)
        }
    }

    private func assistantFingerprint(_ ref: HistoryMessageReference, session: SessionReference, in context: ModelContext) throws -> String? {
        guard ref.childID == nil, let message = try historyMessage(ref, in: context),
              message.runtimeID == session.runtimeID,
              message.remoteSessionID.map({ Data($0.utf8) }) == session.runtimeSessionID.map({ Data($0.utf8) }),
              message.item.kind == .assistant, !message.item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Data(SHA256.hash(data: Data(message.item.text.utf8))).base64EncodedString()
    }

    private func validate(_ guidance: GuidedCreate, access: WorkAccess, workspace: WorkspaceSnapshot, in context: ModelContext) throws {
        let request = guidance.request
        guard case .agent(_, let segment, nil) = access.author, segment == guidance.source.segment,
              access.binding == request.target, request.target.phaseID == nil, request.expectedRevision == 0,
              case .create(_, _, let links) = request.command, !links.isEmpty,
              links.allSatisfy({ $0.anchor == .message(guidance.source) }) else { throw WorkRefusal.forbidden }
        guard let session = workspace.sessions.first(where: { $0.id == segment.sessionID }),
              try assistantFingerprint(guidance.source, session: session, in: context) == guidance.fingerprint else { throw WorkRefusal.historyUnavailable }
    }

    private func submit(_ request: WorkRequest, access: WorkAccess, guidance: GuidedCreate?) -> WorkOutcome {
        do {
            let fd = try lockWrites()
            defer { close(fd) }
            return try access.whileAuthorized {
                let context = modelContext()
                defer { context.rollback() }
                let workspace = try snapshot(in: context)
                try authorize(access, target: request.target, in: workspace)
                let owner = try digest(access.author)
                let fingerprint = try guidance.map(digest) ?? digest(request)
                if let existing = try operationRow(request.operationID, in: context) {
                    guard existing.owner == owner, existing.taskID == request.target.taskID,
                          existing.projectID == request.target.projectID, existing.fingerprint == fingerprint else {
                        throw WorkRefusal.operationMismatch
                    }
                    return try JSONDecoder().decode(WorkOutcome.self, from: existing.outcome)
                }
                let result: WorkOutcome
                do {
                    if let guidance { try validate(guidance, access: access, workspace: workspace, in: context) }
                    result = try apply(request, access: access, workspace: workspace, context: context)
                }
                catch let refusal as WorkRefusal { result = .rejected(refusal) }
                let intent: WorkGuidanceIntent?
                if let guidance, case .create = request.command {
                    intent = .create(WorkEvidence(.message(guidance.source), fingerprint: guidance.fingerprint))
                } else {
                    switch request.command {
                    case .start: intent = .start
                    case .complete: intent = .complete
                    default: intent = nil
                    }
                }
                context.insert(try WorkOperationRow(request, result: result, fingerprint: fingerprint, owner: owner,
                                                    guidanceWitness: intent.map(digest)))
                try taskTransactionCheckpoint?(.beforeSave)
                try context.save()
                if case .committed = result { NotificationCenter.default.post(name: .workTasksDidCommit, object: nil) }
                try taskTransactionCheckpoint?(.afterSave)
                return result
            }
        } catch let refusal as WorkRefusal { return .rejected(refusal) }
        catch { return .unknown }
    }

    private func apply(_ request: WorkRequest, access: WorkAccess, workspace: WorkspaceSnapshot,
                       context: ModelContext) throws -> WorkOutcome {
        if access.author != .localUser && !request.command.allowsAgent { throw WorkRefusal.forbidden }
        let row = try taskRow(request.target.taskID, in: context)
        if let row, row.projectID != request.target.projectID { throw WorkRefusal.forbidden }
        if let row, row.payload == nil { throw WorkRefusal.identityInUse }
        guard request.expectedRevision == (row?.revision ?? 0) else { return .conflict(current: row?.revision ?? 0) }
        let previous = try row?.payload.map { try JSONDecoder().decode(WorkTask.self, from: $0) }
        var observations: [WorkEvidence] = []
        var observed: WorkExecutionState?
        for anchor in request.command.anchors {
            if case let .agent(_, segment, child) = access.author {
                guard anchor.sessionID == segment.sessionID, anchor.segment == nil || anchor.segment == segment,
                      anchor.childID == child else { throw WorkRefusal.forbidden }
            }
            guard let session = workspace.sessions.first(where: { $0.id == anchor.sessionID }),
                  session.projectID == request.target.projectID,
                  anchor.segment.map(session.historySegments.contains) ?? true else { throw WorkRefusal.historyUnavailable }
            switch request.command {
            case .observeExecution, .assess:
                guard let witness = try witness(anchor, in: context) else { throw WorkRefusal.historyUnavailable }
                observations.append(.init(anchor, fingerprint: witness.digest))
                observed = witness.execution
            default:
                guard try anchorExists(anchor, context: context) else { throw WorkRefusal.historyUnavailable }
            }
        }
        let date = Date()
        let result = try WorkTask.applying(request, to: previous, author: access.author, date: date,
                                           evidence: observations, observed: observed)
        let receipt = WorkReceipt(request, revision: result.revision, date: date)
        try persist(result, deleting: request.command == .delete, row: row, in: context)
        return .committed(receipt)
    }

    private func anchorExists(_ anchor: WorkAnchor, context: ModelContext) throws -> Bool {
        switch anchor {
        case .segment, .session: true
        case .child(let segment, let id): try children(segment, in: context).contains { $0.id == id }
        case .message(let ref): try historyMessage(ref, in: context) != nil
        case .turn(let ref): try historyTurn(ref, in: context) != nil
        }
    }

    private func witness(_ anchor: WorkAnchor, in context: ModelContext) throws -> WorkWitness? {
        switch anchor {
        case .message(let ref):
            guard let message = try historyMessage(ref, in: context), !message.item.text.isEmpty else { return nil }
            return .init(digest: Data(SHA256.hash(data: Data(message.item.text.utf8))).base64EncodedString())
        case .turn(let ref):
            guard let record = try historyTurn(ref, in: context)?.record else { return nil }
            let state: WorkExecutionState = switch record.status {
            case .completed: .succeeded
            case .failed: .failed
            case .stopped: .interrupted
            case .uncertain: .unknown
            case .running: .running
            }
            return .init(digest: state.rawValue, execution: state)
        default: return nil
        }
    }

    public func receipt(for operation: UUID, target: WorkContext, access: WorkAccess) throws -> WorkReceipt? {
        if case let .committed(receipt) = try outcome(for: operation, target: target, access: access) { return receipt }
        return nil
    }

    public func outcome(for operation: UUID, target: WorkContext, access: WorkAccess) throws -> WorkOutcome? {
        let fd = try lockWrites()
        defer { close(fd) }
        return try access.whileAuthorized { try readOutcome(operation, target: target, access: access) }
    }

    private func readOutcome(_ operation: UUID, target: WorkContext, access: WorkAccess) throws -> WorkOutcome? {
        let context = modelContext()
        try authorize(access, target: target, in: snapshot(in: context))
        return try storedOutcome(operation, target: target, author: access.author, in: context)
    }

    public func guidanceOutcome(operationID: UUID, target: WorkContext, author: WorkAuthor,
                                intent: WorkGuidanceIntent, access: WorkAccess) throws -> WorkOutcome? {
        guard access.author == .localUser else { throw WorkRefusal.forbidden }
        let fd = try lockWrites()
        defer { close(fd) }
        return try access.whileAuthorized {
            let context = modelContext()
            try authorize(access, target: target, in: snapshot(in: context))
            return try storedOutcome(operationID, target: target, author: author, intent: intent, in: context)
        }
    }

    private func storedOutcome(_ operation: UUID, target: WorkContext, author: WorkAuthor, intent: WorkGuidanceIntent? = nil, in context: ModelContext) throws -> WorkOutcome? {
        guard let row = try operationRow(operation, in: context) else { return nil }
        guard try row.owner == digest(author), row.projectID == target.projectID,
              row.taskID == target.taskID else { throw WorkRefusal.forbidden }
        guard row.phaseID == target.phaseID else { throw WorkRefusal.forbidden }
        if let intent, try row.guidanceWitness != digest(intent) { throw WorkRefusal.operationMismatch }
        return try JSONDecoder().decode(WorkOutcome.self, from: row.outcome)
    }

    private func read(_ target: WorkContext, access: WorkAccess) throws -> WorkTask? {
        let context = modelContext()
        try authorize(access, target: target, in: snapshot(in: context))
        guard let row = try taskRow(target.taskID, in: context), row.projectID == target.projectID,
              let data = row.payload else { return nil }
        return try JSONDecoder().decode(WorkTask.self, from: data)
    }

    public func task(_ target: WorkContext, access: WorkAccess) throws -> WorkTask? {
        guard target.phaseID == nil else { throw WorkRefusal.invalidInput }
        let fd = try lockWrites()
        defer { close(fd) }
        return try access.whileAuthorized { try read(target, access: access) }
    }

    public func phase(_ target: WorkContext, access: WorkAccess) throws -> WorkPhaseSnapshot? {
        guard let id = target.phaseID else { throw WorkRefusal.invalidInput }
        let fd = try lockWrites()
        defer { close(fd) }
        return try access.whileAuthorized { try read(target, access: access).flatMap { .init($0, phaseID: id) } }
    }

    /// Source membership, revision and the canonical record are checked in the same locked read.
    public func continuityHistory(_ anchor: WorkAnchor, target: WorkContext, expectedRevision: Int,
                                  access: WorkAccess) throws -> WorkContinuityExcerpt? {
        let fd = try lockWrites()
        defer { close(fd) }
        return try access.whileAuthorized {
            guard let task = try read(target, access: access) else { throw WorkRefusal.missing }
            guard task.revision == expectedRevision else { throw WorkContinuityError.stale(current: task.revision) }
            let facts: WorkFacts
            if let phaseID = target.phaseID {
                guard let phase = task.phases.first(where: { $0.id == phaseID }) else { throw WorkRefusal.missing }
                facts = phase.facts
            } else { facts = task.facts }
            guard facts.links.contains(where: { $0.anchor == anchor }) ||
                    facts.assessment?.evidence.contains(where: { $0.anchor == anchor }) == true ||
                    facts.executions.contains(where: { $0.turn.map(WorkAnchor.turn) == anchor }) else {
                throw WorkRefusal.forbidden
            }
            guard !task.unavailable.contains(anchor), let segment = anchor.segment else { return nil }
            let context = modelContext()
            let library = try snapshot(in: context)
            guard library.sessions.contains(where: {
                $0.projectID == target.projectID && $0.id == segment.sessionID && $0.historySegments.contains(segment)
            }) else { return nil }
            switch anchor {
            case .message(let ref):
                guard let message = try historyMessage(ref, in: context) else { return nil }
                let partial = try historyIsPartial(segment, childID: ref.childID, in: context) || !message.missingFiles.isEmpty
                if message.item.kind == .tool, let tool = message.item.tool {
                    let output = tool.historicalOutput
                    return .init(source: output.text, role: "runtime tool · " + tool.state.rawValue,
                                 runtimeID: message.runtimeID, upstreamTruncated: output.truncated, partial: partial)
                }
                guard !message.item.text.isEmpty else { return nil }
                return .init(source: message.item.text, role: message.item.kind.rawValue, runtimeID: message.runtimeID,
                             delivery: message.delivery, partial: partial)
            case .turn(let ref):
                guard let turn = try historyTurn(ref, in: context) else { return nil }
                return .init(source: "runtime turn · " + turn.record.status.rawValue,
                             partial: try historyIsPartial(segment, childID: ref.childID, in: context))
            default: return nil
            }
        }
    }

    public func tasks(access: WorkAccess) throws -> [WorkTask] {
        let fd = try lockWrites()
        defer { close(fd) }
        let context = modelContext()
        return try access.whileAuthorized {
            try authorize(access, target: nil, in: snapshot(in: context))
            let project = access.projectID
            return try context.fetch(FetchDescriptor<WorkTaskRow>(predicate: #Predicate { $0.projectID == project },
                                                                    sortBy: [SortDescriptor(\.id)]))
                .compactMap { try $0.payload.map { try JSONDecoder().decode(WorkTask.self, from: $0) } }
        }
    }

    func persist(_ task: WorkTask, deleting: Bool, row: WorkTaskRow?, in context: ModelContext) throws {
        let payload = deleting ? nil : try JSONEncoder().encode(task)
        if let row { row.payload = payload; row.revision = task.revision }
        else { context.insert(WorkTaskRow(task, payload: payload)) }
        let id = task.id
        let rows = try context.fetch(FetchDescriptor<WorkEvidenceRow>(predicate: #Predicate { $0.taskID == id }))
        let segments = deleting ? [] : Set(currentEvidence(task).compactMap { $0.anchor.segment?.segmentID })
        for row in rows where !segments.contains(row.segmentID) { context.delete(row) }
        for segment in segments.subtracting(rows.map(\.segmentID)) {
            context.insert(WorkEvidenceRow(taskID: id, segmentID: segment))
        }
    }

    private func currentEvidence(_ task: WorkTask) -> [WorkEvidence] {
        ([task.facts] + task.phases.map(\.facts)).compactMap(\.assessment)
            .filter { $0.state != .invalidated }.flatMap(\.evidence)
    }

    func reconcileTaskEvidence(in segment: HistorySegment, context: ModelContext) throws -> Bool {
        var changed = false
        let id = segment.segmentID
        let index = try context.fetch(FetchDescriptor<WorkEvidenceRow>(predicate: #Predicate { $0.segmentID == id }))
        for entry in index {
            guard let row = try taskRow(entry.taskID, in: context), let data = row.payload else { throw RuntimeStorageError.invalid }
            var task = try JSONDecoder().decode(WorkTask.self, from: data)
            let affected = try currentEvidence(task).filter {
                try $0.anchor.segment == segment && witness($0.anchor, in: context)?.digest != $0.fingerprint
            }
            if !affected.isEmpty {
                changed = true
                task.historyChanged(removed: [], changed: Set(affected.map(\.anchor)), date: Date())
                try persist(task, deleting: false, row: row, in: context)
            }
        }
        return changed
    }
}

extension SwiftDataWorkspaceStore {
    public func taskRevisions(in project: UUID) async throws -> [UUID: Int] {
        let fd = try lockWrites()
        defer { close(fd) }
        return try taskRevisions(in: project, context: modelContext())
    }

    private func taskRevisions(in project: UUID, context: ModelContext) throws -> [UUID: Int] {
        let rows = try context.fetch(FetchDescriptor<WorkTaskRow>(predicate: #Predicate { $0.projectID == project && $0.payload != nil }))
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.revision) })
    }

    func removeTaskReferences(from prior: WorkspaceSnapshot, to next: WorkspaceSnapshot,
                              confirmation: ProjectDeletionSummary?, context: ModelContext) throws {
        let removedProjects = Set(prior.projects.map(\.id)).subtracting(next.projects.map(\.id))
        for project in removedProjects {
            let revisions = try taskRevisions(in: project, context: context)
            let approved = confirmation?.id == project ? confirmation?.taskRevisions : nil
            guard revisions == (approved ?? [:]) else { throw ProjectDeletionConflict.changed }
            for row in try context.fetch(FetchDescriptor<WorkTaskRow>(predicate: #Predicate { $0.projectID == project })) {
                let id = row.id
                for entry in try context.fetch(FetchDescriptor<WorkEvidenceRow>(predicate: #Predicate { $0.taskID == id })) {
                    context.delete(entry)
                }
                context.delete(row)
            }
            for row in try context.fetch(FetchDescriptor<WorkOperationRow>(predicate: #Predicate { $0.projectID == project })) {
                context.delete(row)
            }
        }
        let remaining = Dictionary(grouping: next.sessions, by: \.projectID)
        for (project, sessions) in Dictionary(grouping: prior.sessions, by: \.projectID) where !removedProjects.contains(project) {
            let current = remaining[project] ?? []
            let removedSessions = Set(sessions.map(\.id)).subtracting(current.map(\.id))
            let removedSegments = Set(sessions.flatMap(\.historySegments)).subtracting(current.flatMap(\.historySegments))
            guard !removedSessions.isEmpty || !removedSegments.isEmpty else { continue }
            for row in try context.fetch(FetchDescriptor<WorkTaskRow>(predicate: #Predicate { $0.projectID == project })) {
                guard let data = row.payload else { continue }
                var task = try JSONDecoder().decode(WorkTask.self, from: data)
                let lost = task.referencedAnchors.filter { anchor in
                    removedSessions.contains(anchor.sessionID) || anchor.segment.map(removedSegments.contains) == true
                }
                guard !lost.isEmpty else { continue }
                task.historyChanged(removed: lost, changed: [], date: Date())
                try persist(task, deleting: false, row: row, in: context)
            }
        }
    }
}

enum TaskTransactionBoundary { case beforeSave, afterSave }
