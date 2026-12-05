import ACP
import Foundation
import AgentRuntimeCore
import ProcessSupervision

/// Owns the one reader of a supervised ACP transport. ACPConnection instances are
/// attached endpoints with independent workspaces, turns, brokers, and terminals.
final class ACPSharedHost: @unchecked Sendable {
    let id = UUID()
    let root: ACPConnection
    private let lock = NSRecursiveLock()
    private let openingNew = NSLock()
    private let shutdownLock = NSLock()
    private let admissionLock = NSLock()
    private let onChange: @Sendable (UUID) -> Void
    private var endpoints: [UUID: ACPConnection] = [:]
    private var router = ACPSessionRouter<UUID>()
    private var ended = false
    private var retiring = false
    private var keepsExistingSessions = false
    private var acceptsNewControls = true
    private var unknownCreation: UUID?
    private var pendingCleanup: [UUID: ACPConnection] = [:]
    private var admitsNewWork = true
    private var admitsSessionOpen = true
    private var admittedControls = Set<ObjectIdentifier>()
    private var incompatible = false

    init(configuration: ACPConfiguration, receipts: URL, terminalAuthentication: Bool,
         onChange: @escaping @Sendable (UUID) -> Void) throws {
        self.onChange = onChange
        var config = configuration
        config.handoffCleanup = .init(root: receipts.appendingPathComponent("connections", isDirectory: true), id: id)
        root = try ACPConnection(configuration: config, instanceID: id, sink: RuntimeEventChannel(),
                                 terminalAuthentication: terminalAuthentication, deferDisconnectEvents: true, startPump: false)
    }

    var supportsSharedSessions: Bool { root.initializeResult.agentCapabilities.sessions.contains("close") }
    var isRunning: Bool { lock.withLock { !ended && root.client.isRunning && !root.client.isTransportEnding } }
    var isIncompatible: Bool { lock.withLock { incompatible } }
    var isEmpty: Bool { lock.withLock { endpoints.isEmpty && pendingCleanup.isEmpty } }
    var endpointIDs: Set<UUID> {
        lock.withLock { Set((Array(endpoints.values) + pendingCleanup.values).filter { !$0.isControl }.map(\.instanceID)) }
    }

    func start() {
        Thread.detachNewThread { [self] in pump() }
    }

    func attach(_ endpoint: ACPConnection) throws {
        try lock.withLock {
            guard !retiring, !ended, !incompatible, root.client.isRunning, !root.client.isTransportEnding,
                  !endpoint.isControl || acceptsNewControls else { throw unavailable() }
            if let receipt = endpoint.configuration.handoffCleanup {
                try receipt.recordSharedConnection(id)
            }
            endpoints[endpoint.instanceID] = endpoint
            if endpoint.isControl {
                _ = admissionLock.withLock { admittedControls.insert(ObjectIdentifier(endpoint)) }
            }
        }
    }

    func detach(_ endpoint: ACPConnection) {
        lock.withLock {
            // Responses bypass the inbound queue. Deliver earlier frames before changing the session mapping.
            route(root.client.rpc.drainInbound().messages)
            if endpoint.isControl {
                _ = admissionLock.withLock { admittedControls.remove(ObjectIdentifier(endpoint)) }
            }
            releaseRequestScopedURLs(for: endpoint)
            endpoints.removeValue(forKey: endpoint.instanceID)
            pendingCleanup.removeValue(forKey: endpoint.instanceID)
            for id in router.detach(endpoint.instanceID) {
                root.client.rpc.cancelPendingRequest(id)
            }
        }
        onChange(id)
    }

    func retire(keepExistingSessions: Bool = false) {
        revokeControls(retiringHost: true, keepExistingSessions: keepExistingSessions)
    }

    func revokeControls(retiringHost: Bool = false, keepExistingSessions: Bool = false) {
        let controls = lock.withLock { () -> [ACPConnection] in
            if retiringHost {
                for endpoint in endpoints.values { endpoint.revokeWorkTools() }
                retiring = true
                keepsExistingSessions = keepExistingSessions
            }
            acceptsNewControls = false
            admissionLock.withLock {
                if retiringHost {
                    admitsNewWork = keepExistingSessions
                    admitsSessionOpen = false
                }
                admittedControls.removeAll()
            }
            let controls = endpoints.values.filter(\.isControl)
            for control in controls {
                releaseRequestScopedURLs(for: control)
                endpoints.removeValue(forKey: control.instanceID)
                for id in router.detach(control.instanceID) {
                    root.client.rpc.cancelPendingRequest(id, error: unavailable())
                }
            }
            return controls
        }
        for control in controls { _ = control.sharedConnectionEnded(clean: true, failed: false) }
    }

    func resumeControls() {
        lock.withLock {
            guard !retiring, !ended else { return }
            acceptsNewControls = true
        }
    }

    private func releaseRequestScopedURLs(for endpoint: ACPConnection) {
        if endpoint.isControl { endpoint.broker.releaseURLCompletions() }
        root.client.rpc.detachRequestScopedURLs(owner: endpoint.broker.completionOwner)
    }

    // The transport attempts only the first nonblocking write under this lock.
    func admitRequest(_ write: () throws -> Void) throws {
        try admitLinkedWrite(write, control: nil)
    }

    private func admitLinkedWrite(
        _ write: () throws -> Void, control: ACPConnection?, requiresOpenAdmission: Bool = false
    ) throws {
        try admissionLock.withLock {
            guard admitsNewWork, !requiresOpenAdmission || admitsSessionOpen else { throw retiredFailure() }
            if let control, !admittedControls.contains(ObjectIdentifier(control)) { throw unavailable() }
            try write()
        }
    }

    func open<T>(_ endpoint: ACPConnection, isNew: Bool, _ body: () throws -> T) throws -> T {
        if isNew { openingNew.lock() }
        defer { if isNew { openingNew.unlock() } }
        try lock.withLock {
            guard !retiring, !ended, unknownCreation == nil, !incompatible, endpoints[endpoint.instanceID] === endpoint else {
                throw unavailable()
            }
            if isNew { router.beginNewSession(for: endpoint.instanceID) }
        }
        defer {
            if isNew {
                lock.withLock {
                    router.endNewSession()
                }
            }
        }
        return try body()
    }

    func markUnknownCreation(_ endpoint: ACPConnection) {
        lock.withLock {
            // Only called inside the serialized session/new operation, before binding.
            if !ended { unknownCreation = endpoint.instanceID }
        }
    }

    func hasUnknownCreation(for endpoint: ACPConnection) -> Bool {
        lock.withLock { !ended && unknownCreation == endpoint.instanceID }
    }

    func markIncompatible() {
        lock.withLock { incompatible = true }
        onChange(id)
    }

    func bind(_ endpoint: ACPConnection, sessionID: String, newlyCreated: Bool = false) throws {
        try lock.withLock {
            guard !ended, endpoints[endpoint.instanceID] === endpoint else { throw unavailable() }
            let early: [JSONRPCNotification]
            do {
                guard root.protocolClient.bindRootSession(sessionID) else {
                    throw ACPSessionRouter<UUID>.BindingFailure.sessionAlreadyInUse
                }
                early = try router.bind(endpoint.instanceID, sessionID: sessionID, newlyCreated: newlyCreated)
            } catch {
                if newlyCreated { markIncompatible() }
                throw RuntimeFailure(.protocolError, String(localized: "ACP Agent 返回的会话标识已在此连接上使用。", bundle: #bundle))
            }
            endpoint.handleInboundMessages(early.map(JSONRPCInboundMessage.notification))
        }
    }

    func bindChild(_ id: String, parentID: String, endpoint: ACPConnection) -> Bool {
        lock.withLock { router.bindChild(id, parentID: parentID, owner: endpoint.instanceID) }
    }

    func sendLinkedRequest(from endpoint: ACPConnection, call: ACPCall,
                           writeGate: ACPWriteGate?, responseBoundary: JSONRPCResponseBoundary?,
                           register: ((JSONRPCID) throws -> Void)? = nil) throws -> JSONRPCID {
        let control = endpoint.isControl ? endpoint : nil
        let openingSession = switch call.method {
        case ACPProtocol.Method.sessionNew, ACPProtocol.Method.sessionLoad, ACPProtocol.Method.sessionResume: true
        default: false
        }
        var registered: JSONRPCID?
        do {
            return try root.protocolClient.start(call, writeGate: { write in
                try self.admitLinkedWrite({
                    if let writeGate { try writeGate(write) }
                    else { try write() }
                }, control: control, requiresOpenAdmission: openingSession)
            }, responseBoundary: responseBoundary) { [self] id in
                try lock.withLock {
                    guard !retiring || (keepsExistingSessions && !openingSession && control == nil) else { throw retiredFailure() }
                    guard !ended, endpoints[endpoint.instanceID] === endpoint else { throw unavailable() }
                    router.link(id, owner: endpoint.instanceID)
                    registered = id
                    try register?(id)
                }
            }
        } catch {
            if let registered { finishLinkedRequest(registered) }
            throw error
        }
    }

    func finishLinkedRequest(_ id: JSONRPCID) {
        lock.withLock { router.unlink(id) }
    }

    func authorizeForce(matching runtimeIDs: Set<UUID>) -> Bool {
        lock.withLock {
            guard endpointIDs == runtimeIDs, !ended || !pendingCleanup.isEmpty else { return false }
            for endpoint in endpoints.values { endpoint.revokeWorkTools() }
            retiring = true
            admissionLock.withLock { admitsNewWork = false }
            return true
        }
    }

    func withInboundDispatch<T>(_ body: () throws -> T) rethrows -> T {
        try lock.withLock(body)
    }

    func drainInbound<T>(then finishReplay: () throws -> T) rethrows -> T {
        try withInboundDispatch {
            route(root.client.rpc.drainInbound().messages)
            return try finishReplay()
        }
    }

    func confirmCleanup() throws {
        try ACPStartupCleanupPending(process: root.client).confirm()
    }

    func shutdown(force: Bool) throws {
        retire()
        try shutdownLock.withLock {
            let failed = lock.withLock {
                guard !force, !ended, !root.client.isRunning || root.client.isTransportEnding else { return false }
                return root.client.dispatchFinalInbound(route)
            }
            if force, root.client.isRunning { root.client.crash() }
            do {
                try root.client.close(timeout: force ? 2 : 5)
                try confirmCleanup()
            } catch {
                finish(clean: false, failed: failed)
                throw ACPStartupCleanupPending(process: root.client).failure
            }
            guard finish(clean: true, failed: failed) else {
                throw RuntimeFailure(.supervision, String(localized: "终端进程清理未确认。", bundle: #bundle))
            }
        }
    }

    private func pump() {
        while true {
            root.client.rpc.waitForInboundActivity(timeout: 0.25)
            let observation = lock.withLock { () -> (ended: Bool, failed: Bool)? in
                guard !ended else { return nil }
                let batch = root.client.rpc.drainInbound()
                let stopped = !root.client.isRunning
                if batch.ended || batch.failure != nil || stopped {
                    for endpoint in endpoints.values { endpoint.revokeWorkTools() }
                }
                route(batch.messages)
                if batch.ended || batch.failure != nil { return (true, batch.failure != nil) }
                if stopped {
                    return (true, root.client.dispatchFinalInbound(route))
                }
                for endpoint in endpoints.values { endpoint.expirePendingInteractions() }
                return (false, false)
            }
            guard let observation else { return }
            if observation.ended || observation.failed {
                shutdownLock.withLock {
                    if observation.failed, root.client.isRunning { root.client.crash() }
                    try? root.client.close(timeout: 2)
                    let clean = (try? confirmCleanup()) != nil
                    finish(clean: clean, failed: observation.failed)
                }
                return
            }
        }
    }

    @discardableResult
    private func finish(clean: Bool, failed: Bool) -> Bool {
        let attached = lock.withLock { () -> [ACPConnection]? in
            if ended, pendingCleanup.isEmpty { return nil }
            if !ended {
                ended = true
                admissionLock.withLock {
                    admitsNewWork = false
                    admittedControls.removeAll()
                }
                pendingCleanup = endpoints
                endpoints.removeAll()
                router = ACPSessionRouter()
            }
            return Array(pendingCleanup.values)
        }
        guard let attached else { return true }
        for endpoint in attached where endpoint.sharedConnectionEnded(clean: clean, failed: failed) {
            lock.withLock { _ = pendingCleanup.removeValue(forKey: endpoint.instanceID) }
        }
        onChange(id)
        return lock.withLock { pendingCleanup.isEmpty }
    }

    private func route(_ messages: [JSONRPCInboundMessage]) {
        for message in messages {
            if case .request(let request) = message, request.managed?.isCancelled == true { continue }
            if case .notification(let notification) = message, notification.method == ACPProtocol.Method.cancelRequest { continue }
            if case .notification(let notification) = message, notification.method == ACPProtocol.Method.elicitationComplete {
                let owner = notification.requestScopedElicitationOwner
                if let owner, !endpoints.values.contains(where: { $0.broker.completionOwner == owner }) { continue }
                root.elicitationCompletions.complete(notification, broker: owner)
                continue
            }
            if case .request(let request) = message, request.clientMethod == .elicit,
               (try? root.protocolClient.rejectInvalidElicitation(request)) != false { continue }
            if case .request(let request) = message, request.clientMethod == nil {
                try? root.protocolClient.rejectUnhandled(request)
                continue
            }
            let destination = router.route(message) { id in
                endpoints.values.first { $0.ownsPromptRequest(id) }?.instanceID
            }
            switch destination {
            case .owner(let id):
                guard let endpoint = endpoints[id] else { continue }
                if case .request(let request) = message, request.clientMethod == .elicit {
                    request.managed?.associateRequestScopedURL(with: endpoint.broker.completionOwner)
                }
                endpoint.handleInboundMessages([message])
            case .broadcast:
                for endpoint in endpoints.values { endpoint.handleInboundMessages([message]) }
            case .unknownRequest:
                if case .request(let request) = message {
                    try? root.protocolClient.respond(to: request, errorCode: ACPProtocol.ErrorCode.resourceNotFound,
                                                     message: "Unknown session or request")
                }
            case .ignore:
                break
            }
        }
    }

    private func unavailable() -> RuntimeFailure {
        .init(.connection, String(localized: "共享 ACP 连接暂时无法打开新会话。", bundle: #bundle))
    }

    private func retiredFailure() -> RuntimeFailure {
        .init(.setup, String(localized: "ACP 智能体配置已经更改，请重试。", bundle: #bundle))
    }
}
