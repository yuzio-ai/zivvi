import Foundation

/// An ACP call and its wire parameters. The raw initializer supports extensions.
public struct ACPCall {
    public let method: String
    public let params: JSONRecord?

    public init(method: String, params: JSONRecord? = nil) {
        self.method = method
        self.params = params
    }

    /// Wire form for hosts that drive their own initialization state machine.
    public static func initialize(info: ACPImplementationInfo, capabilities: JSONRecord = [:]) -> Self {
        var clientInfo: JSONRecord = ["name": info.name]
        clientInfo["version"] = info.version
        clientInfo["title"] = info.title
        return .init(method: ACPProtocol.Method.initialize, params: [
            "protocolVersion": ACPProtocol.supportedVersion,
            "clientInfo": clientInfo,
            "clientCapabilities": capabilities
        ])
    }

    public static func newSession(cwd: String, mcpServers: [JSONRecord] = [], metadata: JSONRecord? = nil) -> Self {
        sessionSetup(ACPProtocol.Method.sessionNew, id: nil, cwd: cwd, mcpServers: mcpServers,
                     metadata: metadata)
    }

    public static func loadSession(id: String, cwd: String, mcpServers: [JSONRecord] = []) -> Self {
        sessionSetup(ACPProtocol.Method.sessionLoad, id: id, cwd: cwd, mcpServers: mcpServers)
    }

    public static func resumeSession(id: String, cwd: String, mcpServers: [JSONRecord] = []) -> Self {
        sessionSetup(ACPProtocol.Method.sessionResume, id: id, cwd: cwd, mcpServers: mcpServers)
    }

    private static func sessionSetup(_ method: String, id: String?, cwd: String, mcpServers: [JSONRecord],
                                     metadata: JSONRecord? = nil) -> Self {
        var params: JSONRecord = ["cwd": cwd, "mcpServers": mcpServers]
        params["sessionId"] = id
        params["_meta"] = metadata
        return .init(method: method, params: params)
    }

    public static func listSessions(cwd: String, cursor: String? = nil) -> Self {
        var params: JSONRecord = ["cwd": cwd]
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

    public static func setConfigOption(sessionID: String, configID: String, value: String) -> Self {
        .init(method: ACPProtocol.Method.sessionSetConfigOption, params: ["sessionId": sessionID, "configId": configID, "value": value])
    }
}

public enum ACPClientError: Error, Equatable {
    case initializeAlreadyAttempted
    case invalidClientInfo
    case initializationRequired
    case invalidInitializeResult
    case invalidPromptResult
    case unsupportedVersion(Int)
    case capabilityUnavailable(String)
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

    public init(transport: any ACPTransport) {
        rpc = JSONRPCConnection(transport: transport)
    }

    /// Composes an ACP client with a connection the host already owns.
    public init(rpc: JSONRPCConnection) {
        self.rpc = rpc
    }

    public var initialization: ACPInitializeResult? { lock.withLock { negotiated } }

    public func initialize(info: ACPImplementationInfo, capabilities: sending JSONRecord = [:],
                           timeout: Double = 15) async throws -> ACPInitializeResult {
        try Task.checkCancellation()
        let call = try prepareInitialization(info: info, capabilities: capabilities)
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
    public func initializeResponse(info: ACPImplementationInfo, capabilities: JSONRecord,
                                   timeout: Double = 15, writeGate: ACPWriteGate? = nil) throws -> JSONRPCResponse {
        let call = try prepareInitialization(info: info, capabilities: capabilities)
        let id = try rpc.sendRequest(method: call.method, params: call.params, writeGate: writeGate)
        let response = try rpc.waitResponse(id: id, timeout: timeout)
        _ = recordInitialization(response)
        return response
    }

    private func prepareInitialization(info: ACPImplementationInfo, capabilities: JSONRecord) throws -> ACPCall {
        try lock.withLock {
            guard !didStartInitialization else { throw ACPClientError.initializeAlreadyAttempted }
            guard !info.name.isEmpty, let version = info.version, !version.isEmpty else {
                throw ACPClientError.invalidClientInfo
            }
            didStartInitialization = true
        }
        return .initialize(info: info, capabilities: capabilities)
    }

    private func recordInitialization(_ response: JSONRPCResponse) -> ACPInitializeResult? {
        guard let record = response.resultRecord, let result = ACPInitializeResult.parse(record) else { return nil }
        if result.protocolVersion == ACPProtocol.supportedVersion { lock.withLock { negotiated = result } }
        return result
    }

    /// Sends a request and suspends until its response. Keep consuming inbound messages during the wait.
    /// Task cancellation abandons the request locally. Call cancelPrompt for ACP turn cancellation.
    public func call(_ call: sending ACPCall, timeout: Double = 15,
                     notifyPeerOnCancel: Bool = false) async throws -> JSONRPCResponse {
        try Task.checkCancellation()
        try validate(call)
        let id = try await rpc.sendAsyncRequest(method: call.method, params: call.params)
        return try await rpc.awaitResponse(id: id, timeout: timeout, notifyPeerOnCancel: notifyPeerOnCancel)
    }

    public func startPrompt(sessionID: String, content: sending [JSONRecord]) async throws -> ACPPromptTurn {
        let call = ACPCall.prompt(sessionID: sessionID, content: content)
        try validate(call)
        let id = try await rpc.sendAsyncRequest(method: call.method, params: call.params)
        return ACPPromptTurn(requestID: id, rpc: rpc)
    }

    /// Writes the request synchronously and returns as soon as the transport accepts it.
    /// Waiting for the response is a separate operation.
    @discardableResult
    public func start(_ call: ACPCall, writeGate: ACPWriteGate? = nil,
                      register: ((JSONRPCID) throws -> Void)? = nil) throws -> JSONRPCID {
        try validate(call)
        return try rpc.sendRequest(method: call.method, params: call.params, writeGate: writeGate, register: register)
    }

    private func validate(_ call: ACPCall) throws {
        guard let initialization, call.method != ACPProtocol.Method.initialize else {
            throw ACPClientError.initializationRequired
        }
        let capabilities = initialization.agentCapabilities
        let requirement: (name: String, supported: Bool)? = switch call.method {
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
    }

    /// Synchronous bridge for hosts with dedicated control threads.
    public func request(_ call: ACPCall, timeout: Double = 15) throws -> JSONRPCResponse {
        let id = try start(call)
        return try rpc.waitResponse(id: id, timeout: timeout)
    }

    public func cancelPrompt(sessionID: String) throws {
        guard initialization != nil else { throw ACPClientError.initializationRequired }
        try rpc.sendNotification(method: ACPProtocol.Method.sessionCancel, params: ["sessionId": sessionID])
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
            case .notification(let notification): await onNotification(notification)
            case .request(let request):
                if let onRequest { await onRequest(request) }
                else { try rejectUnhandled(request) }
            }
        }
        if !Task.isCancelled, let failure = rpc.terminalFailure { throw failure }
    }

    public func rejectUnhandled(_ request: JSONRPCRequest) throws {
        switch request.clientMethod {
        case .requestPermission:
            try rpc.sendResponse(id: request.id, result: ACPPermissionOutcome.cancelled.payload)
        case .elicit:
            try rpc.sendResponse(id: request.id, result: ["action": "decline"])
        default:
            try rpc.sendErrorResponse(id: request.id, code: ACPProtocol.ErrorCode.methodNotFound,
                                      message: "Client capability not enabled")
        }
    }

    public func close() { rpc.close() }
}
