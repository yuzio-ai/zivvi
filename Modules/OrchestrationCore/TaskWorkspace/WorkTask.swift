import Foundation

public struct WorkStamp: Codable, Equatable, Sendable {
    public let author: WorkAuthor
    public let date: Date
    public let reason: String
    public let revision: Int
}

public struct WorkExecution: Codable, Equatable, Sendable {
    public let id: UUID
    public let activity: String
    public let reportedBy: WorkAuthor
    /// Observations read the status from this exact committed turn.
    public let turn: HistoryTurnReference?
    public internal(set) var lastUpdate: WorkStamp
    public internal(set) var state: WorkExecutionState
}

public struct WorkEvidence: Codable, Equatable, Sendable {
    public let anchor: WorkAnchor
    public let fingerprint: String
    public init(_ anchor: WorkAnchor, fingerprint: String) { self.anchor = anchor; self.fingerprint = fingerprint }
}

public struct WorkAssessment: Codable, Equatable, Sendable {
    public let requirement: String
    public let candidate: String?
    public let coverage: String
    public let evidence: [WorkEvidence]
    public let stamp: WorkStamp
    public internal(set) var state: WorkAcceptanceState
}

public struct WorkBlocker: Codable, Equatable, Sendable {
    public let id: UUID
    public let issue: String
    public let author: WorkAuthor
    public internal(set) var resolved: Bool
}

public struct WorkFacts: Codable, Equatable, Sendable {
    public internal(set) var plan: WorkPlan
    public internal(set) var links: [WorkLink] = []
    public internal(set) var executions: [WorkExecution] = []
    public internal(set) var assessment: WorkAssessment?
    public internal(set) var blockers: [WorkBlocker] = []
    public var acceptance: WorkAcceptanceState { assessment?.state ?? .unverified }
    public var attention: Set<WorkAttention> {
        var result = Set<WorkAttention>()
        if blockers.contains(where: { !$0.resolved }) { result.insert(.blocked) }
        if plan.requirement != nil && acceptance != .passed { result.insert(.needsAcceptance) }
        if executions.contains(where: { $0.state == .running }) { result.insert(.running) }
        if executions.contains(where: { $0.state == .unknown }) { result.insert(.uncertainExecution) }
        return result
    }
}

public struct WorkPhase: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public internal(set) var state: WorkPhaseState = .planned
    public internal(set) var facts: WorkFacts
    public var inPlan: Bool { state != .skipped && state != .cancelled }
}

public enum WorkChangeKind: Codable, Equatable, Sendable {
    case command(WorkCommand)
    case historyChanged(Set<WorkAnchor>)
}

public struct WorkChange: Codable, Equatable, Sendable {
    public let operationID: UUID?
    public let phaseID: UUID?
    public let stamp: WorkStamp
    public let kind: WorkChangeKind
    /// The accepted evidence and candidate survive later plan changes.
    public let assessment: WorkAssessment?
}

public struct WorkTask: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let projectID: UUID
    public internal(set) var revision = 0
    public internal(set) var state: WorkTaskState = .planned
    public internal(set) var archived = false
    public internal(set) var facts: WorkFacts
    public internal(set) var phases: [WorkPhase] = []
    public internal(set) var changes: [WorkChange] = []
    /// An explicitly removed anchor never becomes available again by ID reuse.
    public internal(set) var unavailable: Set<WorkAnchor> = []

    public var progress: (completed: Int, required: Int)? {
        let required = phases.filter(\.inPlan)
        return required.isEmpty ? nil : (required.filter { $0.state == .completed }.count, required.count)
    }
    public var activePhases: [WorkPhase] { phases.filter { $0.state == .active } }
    public var attention: Set<WorkAttention> {
        phases.reduce(facts.attention) { signals, phase in
            let phaseSignals = phase.facts.attention
            return signals.union(phase.inPlan ? phaseSignals : phaseSignals.intersection([.running, .uncertainExecution]))
        }
    }
    public var referencedAnchors: Set<WorkAnchor> {
        let previous = changes.compactMap { change -> [WorkAnchor]? in
            if case .command(let command) = change.kind { return command.anchors }
            return nil
        }.flatMap { $0 }
        return (phases.map(\.facts) + [facts]).reduce(into: Set(previous)) { anchors, facts in
            anchors.formUnion(facts.links.map(\.anchor))
            anchors.formUnion(facts.executions.compactMap { $0.turn.map(WorkAnchor.turn) })
            anchors.formUnion(facts.assessment?.evidence.map(\.anchor) ?? [])
        }
    }

    mutating func reopenForCorrection(phase index: Int?) {
        if let index, phases[index].state == .completed { phases[index].state = .planned }
        if index.map({ phases[$0].inPlan }) ?? true {
            if state == .completed { state = .active }
        }
    }

    /// Called in the transaction that removes history or changes retained evidence.
    public mutating func historyChanged(removed: Set<WorkAnchor>, changed: Set<WorkAnchor>, date: Date) {
        let lost = referencedAnchors.intersection(removed).subtracting(unavailable)
        let affected = lost.union(changed)
        var invalidated = Set<WorkAnchor>()
        func invalidate(_ facts: inout WorkFacts) -> Bool {
            guard let assessment = facts.assessment, assessment.state != .invalidated else { return false }
            let matches = Set(assessment.evidence.map(\.anchor)).intersection(affected)
            guard !matches.isEmpty else { return false }
            facts.assessment?.state = .invalidated
            invalidated.formUnion(matches)
            return true
        }
        if invalidate(&facts) { reopenForCorrection(phase: nil) }
        for index in phases.indices where invalidate(&phases[index].facts) { reopenForCorrection(phase: index) }
        guard !lost.isEmpty || !invalidated.isEmpty else { return }
        unavailable.formUnion(lost)
        revision += 1
        let stamp = WorkStamp(author: .historyStore, date: date, reason: "historyChanged", revision: revision)
        changes.append(.init(operationID: nil, phaseID: nil, stamp: stamp,
                             kind: .historyChanged(lost.union(invalidated)), assessment: nil))
    }
}

public struct WorkPhaseSnapshot: Sendable {
    public let revision: Int
    public let planAuthor: WorkAuthor?
    public let taskState: WorkTaskState
    public let archived: Bool
    public let phase: WorkPhase
    public let changes: [WorkChange]
    public let unavailable: Set<WorkAnchor>
    public init?(_ task: WorkTask, phaseID: UUID) {
        guard let phase = task.phases.first(where: { $0.id == phaseID }) else { return nil }
        revision = task.revision
        planAuthor = task.planAuthor(phaseID: phaseID)
        taskState = task.state
        archived = task.archived
        self.phase = phase
        let scopedChanges = task.changes.filter { $0.phaseID == phaseID }
        var anchors = Set(phase.facts.links.map(\.anchor))
        anchors.formUnion(phase.facts.executions.compactMap { $0.turn.map(WorkAnchor.turn) })
        for change in scopedChanges {
            if case let .command(command) = change.kind { anchors.formUnion(command.anchors) }
        }
        unavailable = task.unavailable.intersection(anchors)
        changes = task.changes.compactMap { change in
            if change.phaseID == phaseID { return change }
            guard case let .historyChanged(affected) = change.kind else { return nil }
            let visible = affected.intersection(anchors)
            guard !visible.isEmpty else { return nil }
            return .init(operationID: nil, phaseID: phaseID, stamp: change.stamp,
                         kind: .historyChanged(visible), assessment: nil)
        }
    }
}
