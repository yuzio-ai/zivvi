import Foundation

/// An ACP call and its wire parameters. The raw initializer supports extensions.
public struct ACPCall {
    public let method: String
    public let params: JSONRecord?
    public let positionalParams: [Any]?

    public init(method: String, params: JSONRecord? = nil) {
        self.method = method
        self.params = params
        positionalParams = nil
    }

    /// Creates an extension call with a positional parameter array.
    public init(method: String, positionalParams: [Any]) {
        self.method = method
        params = nil
        self.positionalParams = positionalParams
    }

    fileprivate var wireParams: Any? {
        if let positionalParams { return positionalParams }
        return params
    }

    /// Wire form for hosts that drive their own initialization state machine.
    public static func initialize(
        info: ACPImplementationInfo, capabilities: JSONRecord = [:], metadata: ACPWireObject? = nil
    ) -> Self {
        var clientInfo: JSONRecord = ["name": info.name]
        clientInfo["version"] = info.version
        clientInfo["title"] = info.title
        clientInfo["_meta"] = info.metadata?.record
        var params: JSONRecord = [
            "protocolVersion": ACPProtocol.supportedVersion,
            "clientInfo": clientInfo,
            "clientCapabilities": capabilities,
        ]
        params["_meta"] = metadata?.record
        return .init(method: ACPProtocol.Method.initialize, params: params)
    }

    public static func newSession(
        cwd: String, mcpServers: [JSONRecord] = [], metadata: JSONRecord? = nil,
        options: ACPSessionSetupOptions = .init()
    ) -> Self {
        sessionSetup(
            ACPProtocol.Method.sessionNew, id: nil, cwd: cwd, mcpServers: mcpServers,
            metadata: metadata, options: options)
    }

    public static func loadSession(
        id: String, cwd: String, mcpServers: [JSONRecord] = [], options: ACPSessionSetupOptions = .init()
    ) -> Self {
        sessionSetup(ACPProtocol.Method.sessionLoad, id: id, cwd: cwd, mcpServers: mcpServers, options: options)
    }

    public static func resumeSession(
        id: String, cwd: String, mcpServers: [JSONRecord] = [], options: ACPSessionSetupOptions = .init()
    ) -> Self {
        sessionSetup(ACPProtocol.Method.sessionResume, id: id, cwd: cwd, mcpServers: mcpServers, options: options)
    }

    public static func newSession(
        cwd: String, mcpServerConfigurations: [ACPMCPServer], metadata: JSONRecord? = nil,
        options: ACPSessionSetupOptions = .init()
    ) -> Self {
        newSession(cwd: cwd, mcpServers: mcpServerConfigurations.map(\.record), metadata: metadata, options: options)
    }

    public static func loadSession(
        id: String, cwd: String, mcpServerConfigurations: [ACPMCPServer], options: ACPSessionSetupOptions = .init()
    ) -> Self {
        loadSession(id: id, cwd: cwd, mcpServers: mcpServerConfigurations.map(\.record), options: options)
    }

    public static func resumeSession(
        id: String, cwd: String, mcpServerConfigurations: [ACPMCPServer], options: ACPSessionSetupOptions = .init()
    ) -> Self {
        resumeSession(id: id, cwd: cwd, mcpServers: mcpServerConfigurations.map(\.record), options: options)
    }

    private static func sessionSetup(
        _ method: String, id: String?, cwd: String, mcpServers: [JSONRecord],
        metadata: JSONRecord? = nil, options: ACPSessionSetupOptions
    ) -> Self {
        var params: JSONRecord = ["cwd": cwd, "mcpServers": mcpServers]
        params["sessionId"] = id
        params["_meta"] = metadata
        params["additionalDirectories"] = options.additionalDirectories
        params["systemPrompt"] = options.systemPrompt?.record
        return .init(method: method, params: params)
    }

    public static func listSessions(cwd: String? = nil, cursor: String? = nil) -> Self {
        var params: JSONRecord = [:]
        params["cwd"] = cwd
        params["cursor"] = cursor
        return .init(method: ACPProtocol.Method.sessionList, params: params)
    }

    public static func deleteSession(id: String) -> Self {
        .init(method: ACPProtocol.Method.sessionDelete, params: ["sessionId": id])
    }

    public static func closeSession(id: String) -> Self {
        .init(method: ACPProtocol.Method.sessionClose, params: ["sessionId": id])
    }

    public static func authenticate(methodID: String) -> Self {
        .init(method: ACPProtocol.Method.authenticate, params: ["methodId": methodID])
    }

    public static var logout: Self { .init(method: ACPProtocol.Method.logout) }

    public static func prompt(sessionID: String, content: [JSONRecord]) -> Self {
        .init(method: ACPProtocol.Method.sessionPrompt, params: ["sessionId": sessionID, "prompt": content])
    }

    public static func prompt(sessionID: String, contentBlocks: [ACPContentBlock]) -> Self {
        prompt(sessionID: sessionID, content: contentBlocks.map(\.record))
    }

    public static func setMode(sessionID: String, modeID: String) -> Self {
        .init(method: ACPProtocol.Method.sessionSetMode, params: ["sessionId": sessionID, "modeId": modeID])
    }

    public static func setConfigOption(sessionID: String, configID: String, value: String) -> Self {
        .init(
            method: ACPProtocol.Method.sessionSetConfigOption,
            params: ["sessionId": sessionID, "configId": configID, "value": value])
    }
    public static func setConfigOption(sessionID: String, configID: String, value: Bool) -> Self {
        .init(
            method: ACPProtocol.Method.sessionSetConfigOption,
            params: ["sessionId": sessionID, "configId": configID, "type": "boolean", "value": value])
    }
}

public enum ACPClientError: Error, Equatable {
    case initializeAlreadyAttempted
    case invalidClientInfo
    case invalidAuthenticationMethod
    case initializationRequired
    case invalidInitializeResult
    case invalidSessionCreationResult
    case reusedSessionID
    case invalidPromptResult
    case invalidSessionListResult
    case invalidSessionMutationResult
    case managedResponseRequired
    case unsupportedVersion(Int)
    case capabilityUnavailable(String)
    case invalidParameters(String)
    case restrictedChildSession(String)
}

/// An accepted write whose prompt result has yet to be claimed.
public struct ACPPromptTurn: Sendable {
    public let requestID: JSONRPCID
    fileprivate let rpc: JSONRPCConnection

    public func result(timeout: Double? = nil) async throws -> ACPPromptResponse {
        let response = try await rpc.awaitResponse(id: requestID, timeout: timeout)
        if let failure = response.error { throw failure }
        guard let record = response.resultRecord, let result = ACPPromptResponse.parse(record) else {
            throw ACPClientError.invalidPromptResult
        }
        return result
    }
}

/// One ACP v1 client per transport. Session membership and incoming requests
/// can be dispatched with ACPSessionRouter under the host's session lifecycle.
public final class ACPClient: @unchecked Sendable {
    public let rpc: JSONRPCConnection
    private let lock = NSLock()
    private var didStartInitialization = false
    private var negotiated: ACPInitializeResult?
    private var subagentsEnabled = false
    private var subagents = ACPSubagentRegistry()
    private final class LifecycleRequest: @unchecked Sendable {
        let method: String
        let sessionID: String?
        let manuallyProjected: Bool
        var replayedChildren = Set<Data>()
        var id: JSONRPCID?
        var startOrder: Int?
        var failure: ACPClientError?

        init(method: String, sessionID: String?, manuallyProjected: Bool = false) {
            self.method = method
            self.sessionID = sessionID
            self.manuallyProjected = manuallyProjected
        }
    }

    private struct EarlyAnnouncement {
        let parent: String
        let update: ACPSubagentUpdate
        let order: Int
        let bytes: Int
    }

    private var automaticRequests: [JSONRPCID: LifecycleRequest] = [:]
    private var automaticRoots: Set<Data> = []
    private var recoveryStartOrders: [Data: Int] = [:]
    private var earlyAnnouncements: [EarlyAnnouncement] = []
    private var earlyAnnouncementBytes = 0

    public init(transport: any ACPTransport, managesIncomingRequests: Bool = false) {
        rpc = JSONRPCConnection(transport: transport)
        rpc.elicitationTimeline.configure([])
        if managesIncomingRequests { rpc.incomingRequests.enable() }
    }

    /// Composes an ACP client with a connection the host already owns.
    public init(rpc: JSONRPCConnection, managesIncomingRequests: Bool = false) {
        self.rpc = rpc
        rpc.elicitationTimeline.configure([])
        if managesIncomingRequests { rpc.incomingRequests.enable() }
    }

    public var initialization: ACPInitializeResult? { lock.withLock { negotiated } }

    public func initialize(
        info: ACPImplementationInfo, capabilities: sending JSONRecord = [:], metadata: ACPWireObject? = nil,
        timeout: Double = 15
    ) async throws -> ACPInitializeResult {
        try Task.checkCancellation()
        let call = try prepareInitialization(info: info, capabilities: capabilities, metadata: metadata)
        let id = try await rpc.sendAsyncRequest(method: call.method, params: call.params)
        let response = try await rpc.awaitResponse(id: id, timeout: timeout)
        if let failure = response.error { throw failure }
        guard let result = recordInitialization(response) else { throw ACPClientError.invalidInitializeResult }
        guard result.protocolVersion == ACPProtocol.supportedVersion else {
            close()
            throw ACPClientError.unsupportedVersion(result.protocolVersion)
        }
        return result
    }

    /// Host bridge for startup paths which already run on a dedicated thread.
    /// It returns the raw response for host-specific diagnostics.
    /// The transport applies the optional gate before writing the first byte.
    public func initializeResponse(
        info: ACPImplementationInfo, capabilities: JSONRecord, metadata: ACPWireObject? = nil,
        timeout: Double = 15, writeGate: ACPWriteGate? = nil
    ) throws -> JSONRPCResponse {
        let call = try prepareInitialization(info: info, capabilities: capabilities, metadata: metadata)
        let id = try rpc.sendRequest(method: call.method, params: call.params, writeGate: writeGate)
        let response = try rpc.waitResponse(id: id, timeout: timeout)
        if let result = recordInitialization(response), result.protocolVersion != ACPProtocol.supportedVersion {
            close()
        }
        return response
    }

    private func prepareInitialization(
        info: ACPImplementationInfo, capabilities: JSONRecord, metadata: ACPWireObject?
    ) throws -> ACPCall {
        try lock.withLock {
            guard !didStartInitialization else { throw ACPClientError.initializeAlreadyAttempted }
            guard !info.name.isEmpty, let version = info.version, !version.isEmpty else {
                throw ACPClientError.invalidClientInfo
            }
            didStartInitialization = true
            rpc.enableSessionControls()
            subagentsEnabled = capabilities["subagents"] is JSONRecord
            let elicitation = capabilities["elicitation"] as? JSONRecord ?? [:]
            rpc.elicitationTimeline.configure(Set(["form", "url"].filter { elicitation[$0] is JSONRecord }))
        }
        if capabilities["subagents"] is JSONRecord {
            rpc.setWireObserver { [weak self] frame, order, createdSession in
                try self?.observeLifecycleFrame(frame, order: order, createdSession: createdSession) ?? .unprocessed
            }
        }
        return .initialize(info: info, capabilities: capabilities, metadata: metadata)
    }

    private func recordInitialization(_ response: JSONRPCResponse) -> ACPInitializeResult? {
        guard let record = response.resultRecord, let result = ACPInitializeResult.parse(record) else { return nil }
        if result.protocolVersion == ACPProtocol.supportedVersion { lock.withLock { negotiated = result } }
        return result
    }

    /// Registers a root when the host drives session setup through start(_:).
    @discardableResult
    public func bindRootSession(_ id: String) -> Bool {
        lock.withLock {
            guard subagents.canBindRoot(id), rpc.rememberBoundSession(id) else { return false }
            return subagents.bindRoot(id)
        }
    }

    @discardableResult
    public func beginSessionRecovery(_ id: String) -> Bool {
        lock.withLock { !rpc.isTransportEnding && subagents.beginRecovery(id) }
    }

    public func finishSessionRecovery(_ id: String, succeeded: Bool) {
        lock.withLock { subagents.finishRecovery(id, succeeded: succeeded) }
    }

    public func detachRootSession(_ id: String) {
        lock.withLock { detachSubagentRoot(id) }
        rpc.detachManagedSession(id)
    }

    private func detachSubagentRoot(_ id: String) {
        let root = Data(id.utf8)
        automaticRoots.remove(root)
        recoveryStartOrders.removeValue(forKey: root)
        rpc.elicitationTimeline.detach(subagents.sessionIDs(belongingTo: id))
        subagents.detachRoot(id)
    }

    /// For hosts using their own ordered dispatch instead of receive(onNotification:onRequest:).
    @discardableResult
    public func observeSubagent(
        parentID: String, update: ACPSubagentUpdate, historical: Bool = false, receiveOrder: Int = 0
    ) -> ACPSubagent? {
        lock.withLock {
            guard subagentsEnabled, !rpc.isTransportEnding else { return nil }
            return registerSubagent(
                parentID: parentID, update: update, historical: historical, receiveOrder: receiveOrder)
        }
    }

    private func registerSubagent(
        parentID: String, update: ACPSubagentUpdate, historical: Bool, receiveOrder: Int
    ) -> ACPSubagent? {
        let rootKey = subagents.root(ofChild: parentID) ?? Data(parentID.utf8)
        if receiveOrder > 0, let start = recoveryStartOrders[rootKey], receiveOrder <= start { return nil }
        guard let child = subagents.observe(parentID: parentID, update: update, historical: historical),
            let root = subagents.root(ofChild: child.id)
        else { return nil }
        rpc.registerManagedChild(
            sessionID: child.id, scope: .init(parent: Data(child.parentID.utf8), root: root),
            isIdle: historical ? nil : update.reportsIdle,
            cancelled: !historical && update.reportsCancellation,
            receiveOrder: receiveOrder)
        return child
    }

    public func subagent(_ id: String, belongingTo rootID: String) -> ACPSubagent? {
        lock.withLock {
            guard !rpc.isTransportEnding, subagents.root(ofChild: id) == Data(rootID.utf8) else { return nil }
            return subagents.child(id)
        }
    }

    /// Projects an announcement already read from the connection, even if EOF
    /// arrived before the host could drain it. Use subagent(_:belongingTo:) to
    /// check live eligibility for a client-initiated request.
    public func observeReceivedSubagent(_ notification: JSONRPCNotification, historical: Bool = false) -> ACPSubagent? {
        guard notification.receiveOrder > 0, let (parent, update) = Self.subagentAnnouncement(notification) else {
            return nil
        }
        return lock.withLock {
            guard subagentsEnabled else { return nil }
            let root = subagents.root(ofChild: parent) ?? Data(parent.utf8)
            // Early announcements may be buffered before either new session identifies its root.
            let alreadyProjected =
                notification.subagentProjection == .projected
                || (notification.subagentProjection == .unprocessed && automaticRoots.contains(root))
            if alreadyProjected {
                guard let child = subagents.child(update.id), child.parentID.utf8.elementsEqual(parent.utf8) else {
                    return nil
                }
                return displaySubagent(child)
            }
            return registerSubagent(
                parentID: parent, update: update,
                historical: historical || notification.subagentProjection == .historical,
                receiveOrder: notification.receiveOrder
            ).map(displaySubagent)
        }
    }

    /// The display snapshot retains confirmed outcomes from buffered frames.
    public func subagentForDisplay(_ id: String, belongingTo rootID: String) -> ACPSubagent? {
        lock.withLock {
            guard subagents.root(ofChild: id) == Data(rootID.utf8), let child = subagents.child(id) else {
                return nil
            }
            return displaySubagent(child)
        }
    }

    private func displaySubagent(_ child: ACPSubagent) -> ACPSubagent {
        guard rpc.isTransportEnding else { return child }
        var snapshot = child
        snapshot.canCancel = false
        if snapshot.state?.record["state"] as? String != "idle" { snapshot.state = nil }
        return snapshot
    }

    /// Resolves display-only tool references when subagents support was advertised.
    public func knowsToolReference(_ sessionID: String) -> Bool {
        lock.withLock { subagentsEnabled && subagents.containsSession(sessionID) }
    }

    private func lifecycleRequest(
        method: String, sessionID: String?, manuallyProjected: Bool = false
    ) -> LifecycleRequest? {
        lock.withLock {
            guard subagentsEnabled else { return nil }
            switch method {
            case ACPProtocol.Method.sessionNew:
                return LifecycleRequest(method: method, sessionID: nil, manuallyProjected: manuallyProjected)
            case ACPProtocol.Method.sessionLoad, ACPProtocol.Method.sessionResume:
                guard let sessionID else { return nil }
                return LifecycleRequest(method: method, sessionID: sessionID, manuallyProjected: manuallyProjected)
            case ACPProtocol.Method.sessionClose where !manuallyProjected:
                guard let sessionID else { return nil }
                return LifecycleRequest(method: method, sessionID: sessionID)
            default: return nil
            }
        }
    }

    private func registerLifecycle(_ operation: LifecycleRequest?, id: JSONRPCID) throws {
        guard let operation else { return }
        try lock.withLock {
            guard automaticRequests.count < 64 else {
                throw JSONRPCConnectionError.failure("Too many unconfirmed session lifecycle requests")
            }
            if let root = operation.sessionID,
                automaticRequests.values.contains(where: {
                    $0.sessionID?.utf8.elementsEqual(root.utf8) == true
                        && (operation.method != ACPProtocol.Method.sessionClose
                            || $0.method != ACPProtocol.Method.sessionClose)
                })
            {
                throw ACPClientError.invalidParameters("sessionId: lifecycle request already pending")
            }
            operation.id = id
            automaticRequests[id] = operation
        }
    }

    private func admitRequest(
        sessionID: String?, operation: LifecycleRequest?, write: ACPFirstByteWrite
    ) throws {
        try lock.withLock {
            try checkRequestTarget(sessionID)
            guard let operation, operation.startOrder == nil else {
                _ = try write { try $0() }
                return
            }
            var attemptOrder: Int?
            let accepted = try write { attempt in
                try rpc.withReceiveOrder { order in
                    attemptOrder = order
                    return try attempt()
                }
            }
            guard accepted, let start = attemptOrder else { return }
            operation.startOrder = start
            if let root = operation.sessionID {
                let key = Data(root.utf8)
                if operation.method != ACPProtocol.Method.sessionClose { recoveryStartOrders[key] = start }
                if operation.manuallyProjected {
                    automaticRoots.remove(key)
                } else if operation.method == ACPProtocol.Method.sessionClose {
                    subagents.suspendRootForClose(root)
                } else {
                    guard subagents.beginRecovery(root) else { throw ACPClientError.restrictedChildSession(root) }
                    automaticRoots.insert(key)
                }
            }
        }
    }

    private func abandonLifecycle(_ operation: LifecycleRequest?) {
        guard let operation else { return }
        lock.withLock {
            // The peer still owns a close that reached the wire, even if the local wait ended.
            if operation.method == ACPProtocol.Method.sessionClose, operation.startOrder != nil { return }
            guard let id = operation.id, automaticRequests.removeValue(forKey: id) != nil else { return }
            if !operation.manuallyProjected, operation.startOrder != nil, let root = operation.sessionID,
                operation.method != ACPProtocol.Method.sessionClose
            {
                subagents.finishRecovery(root, succeeded: false)
            }
            clearEarlyAnnouncementsIfIdle()
        }
    }

    private func clearEarlyAnnouncementsIfIdle() {
        if !automaticRequests.values.contains(where: { $0.method == ACPProtocol.Method.sessionNew }) {
            earlyAnnouncements.removeAll()
            earlyAnnouncementBytes = 0
        }
    }

    private func observeLifecycleFrame(
        _ frame: JSONRPCWireFrame, order: Int, createdSession: String?
    ) throws -> ACPSubagentProjection {
        var projection = ACPSubagentProjection.unprocessed
        try lock.withLock {
            switch frame {
            case .response(let response):
                let operation = automaticRequests.removeValue(forKey: response.id)
                defer { clearEarlyAnnouncementsIfIdle() }
                if let createdSession, subagents.isKnownChild(createdSession) || hasEarlyChildClaim(createdSession) {
                    throw ACPClientError.reusedSessionID
                }
                guard let operation, !operation.manuallyProjected || operation.method == ACPProtocol.Method.sessionNew
                else { return }
                guard let start = operation.startOrder, start < order else {
                    operation.failure = .invalidParameters("session response arrived before request")
                    if operation.startOrder != nil, let root = operation.sessionID,
                        operation.method != ACPProtocol.Method.sessionClose
                    {
                        subagents.finishRecovery(root, succeeded: false)
                    }
                    return
                }
                switch operation.method {
                case ACPProtocol.Method.sessionNew:
                    guard let root = createdSession else { return }
                    guard subagents.bindRoot(root) else {
                        throw ACPClientError.reusedSessionID
                    }
                    let key = Data(root.utf8)
                    if !operation.manuallyProjected { automaticRoots.insert(key) }
                    earlyAnnouncements.removeAll { announcement in
                        guard announcement.order > start,
                            Data(announcement.parent.utf8) == key || subagents.root(ofChild: announcement.parent) == key
                        else { return false }
                        if operation.manuallyProjected {
                            subagents.reserveChildIdentity(announcement.update.id, parentID: announcement.parent)
                        } else {
                            _ = registerSubagent(
                                parentID: announcement.parent, update: announcement.update, historical: false,
                                receiveOrder: announcement.order)
                        }
                        earlyAnnouncementBytes -= announcement.bytes
                        return true
                    }
                case ACPProtocol.Method.sessionClose:
                    guard let root = operation.sessionID else { return }
                    if (try? ACPSessionMutationReceipt.decode(response)) != nil {
                        detachSubagentRoot(root)
                    } else if response.isError,
                        !automaticRequests.values.contains(where: {
                            $0.method == ACPProtocol.Method.sessionClose && $0.startOrder != nil
                                && $0.sessionID?.utf8.elementsEqual(root.utf8) == true
                        })
                    {
                        subagents.rejectClose(root)
                    }
                default:
                    if let root = operation.sessionID {
                        subagents.finishRecovery(root, succeeded: !response.isError && response.resultRecord != nil)
                    }
                }
            case .notification(let notification):
                guard let (parent, update) = Self.subagentAnnouncement(notification) else { return }
                let parentKey = Data(parent.utf8)
                for replay in automaticRequests.values where replay.manuallyProjected {
                    guard replay.method == ACPProtocol.Method.sessionLoad, let root = replay.sessionID,
                        let start = replay.startOrder, start < order,
                        parentKey == Data(root.utf8) || replay.replayedChildren.contains(parentKey)
                    else { continue }
                    replay.replayedChildren.insert(Data(update.id.utf8))
                    subagents.reserveChildIdentity(update.id, parentID: parent)
                    projection = .historical
                    return
                }
                let root = subagents.root(ofChild: parent) ?? Data(parent.utf8)
                if let start = recoveryStartOrders[root], order <= start { return }
                if automaticRoots.contains(root) {
                    projection = .projected
                    let recovery = automaticRequests.values.first {
                        guard $0.method != ACPProtocol.Method.sessionClose, $0.startOrder != nil,
                            let sessionID = $0.sessionID
                        else { return false }
                        return Data(sessionID.utf8) == root
                    }
                    if let recovery {
                        guard let start = recovery.startOrder, start < order else { return }
                    }
                    _ = registerSubagent(
                        parentID: parent, update: update,
                        historical: recovery?.method == ACPProtocol.Method.sessionLoad,
                        receiveOrder: order)
                } else if subagents.containsSession(parent) {
                    subagents.reserveChildIdentity(update.id, parentID: parent)
                } else {
                    let opening = automaticRequests.values.filter {
                        $0.method == ACPProtocol.Method.sessionNew && ($0.startOrder.map { $0 < order } ?? false)
                    }
                    guard !opening.isEmpty else { return }
                    if !opening.contains(where: \.manuallyProjected) { projection = .projected }
                    let bytes = notification.paramsJSON?.count ?? 0
                    guard earlyAnnouncements.count < 64, earlyAnnouncementBytes + bytes <= 256 * 1024 else {
                        throw JSONRPCConnectionError.failure("Early subagent announcement limit exceeded")
                    }
                    earlyAnnouncements.append(.init(parent: parent, update: update, order: order, bytes: bytes))
                    earlyAnnouncementBytes += bytes
                }
            case .request:
                break
            }
        }
        return projection
    }

    private func hasEarlyChildClaim(_ id: String) -> Bool {
        // The responding request has been removed. The earlier child can still belong to another opening root.
        guard
            let opening = automaticRequests.values.compactMap({
                $0.method == ACPProtocol.Method.sessionNew ? $0.startOrder : nil
            }).min()
        else { return false }
        return earlyAnnouncements.contains {
            $0.order > opening && !$0.parent.utf8.elementsEqual(id.utf8)
                && $0.update.id.utf8.elementsEqual(id.utf8)
        }
    }

    private static func subagentAnnouncement(_ notification: JSONRPCNotification) -> (String, ACPSubagentUpdate)? {
        guard notification.method == ACPProtocol.Method.sessionUpdate,
            let parent = notification.params["sessionId"] as? String,
            let raw = notification.params["update"] as? JSONRecord,
            raw["sessionUpdate"] as? String == "subagent_update",
            let update = ACPSubagentUpdate(raw)
        else { return nil }
        return (parent, update)
    }

    private func verifyLifecycle(_ operation: LifecycleRequest?) throws {
        if let failure = lock.withLock({ operation?.failure }) { throw failure }
    }

    private func checkRequestTarget(_ id: String?) throws {
        if let id, subagents.isKnownChild(id) {
            throw ACPClientError.restrictedChildSession(id)
        }
    }

    public func listSessions(
        cwd: String? = nil, cursor: String? = nil, timeout: Double = 15
    ) async throws -> ACPSessionListPage {
        let response = try await call(.listSessions(cwd: cwd, cursor: cursor), timeout: timeout)
        guard let initialization else { throw ACPClientError.initializationRequired }
        return try ACPSessionListPage.decode(response, capabilities: initialization.agentCapabilities)
    }

    public func deleteSession(id: String, timeout: Double = 15) async throws -> ACPSessionMutationReceipt {
        try await ACPSessionMutationReceipt.decode(call(.deleteSession(id: id), timeout: timeout))
    }

    public func closeSession(id: String, timeout: Double = 15) async throws -> ACPSessionMutationReceipt {
        try await ACPSessionMutationReceipt.decode(call(.closeSession(id: id), timeout: timeout))
    }

    /// Sends a request and suspends until its response. Keep consuming inbound messages during the wait.
    /// Task cancellation abandons the request locally. Call cancelPrompt for ACP turn cancellation.
    public func call(
        _ call: sending ACPCall, timeout: Double = 15,
        notifyPeerOnCancel: Bool = false
    ) async throws -> JSONRPCResponse {
        try Task.checkCancellation()
        try validate(call)
        let sessionID = call.params?["sessionId"] as? String
        let method = call.method
        let operation = lifecycleRequest(method: method, sessionID: sessionID)
        defer { abandonLifecycle(operation) }
        let id = try await rpc.sendAsyncRequest(
            method: method, params: call.wireParams,
            register: { try self.registerLifecycle(operation, id: $0) },
            admit: { [self] write in
                try admitRequest(sessionID: sessionID, operation: operation, write: write)
            })
        let response = try await rpc.awaitResponse(id: id, timeout: timeout, notifyPeerOnCancel: notifyPeerOnCancel)
        try verifyLifecycle(operation)
        return response
    }

    public func startPrompt(sessionID: String, content: sending [JSONRecord]) async throws -> ACPPromptTurn {
        let call = ACPCall.prompt(sessionID: sessionID, content: content)
        try validate(call)
        let id = try await rpc.sendAsyncRequest(
            method: call.method, params: call.params,
            admit: { [self] write in
                try lock.withLock {
                    try checkRequestTarget(sessionID)
                    _ = try write { try $0() }
                }
            })
        return ACPPromptTurn(requestID: id, rpc: rpc)
    }

    public func startPrompt(sessionID: String, contentBlocks: [ACPContentBlock]) async throws -> ACPPromptTurn {
        try await startPrompt(sessionID: sessionID, content: contentBlocks.map(\.record))
    }

    /// Writes the request synchronously and returns as soon as the transport accepts it.
    /// Waiting for the response is a separate operation.
    @discardableResult
    public func start(
        _ call: ACPCall, writeGate: ACPWriteGate? = nil, responseBoundary: JSONRPCResponseBoundary? = nil,
        register: ((JSONRPCID) throws -> Void)? = nil
    ) throws -> JSONRPCID {
        try validate(call)
        let sessionID = call.params?["sessionId"] as? String
        if let operation = lifecycleRequest(
            method: call.method, sessionID: sessionID, manuallyProjected: responseBoundary != nil)
        {
            do {
                return try rpc.sendRequest(
                    method: call.method, params: call.wireParams,
                    firstByteGate: { write in
                        if let writeGate {
                            try writeGate {
                                try self.admitRequest(sessionID: sessionID, operation: operation, write: write)
                            }
                        } else {
                            try self.admitRequest(sessionID: sessionID, operation: operation, write: write)
                        }
                    },
                    responseBoundary: responseBoundary,
                    register: { id in
                        try self.registerLifecycle(operation, id: id)
                        try register?(id)
                    })
            } catch {
                abandonLifecycle(operation)
                throw error
            }
        }
        let gate: ACPWriteGate = { write in
            func validateThenWrite() throws {
                try self.lock.withLock {
                    try self.checkRequestTarget(sessionID)
                    try write()
                }
            }
            if let writeGate { try writeGate(validateThenWrite) } else { try validateThenWrite() }
        }
        return try rpc.sendRequest(
            method: call.method, wireParams: call.wireParams, writeGate: gate,
            responseBoundary: responseBoundary, register: register)
    }

    private func validate(_ call: ACPCall) throws {
        guard let initialization, call.method != ACPProtocol.Method.initialize else {
            throw ACPClientError.initializationRequired
        }
        if call.positionalParams != nil, !call.method.hasPrefix("_") {
            throw ACPClientError.invalidParameters("params")
        }
        switch call.method {
        case ACPProtocol.Method.sessionCancel, ACPProtocol.Method.sessionUpdate, ACPProtocol.Method.cancelRequest,
            ACPProtocol.Method.elicitationComplete:
            throw ACPClientError.invalidParameters("method: ACP notification used as a request")
        default: break
        }
        try lock.withLock { try checkRequestTarget(call.params?["sessionId"] as? String) }
        if call.method == ACPProtocol.Method.authenticate {
            guard let methodID = call.params?["methodId"] as? String,
                initialization.authMethods.contains(where: {
                    $0.type == "agent" && $0.id.utf8.elementsEqual(methodID.utf8)
                })
            else { throw ACPClientError.invalidAuthenticationMethod }
        }
        let capabilities = initialization.agentCapabilities
        let requirement: (name: String, supported: Bool)? =
            switch call.method {
            case ACPProtocol.Method.sessionLoad: ("loadSession", capabilities.loadSession)
            case ACPProtocol.Method.logout: ("logout", capabilities.logout)
            case ACPProtocol.Method.sessionResume: ("resume", capabilities.sessions.contains("resume"))
            case ACPProtocol.Method.sessionList: ("list", capabilities.sessions.contains("list"))
            case ACPProtocol.Method.sessionClose: ("close", capabilities.sessions.contains("close"))
            case ACPProtocol.Method.sessionDelete: ("delete", capabilities.sessions.contains("delete"))
            default: nil
            }
        if let requirement, !requirement.supported {
            throw ACPClientError.capabilityUnavailable(requirement.name)
        }
        switch call.method {
        case ACPProtocol.Method.sessionNew, ACPProtocol.Method.sessionLoad, ACPProtocol.Method.sessionResume:
            try validateSetup(call.params, capabilities: capabilities)
        case ACPProtocol.Method.sessionPrompt:
            guard call.params?["sessionId"] is String,
                let blocks = call.params?["prompt"] as? [JSONRecord]
            else { throw ACPClientError.invalidParameters("prompt") }
            for raw in blocks {
                guard let block = ACPContentBlock(raw) else {
                    throw ACPClientError.invalidParameters("prompt.content")
                }
                try block.validateForPrompt(capabilities: capabilities.promptCapabilities)
            }
        case ACPProtocol.Method.sessionList:
            if let raw = call.params?["cwd"], !(raw is NSNull) {
                guard let cwd = raw as? String, ACPSessionSetupOptions.isAbsoluteWirePath(cwd) else {
                    throw ACPClientError.invalidParameters("cwd")
                }
            }
        default: break
        }
    }

    private func validateSetup(_ params: JSONRecord?, capabilities: ACPAgentCapabilities) throws {
        guard let cwd = params?["cwd"] as? String, ACPSessionSetupOptions.isAbsoluteWirePath(cwd) else {
            throw ACPClientError.invalidParameters("cwd")
        }
        try ACPMCPServer.validate(params?["mcpServers"], capabilities: capabilities.mcpCapabilities)
        if let raw = params?["additionalDirectories"] {
            guard capabilities.sessions.contains("additionalDirectories") else {
                throw ACPClientError.capabilityUnavailable("additionalDirectories")
            }
            guard let paths = raw as? [String], paths.allSatisfy(ACPSessionSetupOptions.isAbsoluteWirePath) else {
                throw ACPClientError.invalidParameters("additionalDirectories")
            }
        }
        guard let raw = params?["systemPrompt"] else { return }
        guard capabilities.sessions.contains("systemPrompt") else {
            throw ACPClientError.capabilityUnavailable("systemPrompt")
        }
        guard !(raw is NSNull) else { return }
        guard let prompt = raw as? JSONRecord, let mode = prompt["mode"] as? String, !mode.isEmpty,
            let content = prompt["content"] as? [JSONRecord], !content.isEmpty,
            content.allSatisfy({ $0["type"] as? String == "text" && $0["text"] is String })
        else { throw ACPClientError.invalidParameters("systemPrompt") }
        guard capabilities.supportsSystemPromptMode(mode) else {
            throw ACPClientError.capabilityUnavailable("systemPrompt." + mode)
        }
    }

    /// Synchronous bridge for hosts with dedicated control threads.
    public func request(_ call: ACPCall, timeout: Double = 15) throws -> JSONRPCResponse {
        try validate(call)
        let sessionID = call.params?["sessionId"] as? String
        let operation = lifecycleRequest(method: call.method, sessionID: sessionID)
        defer { abandonLifecycle(operation) }
        let id = try rpc.sendRequest(
            method: call.method, params: call.wireParams,
            firstByteGate: { try self.admitRequest(sessionID: sessionID, operation: operation, write: $0) },
            register: { try self.registerLifecycle(operation, id: $0) })
        let response = try rpc.waitResponse(id: id, timeout: timeout)
        try verifyLifecycle(operation)
        return response
    }

    public func cancelPrompt(sessionID: String, metadata: ACPWireObject? = nil) throws {
        guard initialization != nil else { throw ACPClientError.initializationRequired }
        func validateTarget() throws {
            guard !rpc.isTransportEnding else { throw JSONRPCConnectionError.failure("Connection is closing") }
            if subagents.isKnownChild(sessionID), subagents.child(sessionID)?.canCancel != true {
                throw ACPClientError.restrictedChildSession(sessionID)
            }
        }
        try lock.withLock { try validateTarget() }
        try rpc.sendSessionCancellation(sessionID: sessionID, metadata: metadata) { write in
            try self.lock.withLock {
                try validateTarget()
                try write()
            }
        }
    }

    /// Consumes inbound messages in order. Run one consumer for the connection.
    /// A request handler may hand off asynchronous work and reply later. It must
    /// keep the consumer available while waiting for further inbound events.
    public func receive(
        onNotification: (JSONRPCNotification) async -> Void,
        onRequest: ((JSONRPCRequest) async -> Void)? = nil
    ) async throws {
        for await message in rpc.inboundStream() {
            switch message {
            case .notification(let notification):
                if notification.subagentProjection != .projected,
                    let (parent, update) = Self.subagentAnnouncement(notification)
                {
                    lock.withLock {
                        let root = subagents.root(ofChild: parent) ?? Data(parent.utf8)
                        if subagentsEnabled, !automaticRoots.contains(root) {
                            _ = registerSubagent(
                                parentID: parent, update: update,
                                historical: notification.subagentProjection == .historical,
                                receiveOrder: notification.receiveOrder)
                        }
                    }
                }
                await onNotification(notification)
            case .request(let request):
                guard request.managed?.isCancelled != true else { continue }
                do {
                    if let onRequest {
                        if try !rejectInvalidElicitation(request) { await onRequest(request) }
                    } else {
                        try rejectUnhandled(request)
                    }
                } catch is CancellationError where request.managed?.isCancelled == true {
                    continue
                }
            }
        }
        if !Task.isCancelled, let failure = rpc.terminalFailure { throw failure }
    }

    /// Hosts with their own dispatch call this before routing reverse requests.
    /// Returns true when an elicitation was rejected before dispatch.
    public func rejectInvalidElicitation(_ request: JSONRPCRequest) throws -> Bool {
        guard request.clientMethod == .elicit else { return false }
        if let rejection = request.elicitationPreflightError {
            try respond(to: request, errorCode: rejection.code, message: rejection.message)
            return true
        }
        if rpc.elicitationTimeline.permits(request) { return false }
        try respond(to: request, errorCode: ACPProtocol.ErrorCode.invalidParams, message: "Invalid ACP elicitation")
        return true
    }

    public func rejectUnhandled(_ request: JSONRPCRequest) throws {
        switch request.clientMethod {
        case .requestPermission:
            try respond(to: request, result: ACPPermissionOutcome.cancelled.payload)
        case .elicit:
            if try !rejectInvalidElicitation(request) {
                try respond(to: request, result: ["action": "decline"])
            }
        default:
            try respond(
                to: request, errorCode: ACPProtocol.ErrorCode.methodNotFound,
                message: request.method.hasPrefix("_") ? "Method not found" : "Client capability not enabled")
        }
    }

    /// Consumes requests using per-instance response handles when configured at initialization.
    public func receiveManaged(
        onNotification: (JSONRPCNotification) async -> Void,
        onRequest: @escaping (ACPIncomingRequest) async -> Void
    ) async throws {
        guard rpc.incomingRequests.isEnabled else { throw ACPClientError.invalidParameters("managesIncomingRequests") }
        try await receive(onNotification: onNotification) { request in
            if let handle = request.managed { await onRequest(handle) }
        }
    }

    public func respond(to request: JSONRPCRequest, result: Any) throws {
        if let rejection = request.elicitationPreflightError {
            try respond(to: request, errorCode: rejection.code, message: rejection.message)
            return
        }
        if let handle = request.managed {
            try handle.respond(result: result)
        } else {
            try rpc.sendResponse(id: request.id, result: result)
        }
    }

    public func respond(to request: JSONRPCRequest, errorCode: Int, message: String) throws {
        if let handle = request.managed {
            try handle.respond(errorCode: errorCode, message: message)
        } else {
            try rpc.sendErrorResponse(id: request.id, code: errorCode, message: message)
        }
    }

    /// Replies to an incoming request in manual mode. In managed mode use the request instance.
    public func sendRequestCancelled(id: JSONRPCID) throws {
        try rpc.sendErrorResponse(id: id, code: ACPProtocol.ErrorCode.requestCancelled, message: "Request cancelled")
    }

    public func close() { rpc.close() }
}
