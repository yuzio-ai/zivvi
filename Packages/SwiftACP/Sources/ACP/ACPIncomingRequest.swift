import Foundation

/// One Agent-initiated request instance on a connection with managed requests enabled.
public final class ACPIncomingRequest: @unchecked Sendable {
    private let rawRequest: JSONRPCRequest
    let isTurnInteraction: Bool
    private weak var rpc: JSONRPCConnection?
    private let lock = NSLock()
    private var state = State.pending
    private var cancellationHandlers: [@Sendable () -> Void] = []

    fileprivate enum State {
        case pending, committed, answered, cancelled
    }

    init(request: JSONRPCRequest, rpc: JSONRPCConnection, isTurnInteraction: Bool) {
        rawRequest = request
        self.rpc = rpc
        self.isTurnInteraction = isTurnInteraction
    }

    public var request: JSONRPCRequest {
        var request = rawRequest
        request.managed = self
        return request
    }

    public var isCancelled: Bool { lock.withLock { state == .cancelled } }

    /// Associates this request's URL reservation with a host endpoint.
    /// Shared hosts call this during ordered dispatch, before handling the request.
    /// Session-scoped elicitations retain their session lifetime.
    public func associateRequestScopedURL(with owner: UUID) {
        rpc?.elicitationTimeline.associate(rawRequest, withRequestOwner: owner)
    }

    fileprivate var canRespond: Bool { lock.withLock { state == .pending || state == .committed } }

    /// Installs a cancellation callback. If already cancelled, invokes it immediately.
    public func onCancellation(_ handler: @escaping @Sendable () -> Void) {
        let cancelled = lock.withLock {
            switch state {
            case .cancelled: return true
            case .pending: cancellationHandlers.append(handler)
            case .committed, .answered: break
            }
            return false
        }
        if cancelled { handler() }
    }

    /// Claims the operation immediately before its irreversible step.
    /// A successful claim still requires an explicit response with the real outcome.
    public func claimExecution() throws {
        guard request.clientMethod != .requestPermission else {
            throw ACPClientError.invalidParameters("Permission requests have no local execution to commit")
        }
        guard let rpc, rpc.incomingRequests.claimExecution(self) else { throw CancellationError() }
    }

    /// Cancels pending work on the client side and answers the original request.
    public func cancel() {
        rpc?.cancelIncoming(self)
    }

    public func respond(result: Any) throws {
        guard let rpc else { throw CancellationError() }
        try rpc.respond(to: self, result: result)
    }

    public func respond(errorCode: Int, message: String, data: Any? = nil) throws {
        guard let rpc else { throw CancellationError() }
        try rpc.respond(to: self, errorCode: errorCode, message: message, data: data)
    }

    fileprivate func commit() -> Bool {
        lock.withLock {
            guard state == .pending else { return false }
            state = .committed
            cancellationHandlers.removeAll()
            return true
        }
    }

    fileprivate func complete() {
        lock.withLock {
            state = .answered
            cancellationHandlers.removeAll()
        }
    }

    fileprivate func cancel(disconnecting: Bool) -> [@Sendable () -> Void]? {
        lock.withLock {
            guard state == .pending || (disconnecting && state == .committed) else { return nil }
            state = .cancelled
            defer { cancellationHandlers.removeAll() }
            return cancellationHandlers
        }
    }
}

final class ACPIncomingRequests: @unchecked Sendable {
    struct Cancellation: Sendable {
        let request: ACPIncomingRequest
        let callbacks: [@Sendable () -> Void]
    }

    struct DetachedSession {
        var sessions: Set<Data> = []
        var prompts: [JSONRPCID] = []
        var cancelled: [Cancellation] = []
    }

    private let lock = NSLock()
    private var enabled = false
    private var ended = false
    private var pending: [JSONRPCID: ACPIncomingRequest] = [:]
    private var prompts: [Data: JSONRPCID] = [:]
    private var sessionsByPrompt: [JSONRPCID: Data] = [:]
    private var sessionsByClose: [JSONRPCID: Data] = [:]
    private var recoveries: [JSONRPCID: (root: Data, historical: Bool)] = [:]
    struct ChildScope: Sendable {
        let parent: Data
        let root: Data
    }

    private struct ChildActivity {
        let scope: ChildScope
        var isIdle: Bool
        var cancelled = false
        var stateOrder: Int
    }

    private var children: [Data: ChildActivity] = [:]
    private var stopping = Set<Data>()
    private let maximumPending = 128
    private let maximumTrackedPrompts = 64

    var isEnabled: Bool { lock.withLock { enabled } }

    func enable() { lock.withLock { enabled = true } }

    func hasPending(_ id: JSONRPCID) -> Bool { lock.withLock { pending[id] != nil } }

    func writeUnmanagedResponse(_ write: () throws -> Bool) throws -> Bool {
        try lock.withLock {
            guard !enabled else { throw ACPClientError.managedResponseRequired }
            return try write()
        }
    }

    func register(_ request: JSONRPCRequest, rpc: JSONRPCConnection, isTurnInteraction: Bool)
        throws -> (ACPIncomingRequest?, Cancellation?)
    {
        try lock.withLock {
            guard enabled, !ended else { return (nil, nil) }
            // A duplicate in-flight ID cannot be answered independently.
            guard pending[request.id] == nil else {
                throw JSONRPCConnectionError.failure("Duplicate inbound request ID")
            }
            guard pending.count < maximumPending else {
                throw JSONRPCConnectionError.failure("Too many pending inbound requests")
            }
            let handle = ACPIncomingRequest(request: request, rpc: rpc, isTurnInteraction: isTurnInteraction)
            pending[request.id] = handle
            let stoppingSession =
                isTurnInteraction
                && (request.sessionID.map { stopping.contains(Data($0.utf8)) } ?? false)
            return (handle, stoppingSession ? cancelLocked(handle) : nil)
        }
    }

    func claimExecution(_ handle: ACPIncomingRequest) -> Bool {
        lock.withLock {
            pending[handle.request.id] === handle && handle.commit()
        }
    }

    func writeResponse(_ handle: ACPIncomingRequest, cancelled: Bool, write: () throws -> Bool) throws -> Bool {
        try lock.withLock {
            let id = handle.request.id
            guard pending[id] === handle, cancelled ? handle.isCancelled : handle.canRespond else {
                throw CancellationError()
            }
            guard try write() else { return false }
            if !cancelled { handle.complete() }
            pending.removeValue(forKey: id)
            return true
        }
    }

    func cancelRequest(_ id: JSONRPCID) -> Cancellation? {
        lock.withLock { pending[id].flatMap(cancelLocked) }
    }

    func cancelRequest(_ handle: ACPIncomingRequest) -> Cancellation? {
        lock.withLock {
            guard pending[handle.request.id] === handle else { return nil }
            return cancelLocked(handle)
        }
    }

    private func cancelLocked(_ handle: ACPIncomingRequest) -> Cancellation? {
        guard let callbacks = handle.cancel(disconnecting: false) else { return nil }
        return .init(request: handle, callbacks: callbacks)
    }

    func startPrompt(sessionID: String, id: JSONRPCID, write: () throws -> Bool) throws -> Bool {
        try lock.withLock {
            guard !ended else { throw CancellationError() }
            let key = Data(sessionID.utf8)
            guard prompts.count < maximumTrackedPrompts else {
                throw JSONRPCConnectionError.failure("Too many unconfirmed prompt turns")
            }
            guard prompts[key] == nil else {
                throw ACPClientError.invalidParameters("sessionId: prompt already pending")
            }
            guard try write() else { return false }
            stopping.remove(key)
            prompts[key] = id
            sessionsByPrompt[id] = key
            return true
        }
    }

    func startClose(sessionID: String, id: JSONRPCID, write: () throws -> Bool) throws -> Bool {
        try lock.withLock {
            guard !ended else { throw CancellationError() }
            let key = Data(sessionID.utf8)
            guard sessionsByClose.count < maximumTrackedPrompts else {
                throw JSONRPCConnectionError.failure("Too many unconfirmed session closures")
            }
            guard !recoveries.values.contains(where: { $0.root == key }) else {
                throw ACPClientError.invalidParameters("sessionId: recovery already pending")
            }
            guard try write() else { return false }
            sessionsByClose[id] = key
            return true
        }
    }

    func startRecovery(sessionID: String, id: JSONRPCID, historical: Bool, write: () throws -> Bool) throws -> Bool {
        try lock.withLock {
            guard !ended else { throw CancellationError() }
            let root = Data(sessionID.utf8)
            guard recoveries.count < maximumTrackedPrompts else {
                throw JSONRPCConnectionError.failure("Too many unconfirmed session recoveries")
            }
            guard !sessionsByClose.values.contains(root) else {
                throw ACPClientError.invalidParameters("sessionId: close is awaiting a response")
            }
            guard !recoveries.values.contains(where: { $0.root == root }) else {
                throw ACPClientError.invalidParameters("sessionId: recovery already pending")
            }
            guard try write() else { return false }
            discardChildActivity(root)
            recoveries[id] = (root, historical)
            return true
        }
    }

    private func discardChildActivity(_ root: Data) {
        let keys = children.filter { $0.value.scope.root == root }.keys
        stopping.subtract(keys)
        children = children.filter { $0.value.scope.root != root }
    }

    func abandonUnwrittenOperation(_ id: JSONRPCID) {
        lock.withLock {
            finishPromptLocked(id)
            sessionsByClose.removeValue(forKey: id)
            if let recovery = recoveries.removeValue(forKey: id) { discardChildActivity(recovery.root) }
        }
    }

    func observeResponse(_ response: JSONRPCResponse, retire: (Set<Data>) -> Void) -> DetachedSession {
        lock.withLock {
            finishPromptLocked(response.id)
            if let recovery = recoveries.removeValue(forKey: response.id), response.resultRecord == nil {
                discardChildActivity(recovery.root)
            }
            guard let key = sessionsByClose.removeValue(forKey: response.id),
                (try? ACPSessionMutationReceipt.decode(response)) != nil
            else { return .init() }
            let detached = detachSessionLocked(key)
            // Restore admission takes this same lock before changing the RPC session state.
            retire(detached.sessions)
            return detached
        }
    }

    private func finishPromptLocked(_ id: JSONRPCID) {
        guard let key = sessionsByPrompt.removeValue(forKey: id) else { return }
        prompts.removeValue(forKey: key)
        stopping.remove(key)
    }

    func registerChild(
        sessionID: String, scope: ChildScope, isIdle: Bool?, cancelled: Bool, receiveOrder: Int
    ) -> [Cancellation] {
        lock.withLock {
            guard enabled, !ended else { return [] }
            let key = Data(sessionID.utf8)
            if children[key] == nil {
                children[key] = .init(scope: scope, isIdle: false, stateOrder: 0)
            }
            guard let isIdle else { return [] }
            return observeChildStateLocked(
                key, parent: scope.parent, isIdle: isIdle, cancelled: cancelled, order: receiveOrder)
        }
    }

    func detachSession(_ sessionID: String, retire: (Set<Data>) -> Void) -> DetachedSession {
        lock.withLock {
            let detached = detachSessionLocked(Data(sessionID.utf8))
            retire(detached.sessions)
            return detached
        }
    }

    private func detachSessionLocked(_ root: Data) -> DetachedSession {
        let keys = Set(children.filter { $0.value.scope.root == root }.keys).union([root])
        children = children.filter { !keys.contains($0.key) }
        stopping.subtract(keys)
        recoveries = recoveries.filter { !keys.contains($0.value.root) }
        let abandoned = keys.compactMap { key -> JSONRPCID? in
            guard let id = prompts.removeValue(forKey: key) else { return nil }
            sessionsByPrompt.removeValue(forKey: id)
            return id
        }
        let requests = pending.values.filter {
            $0.request.sessionID.map { keys.contains(Data($0.utf8)) } ?? false
        }.sorted { $0.request.receiveOrder < $1.request.receiveOrder }
        return .init(sessions: keys, prompts: abandoned, cancelled: requests.compactMap(cancelLocked))
    }

    func observeChildState(
        sessionID: String, parentID: String, isIdle: Bool, cancelled: Bool, receiveOrder: Int
    ) -> [Cancellation] {
        lock.withLock {
            observeChildStateLocked(
                Data(sessionID.utf8), parent: Data(parentID.utf8), isIdle: isIdle, cancelled: cancelled,
                order: receiveOrder)
        }
    }

    private func observeChildStateLocked(
        _ key: Data, parent: Data, isIdle: Bool, cancelled: Bool, order: Int
    ) -> [Cancellation] {
        guard let child = children[key], child.scope.parent == parent, order >= child.stateOrder,
            !recoveries.values.contains(where: { $0.root == child.scope.root && $0.historical })
        else { return [] }
        children[key]?.isIdle = isIdle
        children[key]?.cancelled = cancelled
        if isIdle { stopping.remove(key) }
        children[key]?.stateOrder = order
        let newCancellation = order > child.stateOrder || !child.cancelled
        return cancelled && newCancellation ? settleTurnInteractions(key, beforeOrder: order > 0 ? order : nil) : []
    }

    func cancelSession(
        _ sessionID: String, write: () throws -> Bool
    ) throws -> [Cancellation] {
        try lock.withLock {
            guard !ended else { throw CancellationError() }
            let key = Data(sessionID.utf8)
            guard try write() else { return [] }
            if prompts[key] != nil || children[key]?.isIdle == false { stopping.insert(key) }
            return settleTurnInteractions(key)
        }
    }

    private func settleTurnInteractions(_ key: Data, beforeOrder: Int? = nil) -> [Cancellation] {
        pending.values.filter { handle in
            handle.isTurnInteraction && handle.request.sessionID.map { Data($0.utf8) == key } == true
                && (beforeOrder.map { handle.request.receiveOrder < $0 } ?? true)
        }.sorted { $0.request.receiveOrder < $1.request.receiveOrder }.compactMap(cancelLocked)
    }

    func disconnect() -> [Cancellation] {
        lock.withLock {
            ended = true
            let cancelled = pending.values.compactMap { handle in
                handle.cancel(disconnecting: true).map { Cancellation(request: handle, callbacks: $0) }
            }
            pending.removeAll()
            prompts.removeAll()
            sessionsByPrompt.removeAll()
            sessionsByClose.removeAll()
            recoveries.removeAll()
            children.removeAll()
            stopping.removeAll()
            return cancelled
        }
    }
}
