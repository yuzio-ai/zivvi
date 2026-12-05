import CryptoKit
import Foundation

public struct WorkContinuationEvidence: Codable, Equatable, Sendable {
    public let anchor: WorkAnchor
    public let fingerprint: String
    public let partial: Bool
    public let truncated: Bool
    public init(anchor: WorkAnchor, excerpt: WorkContinuityExcerpt) {
        self.anchor = anchor
        fingerprint = excerpt.fingerprint
        partial = excerpt.partial
        truncated = excerpt.truncated
    }
}

/// Durable user intent. Material from history is reread rather than copied into this record.
public struct WorkContinuationSelection: Codable, Equatable, Sendable {
    public let target: WorkContext
    public let revision: Int
    public let directory: String
    public let confirmedHead: String?
    public let summaryFingerprint: String?
    public var includeSummary: Bool { summaryFingerprint != nil }
    public static func fingerprint(_ text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
    }
    public let evidence: [WorkContinuationEvidence]
    public let note: String

    public init(target: WorkContext, revision: Int, directory: String, confirmedHead: String? = nil, summary: String?,
                evidence: [WorkContinuationEvidence], note: String) {
        self.target = target
        self.revision = revision
        self.directory = directory
        self.confirmedHead = confirmedHead
        summaryFingerprint = summary.map(Self.fingerprint)
        self.evidence = evidence
        self.note = note
    }
}

public struct WorkContinuation: Codable, Equatable, Sendable {
    public let materials: WorkContinuationSelection
    public let recipient: HistorySegment
    public let runtimeID: String
    public internal(set) var submissionID: UUID?
    public internal(set) var lastRejectedSubmissionID: UUID?
    public internal(set) var delivered = false
}

public enum WorkContinuationError: Error, LocalizedError {
    case stale, missing, directory, busy, storage, size, candidate
    public var errorDescription: String? {
        switch self {
        case .stale: String(localized: "接续目标或材料已变化，请重新审阅。", bundle: #bundle)
        case .missing: String(localized: "接续目标或选中的历史已不可用。", bundle: #bundle)
        case .directory: String(localized: "接续工作目录已变化或不可用。", bundle: #bundle)
        case .busy: String(localized: "请先核对待处理的发送或会话操作。", bundle: #bundle)
        case .storage: String(localized: "接续意图未能保存。", bundle: #bundle)
        case .candidate: String(localized: "登记的 Git 候选与目录 HEAD 未能核对，请检查后重新审阅。", bundle: #bundle)
        case .size: String(localized: "选中的接续材料过长，请减少摘录或附注。", bundle: #bundle)
        }
    }
}

extension WorkContinuationSelection {
    /// This exact text is used both for user review and for the last check before transport.
    func rendered(snapshot: WorkContinuitySnapshot, using domain: any TaskWorkspace) async throws -> String {
        guard revision > 0, evidence.count <= 8, Set(evidence.map(\.anchor)).count == evidence.count,
              note.utf8.count <= 2_048 else { throw WorkContinuationError.size }
        let access = WorkAccess(userIn: target.projectID)
        guard snapshot.target == target, snapshot.revision == revision else { throw WorkContinuationError.stale }
        var output = ["ProjectID \(target.projectID.uuidString)", "TaskID \(target.taskID.uuidString)"]
        if let id = target.phaseID { output.append("PhaseID \(id.uuidString)") }
        output.append("Revision \(revision)")
        output.append(String(localized: "接续目录：\(directory)", bundle: #bundle))
        if let confirmedHead { output.append("Git HEAD = " + confirmedHead) }
        if let summaryFingerprint {
            guard Self.fingerprint(snapshot.text) == summaryFingerprint else { throw WorkContinuationError.stale }
            if snapshot.truncated { output.append(String(localized: "工作概览已截断", bundle: #bundle)) }
            output.append(snapshot.text)
        }
        if !evidence.isEmpty {
            guard let reader = domain as? any WorkContinuityReading else { throw WorkContinuationError.missing }
            for item in evidence {
                guard let excerpt = try await reader.continuityHistory(item.anchor, target: target, expectedRevision: revision, access: access),
                      WorkContinuationEvidence(anchor: item.anchor, excerpt: excerpt) == item else { throw WorkContinuationError.stale }
                guard let source = snapshot.references.first(where: { $0.anchor == item.anchor && !$0.unavailable }) else { throw WorkContinuationError.missing }
                output.append(source.token)
                if excerpt.partial { output.append(String(localized: "历史来源不完整", bundle: #bundle)) }
                if excerpt.truncated { output.append(String(localized: "摘录已截断", bundle: #bundle)) }
                output.append(excerpt.text)
            }
        }
        if !note.isEmpty { output.append(String(localized: "用户附注：\(note)", bundle: #bundle)) }
        let text = output.joined(separator: "\n\n")
        guard text.utf8.count <= 32 * 1_024 else { throw WorkContinuationError.size }
        return text
    }
}
