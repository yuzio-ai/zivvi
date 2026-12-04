import Foundation

extension String {
    fileprivate var hasContent: Bool { !trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

private extension WorkPlan {
    func validate() throws {
        guard title.hasContent, goal.hasContent, requirement?.hasContent != false,
              candidate?.hasContent != false, nextStep?.hasContent != false else { throw WorkRefusal.invalidInput }
    }
}

public extension WorkCommand {
    var allowsAgent: Bool {
        switch self {
        case .create, .start, .pause, .resume, .complete, .link, .reportExecution, .observeExecution, .decide, .block, .resolve: true
        default: false
        }
    }

    var anchors: [WorkAnchor] {
        switch self {
        case .create(_, _, let links): links.map(\.anchor)
        case .link(let link): [link.anchor]
        case .assess(_, _, let evidence): evidence
        case .observeExecution(_, _, let turn): [.turn(turn)]
        default: []
        }
    }
}

extension WorkTask {
    /// Pure transition over the last committed aggregate. Storage resolves evidence and the
    /// observed turn under its write lock before supplying these inputs.
    public static func applying(_ request: WorkRequest, to previous: Self?, author: WorkAuthor,
                                date: Date, evidence: [WorkEvidence] = [], observed: WorkExecutionState? = nil) throws -> Self {
        guard request.reason.hasContent else { throw WorkRefusal.invalidInput }
        if author != .localUser && !request.command.allowsAgent { throw WorkRefusal.forbidden }
        var task: Self
        if case let .create(plan, seeds, links) = request.command {
            guard previous == nil else { throw WorkRefusal.identityInUse }
            guard request.target.phaseID == nil, Set(seeds.map(\.id)).count == seeds.count,
                  links.allSatisfy({ $0.purpose.hasContent }) else { throw WorkRefusal.invalidInput }
            try plan.validate()
            task = Self(id: request.target.taskID, projectID: request.target.projectID, facts: .init(plan: plan))
            task.facts.links = links
            for seed in seeds { try task.add(seed) }
        } else {
            guard let previous else { throw WorkRefusal.missing }
            task = previous
        }
        let stamp = WorkStamp(author: author, date: date, reason: request.reason, revision: task.revision + 1)
        let index = request.target.phaseID.flatMap { id in task.phases.firstIndex { $0.id == id } }
        if request.target.phaseID != nil && index == nil { throw WorkRefusal.missing }
        guard task.unavailable.isDisjoint(with: request.command.anchors) else { throw WorkRefusal.historyUnavailable }
        try task.transition(request.command, phase: index, stamp: stamp, evidence: evidence, observed: observed)
        task.revision = stamp.revision
        let assessment: WorkAssessment?
        if case .assess = request.command {
            assessment = (index.map { task.phases[$0].facts } ?? task.facts).assessment
        } else { assessment = nil }
        task.changes.append(.init(operationID: request.operationID, phaseID: request.target.phaseID, stamp: stamp,
                                  kind: .command(request.command), assessment: assessment))
        return task
    }

    private var editable: Bool { !archived && [.planned, .active, .paused].contains(state) }

    private mutating func add(_ seed: WorkPhaseSeed) throws {
        try seed.plan.validate()
        guard !phases.contains(where: { $0.id == seed.id }) else { throw WorkRefusal.identityInUse }
        phases.append(.init(id: seed.id, facts: .init(plan: seed.plan)))
    }

    private mutating func transition(_ command: WorkCommand, phase index: Int?, stamp: WorkStamp,
                                     evidence: [WorkEvidence], observed: WorkExecutionState?) throws {
        var scope = index.map { phases[$0].facts } ?? facts
        let phase = index.map { phases[$0].state }
        let working = !archived && [.planned, .active].contains(state)
        func require(_ condition: Bool) throws { if !condition { throw WorkRefusal.invalidTransition } }
        switch command {
        case .create: break
        case .start:
            try require(working)
            if let index { try require(phase == .planned); phases[index].state = .active }
            else { try require(state == .planned); state = .active }
        case .pause, .resume:
            try require(index == nil && !archived && state == (command == .pause ? .active : .paused))
            state = command == .pause ? .paused : .active
        case .complete:
            try require(working && (phase == nil || phase == .planned || phase == .active))
            if scope.plan.requirement != nil && scope.acceptance != .passed { throw WorkRefusal.acceptanceRequired }
            if let index { phases[index].state = .completed }
            else {
                guard phases.allSatisfy({ !$0.inPlan || $0.state == .completed }) else { throw WorkRefusal.unfinishedPhases }
                state = .completed
            }
        case .cancel, .skip:
            try require(editable)
            if let index {
                try require(phase == .planned || phase == .active)
                phases[index].state = command == .skip ? .skipped : .cancelled
            } else { try require(command == .cancel); state = .cancelled }
        case .reopen:
            try require(!archived)
            if let index {
                try require(state != .cancelled && (phase == .completed || phase == .skipped || phase == .cancelled))
                phases[index].state = .planned
                if state == .completed { state = .active }
            } else { try require(state == .completed || state == .cancelled); state = .active }
            scope.assessment?.state = .invalidated
        case .archive, .unarchive:
            try require(index == nil && archived == (command == .unarchive))
            archived.toggle()
        case .delete: try require(index == nil)
        case .addPhase(let seed):
            try require(editable && index == nil)
            try add(seed)
        case .reorder(let order):
            try require(editable && index == nil)
            let lookup = Dictionary(uniqueKeysWithValues: phases.map { ($0.id, $0) })
            guard order.count == lookup.count, Set(order) == Set(lookup.keys) else { throw WorkRefusal.invalidInput }
            phases = order.compactMap { lookup[$0] }
        case .edit(let plan):
            try require(editable && phase != .skipped && phase != .cancelled)
            try plan.validate()
            if plan.goal != scope.plan.goal || plan.requirement != scope.plan.requirement || plan.candidate != scope.plan.candidate {
                scope.assessment?.state = .invalidated
                reopenForCorrection(phase: index)
            }
            scope.plan = plan
        case .link(let link):
            try require(editable)
            guard link.purpose.hasContent else { throw WorkRefusal.invalidInput }
            guard !scope.links.contains(link) else { throw WorkRefusal.identityInUse }
            scope.links.append(link)
        case .assess(let passed, let coverage, let anchors):
            guard let requirement = scope.plan.requirement, coverage.hasContent,
                  evidence.map(\.anchor) == anchors, Set(anchors).count == anchors.count else { throw WorkRefusal.invalidInput }
            if passed { try require(editable && phase != .skipped && phase != .cancelled) }
            scope.assessment = .init(requirement: requirement, candidate: scope.plan.candidate, coverage: coverage,
                                     evidence: evidence, stamp: stamp, state: passed ? .passed : .failed)
            if !passed { reopenForCorrection(phase: index) }
        case .invalidate:
            try require(scope.acceptance == .passed || scope.acceptance == .failed)
            scope.assessment?.state = .invalidated
            reopenForCorrection(phase: index)
        case .reportExecution(let id, let activity, let result):
            try record(id, activity: activity, result: result, turn: nil, stamp: stamp,
                       allowNew: working && (phase == nil || phase == .planned || phase == .active), in: &scope)
        case .reconcileExecution(let id, let correction):
            guard let i = scope.executions.firstIndex(where: { $0.id == id }) else { throw WorkRefusal.missing }
            let old = scope.executions[i]
            let corrected: WorkExecutionState = correction == .unknown ? .unknown : .interrupted
            try require(old.turn == nil && [.queued, .running, .unknown].contains(old.state) && old.state != corrected)
            scope.executions[i].state = corrected
            scope.executions[i].lastUpdate = stamp
        case .observeExecution(let id, let activity, let turn):
            guard let observed else { throw WorkRefusal.historyUnavailable }
            let backfill = !archived && state == .paused && [.succeeded, .failed, .interrupted].contains(observed)
            try record(id, activity: activity, result: observed, turn: turn, stamp: stamp,
                       allowNew: (working || backfill) && (phase == nil || phase == .planned || phase == .active), in: &scope)
        case .decide(let text):
            try require(editable)
            guard text.hasContent else { throw WorkRefusal.invalidInput }
        case .block(let id, let issue):
            try require(editable)
            guard issue.hasContent else { throw WorkRefusal.invalidInput }
            guard !scope.blockers.contains(where: { $0.id == id }) else { throw WorkRefusal.identityInUse }
            scope.blockers.append(.init(id: id, issue: issue, author: stamp.author, resolved: false))
        case .resolve(let id):
            try require(editable)
            guard let i = scope.blockers.firstIndex(where: { $0.id == id }) else { throw WorkRefusal.missing }
            guard stamp.author == .localUser || scope.blockers[i].author == stamp.author else { throw WorkRefusal.forbidden }
            try require(!scope.blockers[i].resolved)
            scope.blockers[i].resolved = true
        }
        if let index { phases[index].facts = scope } else { facts = scope }
    }

    private func record(_ id: UUID, activity: String, result: WorkExecutionState, turn: HistoryTurnReference?,
                        stamp: WorkStamp, allowNew: Bool, in scope: inout WorkFacts) throws {
        guard activity.hasContent else { throw WorkRefusal.invalidInput }
        if let i = scope.executions.firstIndex(where: { $0.id == id }) {
            let old = scope.executions[i]
            guard old.turn == turn, old.activity == activity,
                  old.reportedBy == stamp.author || (turn != nil && stamp.author == .localUser) else { throw WorkRefusal.forbidden }
            guard [.queued, .running, .unknown].contains(old.state), result != .queued, result != old.state else {
                throw WorkRefusal.invalidTransition
            }
            scope.executions[i].state = result
            scope.executions[i].lastUpdate = stamp
        } else {
            guard allowNew else { throw WorkRefusal.invalidTransition }
            guard !(phases.map(\.facts) + [facts]).contains(where: { $0.executions.contains(where: { $0.id == id }) }) else {
                throw WorkRefusal.identityInUse
            }
            scope.executions.append(.init(id: id, activity: activity, reportedBy: stamp.author, turn: turn, lastUpdate: stamp, state: result))
        }
    }
}
