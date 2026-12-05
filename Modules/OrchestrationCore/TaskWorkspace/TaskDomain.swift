import Foundation

public extension Notification.Name {
    static let workTasksDidCommit = Notification.Name("Zivvi.WorkTasksDidCommit")
}

public struct WorkContext: Codable, Hashable, Sendable {
    public let projectID: UUID
    public let taskID: UUID
    public let phaseID: UUID?
    public init(projectID: UUID, taskID: UUID, phaseID: UUID? = nil) {
        self.projectID = projectID
        self.taskID = taskID
        self.phaseID = phaseID
    }
}

public enum WorkAnchor: Codable, Hashable, Sendable {
    case session(UUID)
    case segment(HistorySegment)
    case child(HistorySegment, UUID)
    case turn(HistoryTurnReference)
    case message(HistoryMessageReference)

    public var segment: HistorySegment? {
        switch self {
        case .session: nil
        case .segment(let segment), .child(let segment, _): segment
        case .turn(let ref): ref.segment
        case .message(let ref): ref.segment
        }
    }
    public var sessionID: UUID {
        switch self {
        case .session(let id): id
        case .segment(let segment), .child(let segment, _): segment.sessionID
        case .turn(let ref): ref.segment.sessionID
        case .message(let ref): ref.segment.sessionID
        }
    }
    public var childID: UUID? {
        switch self {
        case .child(_, let id): id
        case .turn(let ref): ref.childID
        case .message(let ref): ref.childID
        default: nil
        }
    }
}

public enum WorkAuthor: Codable, Equatable, Sendable {
    case localUser
    case agent(runtimeID: String, segment: HistorySegment, childID: UUID?)
    case historyStore
}

/// Host-issued authority. Only the command is decoded from external input.
public final class WorkAccess: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true

    /// The host retires this handle when its connection, consent or invocation scope ends.
    public func revoke() { lock.withLock { valid = false } }

    public func whileAuthorized<T>(_ action: () throws -> T) throws -> T {
        try lock.withLock {
            guard valid else { throw WorkRefusal.forbidden }
            return try action()
        }
    }

    public let projectID: UUID
    public let binding: WorkContext?
    public let author: WorkAuthor
    public init(userIn projectID: UUID) {
        self.projectID = projectID
        binding = nil
        author = .localUser
    }
    public init(agent runtimeID: String, segment: HistorySegment, childID: UUID?, boundTo target: WorkContext) {
        projectID = target.projectID
        binding = target
        author = .agent(runtimeID: runtimeID, segment: segment, childID: childID)
    }
}

public enum WorkTaskState: String, Codable, Sendable { case planned, active, paused, completed, cancelled }
public enum WorkPhaseState: String, Codable, Sendable { case planned, active, completed, skipped, cancelled }
public enum WorkExecutionState: String, Codable, Sendable { case queued, running, succeeded, failed, interrupted, unknown }
/// A user can qualify or close a report when its original author is no longer available.
public enum WorkExecutionCorrection: String, Codable, Sendable { case unknown, interrupted }
public enum WorkAcceptanceState: String, Codable, Sendable { case unverified, passed, failed, invalidated }
public enum WorkAttention: String, Sendable { case blocked, needsAcceptance, running, uncertainExecution }

public struct WorkPlan: Codable, Equatable, Sendable {
    public let title: String
    public let goal: String
    public let requirement: String?
    public let candidate: String?
    public let nextStep: String?
    public init(_ title: String, goal: String, requirement: String? = nil, candidate: String? = nil, nextStep: String? = nil) {
        self.title = title
        self.goal = goal
        self.requirement = requirement
        self.candidate = candidate
        self.nextStep = nextStep
    }
}

public struct WorkPhaseSeed: Codable, Equatable, Sendable {
    public let id: UUID
    public let plan: WorkPlan
    public init(id: UUID, plan: WorkPlan) { self.id = id; self.plan = plan }
}

public struct WorkLink: Codable, Equatable, Sendable {
    public let anchor: WorkAnchor
    public let purpose: String
    public init(_ anchor: WorkAnchor, purpose: String) { self.anchor = anchor; self.purpose = purpose }
}

public enum WorkCommand: Codable, Equatable, Sendable {
    case create(WorkPlan, phases: [WorkPhaseSeed], links: [WorkLink])
    case start, pause, resume, complete, cancel, reopen, archive, unarchive, delete
    case edit(WorkPlan), addPhase(WorkPhaseSeed), reorder([UUID]), skip
    case link(WorkLink)
    case reportExecution(id: UUID, activity: String, state: WorkExecutionState)
    case reconcileExecution(id: UUID, correction: WorkExecutionCorrection)
    case observeExecution(id: UUID, activity: String, turn: HistoryTurnReference)
    case assess(passed: Bool, coverage: String, evidence: [WorkAnchor])
    case invalidate
    case decide(String), block(id: UUID, issue: String), resolve(UUID)
}

public struct WorkRequest: Codable, Equatable, Sendable {
    public let operationID: UUID
    public let target: WorkContext
    public let expectedRevision: Int
    public let reason: String
    public let command: WorkCommand
    public init(_ command: WorkCommand, target: WorkContext, expectedRevision: Int, operationID: UUID, reason: String) {
        self.command = command
        self.target = target
        self.expectedRevision = expectedRevision
        self.operationID = operationID
        self.reason = reason
    }
}

public enum WorkRefusal: Error, Codable, Equatable, Sendable {
    case forbidden, missing, identityInUse, invalidInput, invalidTransition, historyUnavailable
    case acceptanceRequired, unfinishedPhases, operationMismatch
}

public struct WorkReceipt: Codable, Equatable, Sendable {
    public let operationID: UUID
    public let target: WorkContext
    public let revision: Int
    public let date: Date
    public init(_ request: WorkRequest, revision: Int, date: Date) {
        operationID = request.operationID
        target = request.target
        self.revision = revision
        self.date = date
    }
}

public enum WorkOutcome: Codable, Equatable, Sendable {
    case committed(WorkReceipt), rejected(WorkRefusal), conflict(current: Int), unknown
}

public protocol TaskWorkspace: Sendable {
    func submit(_ request: WorkRequest, access: WorkAccess) async -> WorkOutcome
    func outcome(for operation: UUID, target: WorkContext, access: WorkAccess) async throws -> WorkOutcome?
    func receipt(for operation: UUID, target: WorkContext, access: WorkAccess) async throws -> WorkReceipt?
    func task(_ target: WorkContext, access: WorkAccess) async throws -> WorkTask?
    func phase(_ target: WorkContext, access: WorkAccess) async throws -> WorkPhaseSnapshot?
    func tasks(access: WorkAccess) async throws -> [WorkTask]
}

public enum WorkGuidanceIntent: Codable, Equatable, Sendable {
    case start, complete, create(WorkEvidence)
}

/// Extra operations for host-mediated guidance. Receipt recovery never restores an Agent's authority.
public protocol GuidedTaskWorkspace: TaskWorkspace, HistoryReader {
    func planFingerprint(_ ref: HistoryMessageReference, access: WorkAccess) async throws -> String?
    func submitGuidedCreate(_ request: WorkRequest, source: HistoryMessageReference,
                            fingerprint: String, access: WorkAccess) async -> WorkOutcome
    func guidanceOutcome(operationID: UUID, target: WorkContext, author: WorkAuthor,
                         intent: WorkGuidanceIntent, access: WorkAccess) async throws -> WorkOutcome?
}
