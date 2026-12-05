import ACPRuntimeAdapter
import Foundation
import Observation
import OrchestrationCore

/// The window issues consent for one local segment. Only the work runtime factory consumes it.
@MainActor @Observable final class TaskToolGrants {
    struct Grant {
        let id = UUID()
        let segment: HistorySegment
        let agent: String
        let target: WorkContext
        var instance: UUID?
        var server: TaskMCPServer?
        var openConfirmed = false
        var events: Set<TaskToolEvent> = []
        var unavailable = false
    }

    private(set) var grants: [UUID: Grant] = [:]

    func confirmedContext(for reference: SessionReference, instance: UUID?) -> WorkContext? {
        guard let instance, let grant = grants[reference.id], grant.instance == instance,
              grant.openConfirmed, !grant.unavailable, grant.server?.isActive == true, reference.archivedAt == nil,
              grant.segment == reference.activeHistorySegment, grant.target.projectID == reference.projectID,
              grant.agent == reference.runtimeID else { return nil }
        return grant.target
    }

    func authorize(_ target: WorkContext, for reference: SessionReference) {
        guard reference.projectID == target.projectID, reference.archivedAt == nil else { return }
        revoke(reference.id)
        grants[reference.id] = Grant(segment: HistorySegment(sessionID: reference.id, segmentID: reference.segmentID),
                                     agent: reference.runtimeID, target: target)
    }

    func revoke(_ sessionID: UUID) {
        grants.removeValue(forKey: sessionID)?.server?.revoke()
    }

    func revoke(agent: String) {
        for (sessionID, grant) in grants where grant.agent == agent { revoke(sessionID) }
    }

    func endpoint(for reference: SessionReference, domain: any TaskWorkspace, directory: String? = nil) -> ACPWorkToolsEndpoint? {
        let sessionID = reference.id
        guard var grant = grants[sessionID], grant.server == nil, !grant.unavailable else { return nil }
        guard reference.segmentID == grant.segment.segmentID, reference.projectID == grant.target.projectID,
              reference.archivedAt == nil, reference.runtimeID == grant.agent else { revoke(sessionID); return nil }
        let id = grant.id
        let access = WorkAccess(agent: grant.agent, segment: grant.segment, childID: nil, boundTo: grant.target)
        do {
            let server = try TaskMCPServer(domain: domain, access: access, workingDirectory: directory) { [weak self] event in
                Task { @MainActor in
                    guard self?.grants[sessionID]?.id == id else { return }
                    self?.grants[sessionID]?.events.insert(event)
                }
            }
            grant.server = server
            grants[sessionID] = grant
            return ACPWorkToolsEndpoint(socketPath: server.socketPath) { [weak self] in
                server.revoke()
                Task { @MainActor in
                    guard self?.grants[sessionID]?.id == id else { return }
                    self?.grants[sessionID]?.server = nil
                    self?.grants[sessionID]?.unavailable = true
                }
            }
        } catch {
            access.revoke()
            grant.unavailable = true
            grants[sessionID] = grant
            return nil
        }
    }

    func bind(_ instance: UUID, to sessionID: UUID) {
        guard grants[sessionID]?.server != nil else { return }
        grants[sessionID]?.instance = instance
    }

    func finish(_ reference: SessionReference, instance: UUID, confirmed: Bool) {
        guard let grant = grants[reference.id], grant.instance == instance, let server = grant.server else { return }
        guard confirmed, !grant.unavailable, grant.segment.segmentID == reference.segmentID else {
            server.revoke()
            grants[reference.id]?.server = nil
            grants[reference.id]?.unavailable = true
            return
        }
        server.activate()
        grants[reference.id]?.openConfirmed = true
    }
}
