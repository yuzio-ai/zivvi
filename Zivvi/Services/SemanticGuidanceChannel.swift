import CryptoKit
import Foundation
import OrchestrationCore

/// A proposal endpoint can read its root assistant stream. A separate, revocable
/// WorkAccess exists only for the one create the user approved in a specific turn.
final class SemanticGuidanceChannel: @unchecked Sendable {
    struct Source: Encodable, Sendable {
        let messageID: UUID
        let fingerprint: String
        let excerpt: String
    }

    struct Intent: Encodable, Sendable {
        let target: WorkContext
        let expectedRevision: Int
        let operationID: UUID
        let messageID: UUID
        let planText: String
    }

    /// Register before returning from arm. Coalesce source-change signals while
    /// a read is pending. Only committed content can invalidate this exact permit.
    private final class SourceMonitor: @unchecked Sendable {
        private let observer: NSObjectProtocol
        private let reads: Task<Void, Never>
        private let continuation: AsyncStream<Void>.Continuation

        init(_ source: HistoryMessageReference, check: @escaping @Sendable () async -> Void) {
            let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            self.continuation = continuation
            observer = NotificationCenter.default.addObserver(forName: .workPlanSourcesDidChange,
                                                               object: nil, queue: nil) { notice in
                guard (notice.object as? Set<HistoryMessageReference>)?.contains(source) == true else { return }
                continuation.yield()
            }
            reads = Task {
                for await _ in events {
                    guard !Task.isCancelled else { return }
                    await check()
                }
            }
        }

        func stop() {
            NotificationCenter.default.removeObserver(observer)
            continuation.finish()
            reads.cancel()
        }
    }

    private struct Permit {
        let entry: GuidanceEntry
        let source: HistoryMessageReference
        let fingerprint: String
        let access: WorkAccess
        let monitor: SourceMonitor
        var sending = false
        var firstRequest: WorkRequest?
    }

    let scope: SessionReference
    let readAccess: WorkAccess
    let domain: any GuidedTaskWorkspace
    let journal: GuidanceJournal
    private let lock = NSLock()
    private var instance: UUID?
    private var retired = false
    private var permit: Permit?

    init(scope: SessionReference, domain: any GuidedTaskWorkspace, journal: GuidanceJournal) {
        self.scope = scope
        self.domain = domain
        self.journal = journal
        // This binding is never published and is only passed to the source read API.
        readAccess = WorkAccess(agent: scope.runtimeID, segment: scope.activeHistorySegment, childID: nil,
                                boundTo: .init(projectID: scope.projectID, taskID: UUID()))
    }

    func confirm(_ id: UUID) {
        lock.withLock { if !retired { instance = id } }
    }

    func matches(_ id: UUID) -> Bool { lock.withLock { !retired && instance == id } }
    func holds(_ operation: UUID) -> Bool { lock.withLock { !retired && permit?.entry.operationID == operation } }

    static func digest(_ text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
    }

    func sources() async throws -> [Source] {
        guard lock.withLock({ instance != nil && !retired }) else { throw WorkRefusal.forbidden }
        let page = try await domain.historyTail(scope.activeHistorySegment, childID: nil, before: nil, limit: 24)
        var result: [Source] = []
        for message in page.messages.reversed() where message.item.kind == .assistant {
            guard message.reference.childID == nil, message.reference.segment == scope.activeHistorySegment,
                  message.runtimeID == scope.runtimeID, !message.item.text.isEmpty else { continue }
            let hash = Self.digest(message.item.text)
            guard try await domain.planFingerprint(message.reference, access: readAccess) == hash else { continue }
            result.append(.init(messageID: message.reference.messageID, fingerprint: hash,
                                excerpt: String(decoding: message.item.text.utf8.prefix(768), as: UTF8.self)))
            if result.count == 8 { break }
        }
        return try readAccess.whileAuthorized { result }
    }

    @MainActor func propose(messageID: UUID, fingerprint: String) async throws -> String {
        let ref = HistoryMessageReference(segment: scope.activeHistorySegment, childID: nil, messageID: messageID)
        guard try await domain.planFingerprint(ref, access: readAccess) == fingerprint else { throw WorkRefusal.historyUnavailable }
        return try readAccess.whileAuthorized {
            guard let id = lock.withLock({ retired ? nil : instance }) else { throw WorkRefusal.forbidden }
            // Re-publishing identical content in the same segment preserves dismissal.
            // The exact message anchor still guards the selected plan at commit time.
            let key = ["plan", scope.projectID.uuidString, scope.id.uuidString, scope.segmentID.uuidString,
                       fingerprint].joined(separator: "/")
            let entry = try journal.offer(.init(key: key, segment: ref.segment,
                                                target: .init(projectID: scope.projectID, taskID: UUID()), revision: 0,
                                                action: .create(source: ref, fingerprint: fingerprint, agent: scope.runtimeID, instance: id)))
            return entry.state.rawValue
        }
    }

    func arm(_ entry: GuidanceEntry) throws {
        guard case let .create(source, hash, agent, id) = entry.item.action,
              entry.state == .processing, entry.item.target.phaseID == nil, entry.item.revision == 0,
              entry.item.target.projectID == scope.projectID, source.segment == scope.activeHistorySegment,
              source.childID == nil, agent == scope.runtimeID else { throw WorkRefusal.forbidden }
        try lock.withLock {
            guard !retired, instance == id, permit == nil else { throw WorkRefusal.forbidden }
            let access = WorkAccess(agent: agent, segment: source.segment, childID: nil, boundTo: entry.item.target)
            let monitor = SourceMonitor(source) { [weak self] in
                // A storage read error is inconclusive. A later signal, explicit read
                // or normal lease closure can still resolve the original operation.
                _ = try? await self?.verifySource(for: entry.operationID)
            }
            permit = Permit(entry: entry, source: source, fingerprint: hash, access: access, monitor: monitor)
        }
    }

    func verifySource(for operation: UUID) async throws -> Bool {
        guard let current = lock.withLock({ permit }), current.entry.operationID == operation else { return false }
        let hash = try await domain.planFingerprint(current.source, access: current.access)
        guard hash == current.fingerprint else {
            // Never let the result of an old read consume a newer user's consent.
            cancel(operation, matching: current.access)
            return false
        }
        return holds(operation)
    }

    func boundary(instance: UUID, submission: UUID?, ended: Bool) {
        let old: Permit? = lock.withLock {
            guard self.instance == instance, let current = permit else { return nil }
            if !ended && submission == current.entry.operationID {
                permit?.sending = true
                return nil
            }
            permit = nil
            return current
        }
        if let old { close(old) }
    }

    func cancel(_ operation: UUID, matching access: WorkAccess? = nil) {
        let old: Permit? = lock.withLock {
            guard let current = permit, current.entry.operationID == operation,
                  access == nil || current.access === access else { return nil }
            permit = nil
            return current
        }
        if let old { close(old) }
    }

    func revoke() {
        readAccess.revoke()
        let old: Permit? = lock.withLock {
            retired = true
            defer { permit = nil }
            return permit
        }
        if let old { close(old) }
    }

    /// Close the store handle before resolving an absent receipt. A writer already
    /// admitted by the store has completed its transaction when revoke returns.
    private func close(_ old: Permit) {
        old.access.revoke()
        old.monitor.stop()
        Task { @MainActor [journal, domain] in
            let entry = old.entry
            journal.seal(entry)
            do { try await journal.recover(entry, domain: domain) }
            catch { try? journal.finish(entry, as: .unknown) }
        }
    }

    private func verifiedOutcome(_ current: Permit) async throws -> WorkOutcome? {
        let target = current.entry.item.target
        let evidence = WorkEvidence(.message(current.source), fingerprint: current.fingerprint)
        return try await domain.guidanceOutcome(operationID: current.entry.operationID, target: target,
                author: current.access.author, intent: .create(evidence), access: WorkAccess(userIn: target.projectID))
    }

    private func authorized() throws -> Permit {
        try lock.withLock {
            guard !retired, let permit, permit.sending else { throw WorkRefusal.forbidden }
            return permit
        }
    }

    func intent() async throws -> Intent {
        let current = try authorized()
        guard let message = try await domain.historyMessage(current.source),
              Self.digest(message.item.text) == current.fingerprint,
              try await domain.planFingerprint(current.source, access: current.access) == current.fingerprint else {
            cancel(current.entry.operationID, matching: current.access)
            throw WorkRefusal.historyUnavailable
        }
        return try current.access.whileAuthorized {
            Intent(target: current.entry.item.target, expectedRevision: 0, operationID: current.entry.operationID,
                   messageID: current.source.messageID, planText: message.item.text)
        }
    }

    func outcome(_ id: UUID, target: WorkContext) async throws -> WorkOutcome? {
        let current = try authorized()
        guard current.entry.operationID == id, current.entry.item.target == target else { throw WorkRefusal.forbidden }
        let result = try await verifiedOutcome(current)
        try current.access.whileAuthorized {}
        if let result { await publish(result, for: current.entry) }
        return result
    }

    func submit(_ input: WorkRequest) async throws -> WorkOutcome {
        let current = try authorized()
        guard case let .create(plan, phases, links) = input.command, input.operationID == current.entry.operationID,
              input.target == current.entry.item.target, input.expectedRevision == 0 else { throw WorkRefusal.forbidden }
        let command = WorkCommand.create(plan, phases: phases, links: [.init(.message(current.source), purpose: links.first?.purpose ?? "Source plan")])
        let request = WorkRequest(command, target: input.target, expectedRevision: 0, operationID: input.operationID, reason: input.reason)
        let first = try lock.withLock {
            guard let active = permit, active.access === current.access, !retired else { throw WorkRefusal.forbidden }
            if let original = active.firstRequest {
                guard original == input else { throw WorkRefusal.operationMismatch }
                return false
            }
            permit?.firstRequest = input
            return true
        }
        if !first { return try await outcome(input.operationID, target: input.target) ?? .unknown }
        let result = await domain.submitGuidedCreate(request, source: current.source, fingerprint: current.fingerprint,
                                                    access: current.access)
        // A refusal on a retired access can race a recorded outcome. The closer
        // resolves that path against the durable receipt using the original author.
        if (try? current.access.whileAuthorized { true }) == true {
            await publish(result, for: current.entry)
        }
        return result
    }

    /// A failed journal write must not turn a confirmed domain receipt into a tool
    /// failure. The pending record and the original receipt support later recovery.
    @MainActor private func publish(_ result: WorkOutcome, for entry: GuidanceEntry) {
        guard let current = journal.entries[entry.item.key], current.operationID == entry.operationID,
              current.state == .processing || current.state == .unknown else { return }
        try? journal.record(result, for: entry)
    }

}
