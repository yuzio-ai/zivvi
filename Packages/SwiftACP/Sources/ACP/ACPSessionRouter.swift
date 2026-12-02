import Foundation

/// Routes messages for one ACP connection. The owner serializes access with
/// event dispatch and session lifecycle changes.
public struct ACPSessionRouter<Owner: Hashable> {
    public enum BindingFailure: Error {
        case sessionAlreadyInUse
    }

    public enum Destination {
        case owner(Owner)
        case broadcast
        case unknownRequest(JSONRPCID)
        case ignore
    }

    private var sessions: [Data: Owner] = [:]
    private var knownSessionIDs: Set<Data> = []
    private var knownRootIDs: Set<Data> = []
    private var childParents: [Data: Data] = [:]
    private var requests: [JSONRPCID: Owner] = [:]
    private var openingNewSession: Owner?
    private var earlyUpdates: [(Data, JSONRPCNotification)] = []
    private var earlyBytes = 0

    public init() {}

    public mutating func beginNewSession(for owner: Owner) {
        endNewSession()
        openingNewSession = owner
    }

    public func isOpeningNewSession(for owner: Owner) -> Bool { openingNewSession == owner }

    public mutating func endNewSession() {
        openingNewSession = nil
        earlyUpdates.removeAll(keepingCapacity: true)
        earlyBytes = 0
    }

    public mutating func bind(
        _ owner: Owner, sessionID: String,
        newlyCreated: Bool = false
    ) throws -> [JSONRPCNotification] {
        let key = Data(sessionID.utf8)
        if childParents[key] != nil || (newlyCreated && knownSessionIDs.contains(key))
            || (sessions[key].map { $0 != owner } == true)
        {
            throw BindingFailure.sessionAlreadyInUse
        }
        sessions[key] = owner
        knownSessionIDs.insert(key)
        knownRootIDs.insert(key)
        guard openingNewSession == owner else { return [] }
        var scope: Set<Data> = [key]
        let buffered = earlyUpdates.compactMap { target, notice -> JSONRPCNotification? in
            guard scope.contains(target) else { return nil }
            if let raw = notice.params["update"] as? JSONRecord,
                raw["sessionUpdate"] as? String == "subagent_update",
                let child = ACPSubagentUpdate(raw)
            {
                let childKey = Data(child.id.utf8)
                if !knownSessionIDs.contains(childKey) { scope.insert(childKey) }
            }
            return notice
        }
        endNewSession()
        return buffered
    }

    @discardableResult
    public mutating func bindChild(_ sessionID: String, parentID: String, owner: Owner) -> Bool {
        let parent = Data(parentID.utf8)
        let child = Data(sessionID.utf8)
        guard parent != child, !knownRootIDs.contains(child), sessions[parent] == owner,
            childParents[child].map({ $0 == parent }) ?? true, sessions[child].map({ $0 == owner }) ?? true
        else { return false }
        sessions[child] = owner
        childParents[child] = parent
        knownSessionIDs.insert(child)
        return true
    }

    public mutating func link(_ id: JSONRPCID, owner: Owner) {
        requests[id] = owner
    }

    public mutating func unlink(_ id: JSONRPCID) {
        requests.removeValue(forKey: id)
    }

    public mutating func detach(_ owner: Owner) -> [JSONRPCID] {
        if openingNewSession == owner { endNewSession() }
        sessions = sessions.filter { $0.value != owner }
        let detached = requests.compactMap { $0.value == owner ? $0.key : nil }
        for id in detached { requests.removeValue(forKey: id) }
        return detached
    }

    public mutating func route(
        _ message: JSONRPCInboundMessage,
        promptOwner: (JSONRPCID) -> Owner? = { _ in nil }
    ) -> Destination {
        switch message {
        case .notification(let notification):
            if let id = notification.params["sessionId"] as? String {
                let key = Data(id.utf8)
                if let owner = sessions[key] { return .owner(owner) }
                if openingNewSession != nil, notification.method == ACPProtocol.Method.sessionUpdate,
                    earlyUpdates.count < 64,
                    let bytes = try? JSONSerialization.data(withJSONObject: notification.params).count,
                    earlyBytes + bytes <= 256 * 1024
                {
                    earlyBytes += bytes
                    earlyUpdates.append((key, notification))
                }
            } else if notification.method == ACPProtocol.Method.cancelRequest
                || notification.method == ACPProtocol.Method.elicitationComplete
            {
                return .broadcast
            }
            return .ignore
        case .request(let request):
            if let id = request.sessionID {
                if let owner = sessions[Data(id.utf8)] { return .owner(owner) }
            } else if let id = request.parentRequestID,
                let owner = requests[id] ?? promptOwner(id)
            {
                return .owner(owner)
            }
            return .unknownRequest(request.id)
        }
    }
}
