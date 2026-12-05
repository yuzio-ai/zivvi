import CryptoKit
import Foundation

/// A reference is an address in committed work, never a grant to read its descendants.
public struct WorkContinuityReference: Codable, Equatable, Sendable {
    public let anchor: WorkAnchor
    public let label: String
    public let unavailable: Bool

    /// Stable wire representation independent of Swift's synthesized enum coding.
    public var token: String {
        switch anchor {
        case .session(let id): return "session/\(id)"
        case .segment(let s): return "segment/\(s.sessionID)/\(s.segmentID)"
        case .child(let s, let id): return "child/\(s.sessionID)/\(s.segmentID)/\(id)"
        case .turn(let r): return "turn/\(r.segment.sessionID)/\(r.segment.segmentID)/\(r.childID?.uuidString ?? "-")/\(r.turnID)"
        case .message(let r): return "message/\(r.segment.sessionID)/\(r.segment.segmentID)/\(r.childID?.uuidString ?? "-")/\(r.messageID)"
        }
    }
}

public struct WorkContinuitySnapshot: Codable, Equatable, Sendable {
    public let target: WorkContext
    public let revision: Int
    public let title: String
    public let text: String
    /// Full registered value when short enough for independent verification; never a shortened Git OID.
    public let candidate: String?
    /// Single-line, bounded display including registered values too long for a raw candidate.
    public let candidatePreview: String?
    public let candidateTruncated: Bool
    public let references: [WorkContinuityReference]
    public let truncated: Bool
}

public struct WorkContinuityExcerpt: Codable, Equatable, Sendable {
    public let text: String
    public let fingerprint: String
    public let truncated: Bool

    public let partial: Bool
    /// Only a user message has a delivery dimension. A missing recorded state stays unconfirmed.
    public let delivery: DeliveryState?

    /// Fingerprint the exact selected source, including bytes outside the displayed excerpt.
    public init(source: String, role: String? = nil, runtimeID: String? = nil, delivery: DeliveryState? = nil,
                upstreamTruncated: Bool = false, partial: Bool = false) {
        self.delivery = role == "user" ? delivery : nil
        let deliveryLabel = role == "user" ? "delivery=" + (delivery?.rawValue ?? "unrecorded") : nil
        let sources = [role, runtimeID, deliveryLabel].compactMap { $0 }.map { continuityDisplay($0, bytes: 96) }
        let attribution = sources.map { $0.text }.joined(separator: " · ")
        let header = attribution.isEmpty ? "" : attribution + "\n"
        let prefix = continuityPrefix(source, bytes: 8192 - header.utf8.count)
        self.partial = partial
        text = header + prefix.text
        var digest = SHA256()
        // Preserve exact attribution even when its display is shortened.
        for field in [role, runtimeID, deliveryLabel] {
            let bytes = field.map { Data($0.utf8) }
            digest.update(data: Data("\(bytes?.count ?? -1):".utf8))
            if let bytes { digest.update(data: bytes) }
        }
        digest.update(data: Data(source.utf8))
        fingerprint = Data(digest.finalize()).base64EncodedString()
        truncated = prefix.cut || upstreamTruncated || sources.contains { $0.cut }
    }
}

public enum WorkContinuityError: Error, Equatable, Sendable {
    case stale(current: Int)
}

public protocol WorkContinuityReading: TaskWorkspace {
    func continuityHistory(_ anchor: WorkAnchor, target: WorkContext, expectedRevision: Int,
                           access: WorkAccess) async throws -> WorkContinuityExcerpt?
}

private func continuityPrefix(_ string: String, bytes limit: Int) -> (text: String, cut: Bool) {
    let view = string.utf8
    guard var end = view.index(view.startIndex, offsetBy: limit, limitedBy: view.endIndex),
          end != view.endIndex else { return (string, false) }
    while end > view.startIndex, view[end] & 0xc0 == 0x80 { view.formIndex(before: &end) }
    return (String(decoding: view[..<end], as: UTF8.self), true)
}

/// Keep record boundaries unambiguous in the human-reviewed, machine-readable handoff text.
private func continuityField(_ text: String) -> String {
    var result = ""
    for scalar in text.unicodeScalars {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator:
            result += "\\u{" + String(scalar.value, radix: 16) + "}"
        default:
            if scalar == "\\" { result += "\\" }
            result.unicodeScalars.append(scalar)
        }
    }
    return result
}

private func continuityDisplay(_ text: String, bytes: Int) -> (text: String, cut: Bool) {
    let raw = continuityPrefix(text, bytes: bytes)
    let escaped = continuityPrefix(continuityField(raw.text), bytes: bytes)
    guard raw.cut || escaped.cut else { return escaped }
    return (continuityPrefix(escaped.text, bytes: bytes - "…".utf8.count).text + "…", true)
}

private struct ContinuityBuilder {
    var text = ""
    var title = ""
    var references: [WorkContinuityReference] = []
    var truncated = false
    var candidate: String?
    var candidatePreview: String?
    var candidateTruncated = false

    mutating func line(_ field: String, _ value: String) {
        let display = continuityDisplay(value, bytes: 768)
        let row = continuityField(field) + " = " + display.text + "\n"
        truncated = truncated || display.cut
        guard text.utf8.count + row.utf8.count <= 8192 else { truncated = true; return }
        text += row
    }

    mutating func reference(_ anchor: WorkAnchor, label: String, unavailable: Set<WorkAnchor>) {
        guard !references.contains(where: { $0.anchor == anchor }) else { return }
        guard references.count < 12 else { truncated = true; return }
        let prefix = continuityDisplay(label, bytes: 100)
        truncated = truncated || prefix.cut
        references.append(.init(anchor: anchor, label: prefix.text, unavailable: unavailable.contains(anchor)))
    }

    mutating func append(_ facts: WorkFacts, changes: [WorkChange], unavailable: Set<WorkAnchor>,
                         planAuthor: WorkAuthor?, directory: String?) {
        let shortTitle = continuityDisplay(facts.plan.title, bytes: 256)
        title = shortTitle.text
        line("title", facts.plan.title)
        line("goal", facts.plan.goal)
        if let planAuthor { line("plan.source", Self.source(planAuthor)) }
        if let next = facts.plan.nextStep { line("nextStep", next) }
        if let requirement = facts.plan.requirement { line("acceptance.requirement", requirement) }
        if let value = facts.plan.candidate {
            line("candidate.registered", value)
            let preview = continuityDisplay(value, bytes: 768)
            candidateTruncated = preview.cut
            candidatePreview = preview.text
            if !continuityPrefix(value, bytes: 768).cut { candidate = value }
        }
        line("acceptance", facts.acceptance.rawValue)
        line("workingDirectory.host", directory ?? "unknown")
        if let assessment = facts.assessment {
            line("acceptance.coverage", assessment.coverage)
            line("acceptance.source", Self.source(assessment.stamp.author))
            if let candidate = assessment.candidate { line("acceptance.candidate", candidate) }
            for evidence in assessment.evidence {
                reference(evidence.anchor, label: "evidence · " + assessment.state.rawValue, unavailable: unavailable)
            }
        }
        for link in facts.links { reference(link.anchor, label: link.purpose, unavailable: unavailable) }
        var decisions = 0
        for change in changes.reversed() {
            guard case let .command(.decide(decision)) = change.kind else { continue }
            guard decisions < 6 else { truncated = true; break }
            line("decision[\(change.phaseID?.uuidString ?? "task")] · \(Self.source(change.stamp.author))", decision)
            decisions += 1
        }
        var blockers = 0
        for blocker in facts.blockers where !blocker.resolved {
            guard blockers < 6 else { truncated = true; break }
            line("blocker · \(Self.source(blocker.author))", blocker.issue)
            blockers += 1
        }
        for (index, execution) in facts.executions.reversed().enumerated() {
            guard index < 6 else { truncated = true; break }
            let source = execution.turn == nil ? Self.source(execution.lastUpdate.author) : "runtime observation"
            line("execution.\(execution.state.rawValue) · \(source)", execution.activity)
            if let turn = execution.turn { reference(.turn(turn), label: "runtime turn", unavailable: unavailable) }
        }
    }

    static func source(_ author: WorkAuthor) -> String {
        switch author {
        case .localUser: return "user"
        case .historyStore: return "local history store"
        case .agent(let id, let segment, let child):
            let prefix = continuityPrefix(id, bytes: 96)
            return "agent " + prefix.text + (prefix.cut ? "…" : "") + " · " + segment.segmentID.uuidString +
                (child.map { " · \($0)" } ?? "")
        }
    }
}

public extension TaskWorkspace {
    /// Callers pass only a host-checked receiving directory. Missing directory information stays explicit.
    func continuitySnapshot(_ target: WorkContext, directory: String?, access: WorkAccess) async throws -> WorkContinuitySnapshot? {
        var builder = ContinuityBuilder()
        let revision: Int
        if target.phaseID != nil {
            guard let scoped = try await phase(target, access: access) else { return nil }
            revision = scoped.revision
            builder.line("task.state", scoped.taskState.rawValue)
            builder.line("task.archived", String(scoped.archived))
            builder.line("phase.state", scoped.phase.state.rawValue)
            builder.append(scoped.phase.facts, changes: scoped.changes, unavailable: scoped.unavailable,
                           planAuthor: scoped.planAuthor, directory: directory)
        } else {
            guard let scoped = try await task(target, access: access) else { return nil }
            revision = scoped.revision
            builder.line("task.state", scoped.state.rawValue)
            builder.line("task.archived", String(scoped.archived))
            if let progress = scoped.progress { builder.line("requiredPhases.completed/total", "\(progress.completed)/\(progress.required)") }
            builder.append(scoped.facts, changes: scoped.changes, unavailable: scoped.unavailable,
                           planAuthor: scoped.planAuthor(phaseID: nil), directory: directory)
            for (index, phase) in scoped.phases.enumerated() {
                guard index < 12 else { builder.truncated = true; break }
                builder.line("phase[\(phase.id)].\(phase.state.rawValue)", phase.facts.plan.title)
                if let blocker = phase.facts.blockers.first(where: { !$0.resolved }) {
                    builder.line("phase[\(phase.id)].blocker · \(ContinuityBuilder.source(blocker.author))", blocker.issue)
                    if phase.facts.blockers.lazy.filter({ !$0.resolved }).prefix(2).count > 1 { builder.truncated = true }
                }
            }
        }
        return .init(target: target, revision: revision, title: builder.title, text: builder.text, candidate: builder.candidate,
                     candidatePreview: builder.candidatePreview, candidateTruncated: builder.candidateTruncated,
                     references: builder.references, truncated: builder.truncated)
    }
}

extension WorkTask {
    func planAuthor(phaseID: UUID?) -> WorkAuthor? {
        for change in changes.reversed() {
            switch change.kind {
            case .command(.edit) where change.phaseID == phaseID: return change.stamp.author
            case .command(.create(_, let phases, _)) where phaseID == nil || phases.contains(where: { $0.id == phaseID }):
                return change.stamp.author
            case .command(.addPhase(let seed)) where seed.id == phaseID: return change.stamp.author
            default: continue
            }
        }
        return nil
    }
}
