import ACPRuntimeAdapter
import AgentRuntimeCore
import Foundation
import Observation
import OrchestrationCore

@MainActor @Observable final class SemanticGuidance {
    private struct Runtime {
        let channel: SemanticGuidanceChannel
        let server: TaskMCPServer
        var instance: UUID?
        var confirmed = false
        var events = Set<TaskToolEvent>()
    }

    private let journal: GuidanceJournal
    private var live: [UUID: Runtime] = [:]

    init(journal: GuidanceJournal) { self.journal = journal }

    func endpoint(for reference: SessionReference, domain: any GuidedTaskWorkspace) -> ACPWorkToolsEndpoint? {
        let channel = SemanticGuidanceChannel(scope: reference, domain: domain, journal: journal)
        do {
            let sessionID = reference.id
            let server = try TaskMCPServer(domain: domain, access: channel.readAccess, guidance: channel) { [weak self] event in
                guard event == .discovered || event == .skillRead else { return }
                Task { @MainActor in
                    guard self?.live[sessionID]?.channel === channel else { return }
                    self?.live[sessionID]?.events.insert(event)
                }
            }
            live[sessionID] = Runtime(channel: channel, server: server)
            return ACPWorkToolsEndpoint(socketPath: server.socketPath) { [weak self] in
                server.revoke()
                Task { @MainActor in
                    if self?.live[sessionID]?.server === server { self?.live.removeValue(forKey: sessionID) }
                }
            }
        } catch { channel.revoke(); return nil }
    }

    func bind(_ instance: UUID, to sessionID: UUID) { live[sessionID]?.instance = instance }

    func finish(_ reference: SessionReference, instance: UUID, confirmed: Bool) {
        guard let runtime = live[reference.id], runtime.instance == instance else { return }
        guard confirmed, runtime.channel.scope.activeHistorySegment == reference.activeHistorySegment,
              runtime.channel.scope.runtimeID == reference.runtimeID else { revoke(reference.id); return }
        runtime.channel.confirm(instance)
        runtime.server.activate()
        live[reference.id]?.confirmed = true
    }

    func revoke(_ sessionID: UUID) { live.removeValue(forKey: sessionID)?.server.revoke() }

    func revoke(agent: String) {
        for (sessionID, runtime) in live where runtime.channel.scope.runtimeID == agent { revoke(sessionID) }
    }

    func boundary(_ sessionID: UUID, instance: UUID, submission: UUID?, ended: Bool) {
        live[sessionID]?.channel.boundary(instance: instance, submission: submission, ended: ended)
    }

    func canCreate(_ entry: GuidanceEntry, workspace: WorkspaceController) -> Bool {
        let item = entry.item
        guard journal.entries[item.key] == entry, entry.state == .available,
              case let .create(source, _, agent, instance) = item.action, source.segment == item.segment,
              let reference = workspace.selected, reference.activeHistorySegment == source.segment,
              reference.projectID == item.target.projectID, reference.runtimeID == agent, reference.archivedAt == nil,
              reference.remoteHistoryDeleted != true, workspace.state.projects.contains(where: { $0.id == reference.projectID }),
              workspace.availableRuntimes.contains(where: { $0.id == agent }),
              let runtime = live[reference.id], runtime.confirmed, runtime.instance == instance, runtime.server.isActive,
              runtime.events.isSuperset(of: [.discovered, .skillRead]),
              let controller = workspace.execution(for: reference.id), controller.runtimeInstanceID == instance,
              controller.connection == .connected, controller.phase == .idle, controller.queueIsKnown,
              controller.queue.isEmpty, controller.interactions.isEmpty, !workspace.isOperating(on: reference.id),
              !reference.submissions.contains(where: \.needsReview) else { return false }
        return true
    }

    /// A missing or changed previously committed source retires this offer. A failed
    /// storage read leaves the offer recoverable. Re-check identity after the await
    /// because another proposal can refresh this key to a different source message.
    func planText(for entry: GuidanceEntry, reader: any HistoryReader) async throws -> String? {
        guard entry.state == .available, journal.entries[entry.item.key] == entry,
              case let .create(source, hash, agent, _) = entry.item.action else { return nil }
        let message = try await reader.historyMessage(source)
        guard !Task.isCancelled, journal.entries[entry.item.key] == entry else { return nil }
        if let message, message.reference == source, message.item.kind == .assistant, message.runtimeID == agent,
           SemanticGuidanceChannel.digest(message.item.text) == hash { return message.item.text }
        try journal.finish(entry, as: .invalidated)
        return nil
    }

    func create(_ proposed: GuidanceEntry, workspace: WorkspaceController,
                isCurrent: @escaping @MainActor () -> Bool = { true }) async throws {
        guard isCurrent(), canCreate(proposed, workspace: workspace),
              case let .create(source, hash, _, instance) = proposed.item.action,
              let runtime = live[source.segment.sessionID] else { throw WorkRefusal.forbidden }
        let channel = runtime.channel
        guard try await channel.domain.planFingerprint(source, access: channel.readAccess) == hash else {
            try journal.finish(proposed, as: .invalidated)
            throw WorkRefusal.historyUnavailable
        }
        guard isCurrent(), canCreate(proposed, workspace: workspace) else { throw WorkRefusal.forbidden }
        let entry = try journal.begin(proposed.item)
        do { try channel.arm(entry) }
        catch { try journal.finish(entry, as: .failed); throw error }
        // The source may have changed between the preflight and monitor registration.
        do {
            guard try await channel.verifySource(for: entry.operationID) else { throw WorkRefusal.historyUnavailable }
        } catch {
            channel.cancel(entry.operationID)
            throw error
        }
        let timeout = Task { [weak channel] in
            try await Task.sleep(for: .seconds(90))
            channel?.cancel(entry.operationID)
        }
        let prompt = UserPrompt(id: entry.operationID,
                                text: String(localized: "请读取本轮已确认的方案来源，使用任务工具创建对应任务，并报告实际提交结果。"))
        let delivery = await workspace.sendGuidance(source.segment.sessionID, instance: instance, prompt: prompt) {
            isCurrent() && workspace.selected?.activeHistorySegment == source.segment && runtime.server.isActive && channel.holds(entry.operationID)
        }
        switch delivery {
        case .accepted: break
        default:
            timeout.cancel()
            channel.cancel(entry.operationID)
        }
    }
}
