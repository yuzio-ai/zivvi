import ACP
import Foundation
import Darwin
import AgentRuntimeCore
import ProcessSupervision

struct ACPStartupCleanupPending: Error, Sendable {
    let process: JSONRPCProcess

    var failure: RuntimeFailure {
        .init(.supervision, String(localized: "工具进程清理未确认。", bundle: #bundle))
    }

    func confirm() throws {
        // Foundation can report the process as running briefly after the kernel marks it exited.
        let pid = process.process.processIdentifier
        let exited = !process.isRunning || ProcessIdentity.read(pid)?.live == false
            || (pid > 0 && Darwin.kill(pid, 0) == -1 && errno == ESRCH)
        guard exited else { throw failure }
        if let url = process.supervisionStatusURL {
            let status = process.supervisionStatus
            guard status["state"] as? String == "clean", status["remaining"] as? Int == 0,
                  status["supervisionID"] as? String == url.deletingLastPathComponent().lastPathComponent else {
                throw failure
            }
        }
    }
}

extension JSONRPCProcess {
    /// Call under the host's inbound dispatch lock after observing process or link termination.
    /// Returns whether the link recorded a protocol failure.
    func dispatchFinalInbound(_ dispatch: ([JSONRPCInboundMessage]) -> Void) -> Bool {
        var remainingWait = Duration.seconds(1)
        while !isTransportEnding && remainingWait > .zero {
            let beforeRead = ContinuousClock.now
            let batch = rpc.waitInbound(timeout: 0.05)
            remainingWait -= beforeRead.duration(to: .now)
            // A slow event consumer must not exhaust the reader's EOF wait budget.
            dispatch(batch.messages)
        }
        // A descendant can still hold stdout open. Stop accepting new frames
        // before taking the last snapshot, including on this fallback path.
        if !isTransportEnding { rpc.close() }
        let final = rpc.drainInbound()
        dispatch(final.messages)
        return final.failure != nil
    }
}

/// One host-issued stdio endpoint for a single work session. Never part of a pooled configuration.
public final class ACPWorkToolsEndpoint: @unchecked Sendable {
    private let lock = NSLock()
    private let path: String
    private var retire: (@Sendable () -> Void)?

    public init(socketPath: String, revoke: @escaping @Sendable () -> Void) {
        path = socketPath
        retire = revoke
    }

    var servers: [ACPMCPServer] {
        lock.withLock { retire == nil ? [] : [.stdio(name: "zivvi-task", command: "/usr/bin/nc", args: ["-U", path])] }
    }

    func sanitized(_ failure: RuntimeFailure) -> RuntimeFailure {
        let redact: (String) -> String = { $0.replacingOccurrences(of: self.path, with: "[local MCP endpoint]") }
        return RuntimeFailure(failure.kind, redact(failure.detail), rawDetail: failure.rawDetail.map(redact),
                              resetHint: failure.resetHint.map(redact))
    }

    public func revoke() {
        lock.withLock {
            retire?()
            retire = nil
        }
    }

    deinit { revoke() }
}

/// Single supervised ACP v1 execution connection.
/// Manages handshake, session creation/resume with replay isolation, non-blocking `session/prompt`,
/// `session/cancel` with bounded settlement wait, dual-path config updates, and supervised close.
final class ACPConnection: @unchecked Sendable {
    private let workTools: ACPWorkToolsEndpoint?
    static let defaultControlTimeout: Double = 15
    static let sessionOpenTimeout: Double = 30

    let client: JSONRPCProcess
    let protocolClient: ACPClient
    let instanceID: UUID
    let sink: RuntimeEventChannel
    let broker: ACPInteractionBroker
    let elicitationCompletions: ACPElicitationCompletions
    let clientServices: ACPClientServices
    let configuration: ACPConfiguration
    let initializeResult: ACPInitializeResult
    private let launchEnvironment: [String: String]
    private let terminalAuthentication: Bool
    let sharedHost: ACPSharedHost?
    let isControl: Bool

    private let stateLock = NSLock()
    private let closeLock = NSLock()
    private let mapperLock = NSLock()
    private var lastTerminalProjection = ContinuousClock.now
    private let inboundDispatchLock = NSLock()
    private let turnCondition = NSCondition()

    private var mapper = ACPEventMapper()
    private var metadata = ACPSessionMetadata()
    private var configurationRevision = 0
    private var configOptionsReceiveOrder = 0
    private var legacyModeReceiveOrder = 0
    private var sessionID: String?
    private var pendingReplaySessionID: String?
    private var dedicatedOpeningRouter = ACPSessionRouter<UUID>()
    private var pendingReplayBoundary: JSONRPCResponseBoundary?
    private struct RecoveryControls {
        var configuration: (options: [ACPSessionConfigOption], receiveOrder: Int)?
        var mode: (id: String, receiveOrder: Int)?
        var commands: [RuntimeSlashCommand]?
        var sessionInfo: RuntimeSessionInfoUpdate?
        var resumeUpdates: [JSONRPCNotification] = []
        var resumeUpdateBytes = 0
        var omittedResumeUpdates = false

        mutating func stageResumeUpdate(_ notification: JSONRPCNotification) {
            guard !omittedResumeUpdates else { return }
            let bytes = notification.paramsJSON?.count ?? 0
            // Retain an ordered prefix within the inbound transport's default queue budget.
            guard resumeUpdates.count < 128, resumeUpdateBytes + bytes <= 8 * 1_024 * 1_024 else {
                omittedResumeUpdates = true
                return
            }
            resumeUpdates.append(notification)
            resumeUpdateBytes += bytes
        }
    }
    private var recoveryControls = RecoveryControls()
    private var recoveringSessionFailed = false
    private var pendingAuthenticationIDs = Set<JSONRPCID>()
    private var children: [Data: ACPSubagentEndpoint] = [:]
    private var childCleanupPending: [ACPSubagentEndpoint] = []
    private var childrenInAnnouncementOrder: [String] = []
    private var loadedHistory: [HistoryItem]?
    private var latestPromptUsage: ACPPromptUsage?
    private var activePromptID: JSONRPCID?
    private var stoppingPromptID: JSONRPCID?
    private var promptBoundary: (scope: JSONRPCResponseBoundary, promptID: UUID, isHandoff: Bool)?
    private var ownedRootSessionID: String?
    private var unconfirmedPromptID: UUID?
    private var authenticationInteraction: (RuntimeInteraction, AsyncStream<InteractionResponse>.Continuation)?
    private var closing = false
    private var sharedCloseRequested = false
    private var closeResponseBoundary: JSONRPCResponseBoundary?
    private var disposed = false
    private var deferDisconnectEvents: Bool
    private var connectionEnded = false
    private var sharedDisconnectConfirmed = false
    private var sharedSessionMayBeOpen = false
    private var sharedSessionClosed = false
    private let sessionSetupTimeout: TimeInterval
    private let elicitationTimeout: TimeInterval

    private var defaultProvider: String {
        if let name = initializeResult.agentInfo?.name, !name.isEmpty {
            return name
        }
        return configuration.runtimeID
    }

    init(
        configuration config: ACPConfiguration,
        instanceID: UUID,
        sink: RuntimeEventChannel,
        workTools: ACPWorkToolsEndpoint? = nil,
        supervised: Bool = true,
        supervisionRoot: URL? = nil,
        precheckedEnvironment: [String: String]? = nil,
        terminalAuthentication: Bool = false,
        deferDisconnectEvents: Bool = false,
        startPump: Bool = true,
        supportsElicitation: Bool = true,
        sessionSetupTimeout: TimeInterval = ACPConnection.sessionOpenTimeout,
        elicitationTimeout: TimeInterval = ACPInteractionBroker.defaultTimeoutSeconds,
        initializeWriteGate: ACPWriteGate? = nil,
        onTransportReady: ((JSONRPCConnection) -> Void)? = nil
    ) throws {
        self.workTools = workTools
        self.configuration = config
        self.instanceID = instanceID
        self.sink = sink
        self.deferDisconnectEvents = deferDisconnectEvents
        self.sharedHost = nil
        self.isControl = false
        self.sessionSetupTimeout = sessionSetupTimeout
        self.elicitationTimeout = elicitationTimeout
        let command = config.executable.resolvingSymlinksInPath().lastPathComponent
        let shellCommands = ["sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "ssh", "mosh"]
        self.terminalAuthentication = terminalAuthentication && !shellCommands.contains(command)

        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: config.workspace.path),
              fm.fileExists(atPath: config.executable.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              fm.isExecutableFile(atPath: config.executable.path) else {
            throw RuntimeFailure(.setup, String(localized: "项目路径或 ACP 可执行文件不可用。", bundle: #bundle))
        }

        let environment = try precheckedEnvironment ?? config.launchEnvironment(inheriting: ProcessInfo.processInfo.environment)
        try config.validateExecutableApproval()
        self.launchEnvironment = environment
        let transport: JSONRPCProcess
        do {
            transport = try JSONRPCProcess(
                executable: config.executable.path,
                arguments: config.arguments,
                cwd: config.workspace,
                environment: environment,
                supervised: supervised,
                supervisionRoot: supervisionRoot,
                supervisionDirectory: config.handoffCleanup?.directory
            )
        } catch let pending as JSONRPCStartupCleanupPending {
            throw ACPStartupCleanupPending(process: pending.process)
        } catch {
            throw ACPEventMapper.failure(String(describing: error))
        }

        self.client = transport
        onTransportReady?(transport.rpc)
        let protocolClient = ACPClient(rpc: transport.rpc, managesIncomingRequests: true)
        self.protocolClient = protocolClient
        let clientServices = ACPClientServices(client: protocolClient, configuration: config)
        self.clientServices = clientServices
        let completions = ACPElicitationCompletions()
        self.elicitationCompletions = completions
        self.broker = ACPInteractionBroker(
            instanceID: instanceID, completions: completions,
            emit: { event in
                sink.send(.init(instanceID: instanceID, event: event))
            }
        )

        do {
            self.initializeResult = try Self.performInitialize(client: protocolClient, permissions: clientServices.advertisedPermissions,
                                                               terminalAuthentication: self.terminalAuthentication,
                                                               supportsElicitation: supportsElicitation,
                                                               writeGate: initializeWriteGate)
        } catch {
            transport.crash()
            do {
                try transport.close(timeout: 2)
                try ACPStartupCleanupPending(process: transport).confirm()
            } catch {
                throw ACPStartupCleanupPending(process: transport)
            }
            throw error
        }

        if startPump {
            Thread.detachNewThread { [self] in self.pump() }
        }
    }

    init(configuration: ACPConfiguration, instanceID: UUID, sink: RuntimeEventChannel,
         host: ACPSharedHost, workTools: ACPWorkToolsEndpoint? = nil, deferDisconnectEvents: Bool, isControl: Bool = false,
         sessionSetupTimeout: TimeInterval = ACPConnection.sessionOpenTimeout,
         elicitationTimeout: TimeInterval = ACPInteractionBroker.defaultTimeoutSeconds) throws {
        self.workTools = workTools
        self.configuration = configuration
        self.instanceID = instanceID
        self.sink = sink
        self.deferDisconnectEvents = deferDisconnectEvents
        self.sharedHost = host
        self.isControl = isControl
        self.sessionSetupTimeout = sessionSetupTimeout
        self.elicitationTimeout = elicitationTimeout
        let root = host.root
        client = root.client
        protocolClient = root.protocolClient
        initializeResult = root.initializeResult
        elicitationCompletions = root.elicitationCompletions
        launchEnvironment = root.launchEnvironment
        terminalAuthentication = root.terminalAuthentication
        let services = ACPClientServices(client: root.protocolClient, configuration: configuration,
                                         advertisedPermissions: root.clientServices.advertisedPermissions)
        clientServices = services
        broker = ACPInteractionBroker(instanceID: instanceID, completions: elicitationCompletions, emit: { event in
            sink.send(.init(instanceID: instanceID, event: event))
        })
        try host.attach(self)
    }

    // MARK: - Handshake & Session Lifecycle

    private static func performInitialize(client: ACPClient, permissions: RuntimeACPClientPermissions,
                                          terminalAuthentication: Bool, supportsElicitation: Bool,
                                          writeGate: ACPWriteGate?) throws -> ACPInitializeResult {
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        var capabilities = ACPClientSessionCapabilities(booleanConfiguration: true, plan: true, compaction: true,
                                                        notices: true, subagents: true).adding(to: [
            "fs": [
                "readTextFile": permissions.contains(.readFiles),
                "writeTextFile": permissions.contains(.writeFiles)
            ],
            "terminal": permissions.contains(.terminals),
            "auth": ["terminal": terminalAuthentication],
        ])
        if supportsElicitation {
            capabilities["elicitation"] = ["form": [:] as Record, "url": [:] as Record]
        }

        let response: JSONRPCResponse
        do {
            response = try client.initializeResponse(info: .init(name: "zivvi", title: "Zivvi", version: appVersion),
                                                     capabilities: capabilities, timeout: defaultControlTimeout, writeGate: writeGate)
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            throw ACPEventMapper.failure(String(describing: error))
        }

        if let rpcError = response.error {
            throw ACPEventMapper.failure(from: rpcError)
        }

        guard let record = response.resultRecord,
              let parsed = ACPInitializeResult.parse(record) else {
            throw RuntimeFailure(.protocolError, String(localized: "ACP 初始化响应格式无效。", bundle: #bundle))
        }

        guard parsed.protocolVersion == ACPProtocol.supportedVersion else {
            throw RuntimeFailure(
                .unsupportedVersion,
                String(localized: "当前构建仅支持 ACP v1（protocolVersion: 1），该 Agent 返回的版本不受支持。", bundle: #bundle)
            )
        }

        return parsed
    }

    func openSession() throws -> RuntimeSession {
        do {
            if let sharedHost {
                return try sharedHost.open(self, isNew: configuration.expectedSessionID == nil) {
                    try self.openConfiguredSession()
                }
            }
            return try openConfiguredSession()
        } catch let failure as RuntimeFailure {
            throw workTools?.sanitized(failure) ?? failure
        }
    }

    private func openConfiguredSession() throws -> RuntimeSession {
        if let expectedID = configuration.expectedSessionID {
            if initializeResult.agentCapabilities.loadSession {
                return try loadSession(id: expectedID)
            }
            return try resumeSession(id: expectedID)
        }
        return try createSession()
    }

    var authentication: RuntimeAgentAuthentication {
        .init(methods: initializeResult.authMethods.compactMap { method in
            switch method.type {
            case "agent": return .init(id: method.id, name: method.name, description: method.description)
            case "terminal" where terminalAuthentication: return .init(id: method.id, name: method.name, kind: .terminal, description: method.description)
            default: return nil
            }
        }, canLogout: initializeResult.agentCapabilities.logout, connectionID: instanceID)
    }

    func chooseAuthenticationMethod(after failure: RuntimeFailure) async throws -> RuntimeAgentAuthentication.Method {
        let advertisedMethods = authentication.methods
        let methods = stateLock.withLock {
            connectionEnded || !client.isRunning ? advertisedMethods.filter { $0.kind == .terminal } : advertisedMethods
        }
        let hasTerminal = methods.contains { $0.kind == .terminal }
        guard !methods.isEmpty else { throw failure }
        let token = "local:authenticate:" + UUID().uuidString
        let request = RuntimeInteraction(
            instanceID: instanceID, requestID: token, kind: .select,
            title: String(localized: "选择 ACP Agent 登录方式", bundle: #bundle),
            options: methods.map(\.name), authenticationMethods: methods
        )
        let (answers, continuation) = AsyncStream.makeStream(of: InteractionResponse.self, bufferingPolicy: .bufferingNewest(1))
        let active = stateLock.withLock {
            guard !closing, !disposed, !connectionEnded || hasTerminal else { return false }
            authenticationInteraction = (request, continuation)
            return true
        }
        guard active else { throw CancellationError() }
        emit(.interaction(request))
        let timeout = Task.detached {
            do { try await Task.sleep(for: .seconds(300)); continuation.finish() }
            catch {}
        }
        let selection = await withTaskCancellationHandler {
            var iterator = answers.makeAsyncIterator()
            return await iterator.next()
        } onCancel: { continuation.finish() }
        timeout.cancel()
        stateLock.withLock { authenticationInteraction = nil }
        guard case .value(let id) = selection, let method = methods.first(where: { $0.id.utf8.elementsEqual(id.utf8) }) else {
            emit(.interactionEnded(request.id, .cancelled))
            throw failure
        }
        emit(.interactionEnded(request.id, .answered))
        return method
    }

    func authenticateAgent(methodID: String, writeGate: ACPWriteGate? = nil) async throws {
        try Task.checkCancellation()
        guard isAvailable else {
            throw RuntimeFailure(.connection, String(localized: "连接在启动期间中断。", bundle: #bundle))
        }
        guard authentication.methods.contains(where: { $0.kind == .agent && $0.id.utf8.elementsEqual(methodID.utf8) }) else {
            throw RuntimeFailure(.setup, String(localized: "ACP Agent 不支持此登录方式。", bundle: #bundle))
        }
        var registeredID: JSONRPCID?
        defer {
            if let registeredID {
                stateLock.withLock { _ = pendingAuthenticationIDs.remove(registeredID) }
                finishLinkedRequest(registeredID)
            }
        }
        let response: JSONRPCResponse
        do {
            let rpcID = try sendLinkedRequest(.authenticate(methodID: methodID), writeGate: writeGate) { [self] id in
                registeredID = id
                stateLock.withLock { _ = pendingAuthenticationIDs.insert(id) }
            }
            response = try await client.rpc.awaitResponse(id: rpcID, timeout: 300, notifyPeerOnCancel: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as RuntimeFailure {
            throw failure
        } catch {
            throw ACPEventMapper.failure(String(describing: error))
        }
        do {
            try Self.requireObjectReceipt(response)
        } catch let error as JSONRPCError {
            throw ACPEventMapper.failure(from: error)
        }
    }

    func terminalAuthenticationLaunch(methodID: String) throws -> RuntimeTerminalAuthenticationLaunch {
        try configuration.validateExecutableApproval()
        guard terminalAuthentication,
              let method = initializeResult.authMethods.first(where: {
                  $0.type == "terminal" && $0.id.utf8.elementsEqual(methodID.utf8)
              }),
              method.arguments.allSatisfy({ !$0.utf8.contains(0) }),
              method.environment.allSatisfy({ name, value in
                  !name.isEmpty && !name.contains("=") && !name.utf8.contains(0)
                      && !name.hasPrefix("ZIVVI_") && !value.utf8.contains(0)
              }) else {
            throw RuntimeFailure(.setup, String(localized: "ACP 终端登录配置无效。", bundle: #bundle))
        }
        var environment = launchEnvironment
        environment["TERM"] = "xterm-256color"
        environment.merge(method.environment) { _, override in override }
        return .init(name: method.name, executable: configuration.executable, workingDirectory: configuration.workspace,
                     arguments: configuration.arguments + method.arguments, environment: environment,
                     appendedArguments: method.arguments, environmentOverrides: method.environment)
    }

    func reopenAfterTerminalAuthentication(instanceID: UUID? = nil, deferDisconnectEvents: Bool = false,
                                           initializeWriteGate: ACPWriteGate? = nil) throws -> ACPConnection {
        try Task.checkCancellation()
        if let cleanup = configuration.handoffCleanup {
            guard cleanup.isConfirmed else {
                throw RuntimeFailure(.supervision, String(localized: "终端进程清理未确认。", bundle: #bundle))
            }
            try FileManager.default.removeItem(at: cleanup.directory)
        }
        return try ACPConnection(configuration: configuration, instanceID: instanceID ?? self.instanceID, sink: sink,
                                 precheckedEnvironment: launchEnvironment, terminalAuthentication: terminalAuthentication,
                                 deferDisconnectEvents: deferDisconnectEvents, initializeWriteGate: initializeWriteGate)
    }

    var isAvailable: Bool {
        stateLock.withLock { !closing && !sharedCloseRequested && !disposed && !connectionEnded }
            && client.isRunning && !client.isTransportEnding
    }

    func enableDisconnectEvents() throws {
        let ended = stateLock.withLock {
            guard !closing, !disposed, !connectionEnded else { return true }
            deferDisconnectEvents = false
            return false
        }
        if ended {
            throw RuntimeFailure(.connection, String(localized: "连接在启动期间中断。", bundle: #bundle))
        }
    }

    func respond(_ request: RuntimeInteraction, _ response: InteractionResponse) throws {
        if request.requestID.hasPrefix("local:authenticate:") {
            let continuation = stateLock.withLock { () -> AsyncStream<InteractionResponse>.Continuation? in
                guard authenticationInteraction?.0 == request else { return nil }
                let result = authenticationInteraction?.1
                authenticationInteraction = nil
                return result
            }
            guard let continuation else {
                throw RuntimeFailure(.unsupportedInteraction, String(localized: "该登录请求已结束。", bundle: #bundle))
            }
            continuation.yield(response)
            continuation.finish()
        } else {
            try drainInbound {
                let requestBroker: ACPInteractionBroker
                if let childID = request.subagentID {
                    guard let child = childEndpoint(childID) else {
                        throw RuntimeFailure(.unsupportedInteraction,
                                             String(localized: "交互来自已结束的执行实例。", bundle: #bundle))
                    }
                    if request.elicitation == nil, child.services.confirmedPermissionDirectory() == nil {
                        child.broker.cancelPendingPermissions()
                    }
                    requestBroker = child.broker
                } else {
                    requestBroker = broker
                }
                try requestBroker.respond(request, response)
            }
        }
    }

    func cancelInteractions() {
        stateLock.withLock { authenticationInteraction?.1.finish() }
        broker.cancelAll()
        for child in childEndpoints { child.broker.cancelAll() }
    }

    func sendLinkedRequest(_ call: ACPCall, writeGate: ACPWriteGate? = nil,
                           responseBoundary: JSONRPCResponseBoundary? = nil,
                           register: ((JSONRPCID) throws -> Void)? = nil) throws -> JSONRPCID {
        if let sharedHost {
            return try sharedHost.sendLinkedRequest(from: self, call: call, writeGate: writeGate,
                                                    responseBoundary: responseBoundary, register: register)
        }
        return try protocolClient.start(call, writeGate: writeGate, responseBoundary: responseBoundary, register: register)
    }

    func finishLinkedRequest(_ id: JSONRPCID) {
        sharedHost?.finishLinkedRequest(id)
        broker.cancelLinkedRequests(id)
    }

    func startElicitationAwareRequest(_ call: ACPCall, timeout: TimeInterval, writeGate: ACPWriteGate? = nil,
                                      responseBoundary: JSONRPCResponseBoundary? = nil) throws -> JSONRPCID {
        var registered: JSONRPCID?
        do {
            let id = try sendLinkedRequest(call, writeGate: writeGate, responseBoundary: responseBoundary) { [self] id in
                registered = id
                broker.trackLinkedElicitationBudget(id, responseTimeout: timeout, interactionTimeout: elicitationTimeout)
            }
            broker.beginLinkedResponseWait(id)
            return id
        } catch {
            if let registered { finishLinkedRequest(registered) }
            throw error
        }
    }

    private func sessionSetupRequest(_ call: ACPCall, responseBoundary: JSONRPCResponseBoundary? = nil) throws -> JSONRPCResponse {
        try configuration.validateApprovedAdditionalDirectories()
        let request: JSONRPCID
        do {
            request = try startElicitationAwareRequest(call, timeout: sessionSetupTimeout, responseBoundary: responseBoundary)
        } catch let error as ACPClientError {
            throw RuntimeFailure(.setup, String(localized: "ACP Agent 无法使用指定的会话配置。", bundle: #bundle),
                                 rawDetail: String(describing: error))
        }
        defer { finishLinkedRequest(request) }
        return try client.rpc.waitResponse(id: request, timeout: sessionSetupTimeout) { [broker] in
            broker.linkedResponseDeadline(request)
        }
    }

    private func createSession() throws -> RuntimeSession {
        if sharedHost == nil {
            withInboundDispatch { dedicatedOpeningRouter.beginNewSession(for: instanceID) }
        }
        defer {
            if sharedHost == nil {
                withInboundDispatch { dedicatedOpeningRouter.endNewSession() }
            }
        }
        let response: JSONRPCResponse
        do {
            response = try sessionSetupRequest(
                .newSession(cwd: configuration.workspace.path, mcpServerConfigurations: workTools?.servers ?? [], options: configuration.effectiveSessionSetup),
                responseBoundary: JSONRPCResponseBoundary())
        } catch let failure as RuntimeFailure where failure.kind == .setup {
            throw failure
        } catch ACPClientError.reusedSessionID {
            sharedHost?.markIncompatible()
            throw RuntimeFailure(.protocolError, String(localized: "ACP Agent 返回的会话标识已在此连接上使用。", bundle: #bundle))
        } catch ACPClientError.invalidSessionCreationResult {
            sharedHost?.markUnknownCreation(self)
            throw RuntimeFailure(.protocolError, String(localized: "ACP Agent 未返回有效的会话标识。", bundle: #bundle))
        } catch {
            sharedHost?.markUnknownCreation(self)
            throw ACPEventMapper.failure(String(describing: error))
        }

        if let rpcError = response.error {
            throw ACPEventMapper.failure(from: rpcError)
        }

        guard let record = response.resultRecord,
              let id = record["sessionId"] as? String else {
            sharedHost?.markUnknownCreation(self)
            throw RuntimeFailure(.protocolError, String(localized: "ACP Agent 未返回有效的会话标识。", bundle: #bundle))
        }

        try withInboundDispatch {
            stateLock.withLock {
                sessionID = id
                mergeSessionMetadata(response)
            }
            if let sharedHost {
                try sharedHost.bind(self, sessionID: id, newlyCreated: true)
            } else {
                guard protocolClient.bindRootSession(id) else { throw ACPClientError.restrictedChildSession(id) }
                let early = try dedicatedOpeningRouter.bind(instanceID, sessionID: id, newlyCreated: true)
                handleInboundMessages(early.map(JSONRPCInboundMessage.notification))
            }
            stateLock.withLock { ownedRootSessionID = id }
        }
        sharedSessionMayBeOpen = sharedHost != nil

        try applyInitialModeIfNeeded()
        return sessionSnapshot()
    }

    private func loadSession(id expectedID: String) throws -> RuntimeSession {
        guard initializeResult.agentCapabilities.loadSession else {
            throw RuntimeFailure(
                .setup,
                String(localized: "当前 ACP Agent 不支持恢复已有会话（session/load），请新建会话。", bundle: #bundle)
            )
        }

        let boundary = try beginRecovery(expectedID, replay: true)

        let response: JSONRPCResponse
        do {
            response = try sessionSetupRequest(
                .loadSession(id: expectedID, cwd: configuration.workspace.path, mcpServerConfigurations: workTools?.servers ?? [], options: configuration.effectiveSessionSetup),
                responseBoundary: boundary)
        } catch {
            drainInbound { finishReplay(response: nil) }
            if let failure = error as? RuntimeFailure, failure.kind == .setup {
                sharedSessionMayBeOpen = false
                throw failure
            }
            throw ACPEventMapper.failure(String(describing: error))
        }

        try completeRecovery(response)

        try applyInitialModeIfNeeded()
        return sessionSnapshot()
    }

    private func beginRecovery(_ id: String, replay: Bool) throws -> JSONRPCResponseBoundary {
        try withInboundDispatch {
            if let sharedHost {
                try sharedHost.bind(self, sessionID: id)
                sharedSessionMayBeOpen = true
            }
            guard protocolClient.beginSessionRecovery(id) else { throw ACPClientError.restrictedChildSession(id) }
            let boundary = JSONRPCResponseBoundary()
            mapperLock.withLock {
                pendingReplaySessionID = id
                pendingReplayBoundary = boundary
                recoveryControls = RecoveryControls()
                if replay { mapper.beginHistoryReplay() }
            }
            stateLock.withLock {
                recoveringSessionFailed = false
                sessionID = id
                ownedRootSessionID = id
            }
            emit(.availableCommandsUpdated([]))
            return boundary
        }
    }

    private func completeRecovery(_ response: JSONRPCResponse) throws {
        // Only an explicit rejection confirms that the Agent did not open the session.
        if response.isError { sharedSessionMayBeOpen = false }
        drainInbound { finishReplay(response: response) }
        do {
            try Self.requireObjectReceipt(response)
        } catch let error as JSONRPCError {
            throw ACPEventMapper.failure(from: error)
        }
        if stateLock.withLock({ recoveringSessionFailed }) {
            throw Self.invalidSuccessReceipt
        }
    }

    // The inbound dispatcher serializes publication with the first post-response event.
    private func finishReplay(response: JSONRPCResponse?) {
        let verifiedResponse = response?.resultRecord == nil ? nil : response
        let pending: (String, [HistoryItem]?, [AgentEvent], RecoveryControls)? = mapperLock.withLock {
            guard let id = pendingReplaySessionID else { return nil }
            pendingReplaySessionID = nil
            pendingReplayBoundary = nil
            let controls = recoveryControls
            recoveryControls = RecoveryControls()
            guard verifiedResponse != nil else {
                mapper = ACPEventMapper()
                return (id, nil, [], controls)
            }
            guard mapper.replayingHistory else { return (id, nil, [], controls) }
            var plans: [AgentEvent] = mapper.legacyPlan.map { [.plan($0)] } ?? []
            plans.append(contentsOf: mapper.plans.map(AgentEvent.identifiedPlan))
            return (id, mapper.finishHistoryReplay(), plans, controls)
        }
        guard let (id, replayedItems, plans, controls) = pending else { return }
        guard let response = verifiedResponse else {
            protocolClient.finishSessionRecovery(id, succeeded: false)
            stateLock.withLock { recoveringSessionFailed = true }
            discardRecoveredChildren()
            emit(.subagentsDiscarded)
            return
        }
        protocolClient.finishSessionRecovery(id, succeeded: true)
        stateLock.withLock {
            loadedHistory = replayedItems
            if let config = controls.configuration {
                replaceConfigOptions(config.options, receiveOrder: config.receiveOrder)
            }
            if let mode = controls.mode { replaceLegacyMode(mode.id, receiveOrder: mode.receiveOrder) }
            mergeSessionMetadata(response)
        }
        if let commands = controls.commands { emit(.availableCommandsUpdated(commands)) }
        if let info = controls.sessionInfo { emit(.sessionInfoUpdated(info)) }
        if let replayedItems, !replayedItems.isEmpty { emit(.historyReplayed(replayedItems)) }
        for plan in plans { emit(plan) }
        refreshChildDirectoryScopes()
        for id in childrenInAnnouncementOrder { publishChild(id) }
        for notification in controls.resumeUpdates { handleNotification(notification) }
        if controls.omittedResumeUpdates {
            let title = String(localized: "恢复期间收到的部分 ACP 会话更新超过暂存上限，未显示。", bundle: #bundle)
            emit(.liveNotice(.init(severity: "warning", title: title, detail: nil)))
        }
    }

    func takeLoadedHistory() -> [HistoryItem]? {
        stateLock.withLock {
            let items = loadedHistory
            loadedHistory = nil
            return items
        }
    }

    private func resumeSession(id: String) throws -> RuntimeSession {
        guard initializeResult.agentCapabilities.sessions.contains("resume") else {
            throw RuntimeFailure(.setup, String(localized: "当前 ACP Agent 不支持恢复已有会话（session/load），请新建会话。", bundle: #bundle))
        }
        let boundary = try beginRecovery(id, replay: false)
        let response: JSONRPCResponse
        do {
            response = try sessionSetupRequest(
                .resumeSession(id: id, cwd: configuration.workspace.path, mcpServerConfigurations: workTools?.servers ?? [], options: configuration.effectiveSessionSetup),
                responseBoundary: boundary)
        } catch {
            drainInbound { finishReplay(response: nil) }
            if let failure = error as? RuntimeFailure, failure.kind == .setup { sharedSessionMayBeOpen = false }
            throw error
        }
        try completeRecovery(response)
        emit(.notice(String(localized: "已恢复 ACP 会话。历史记录可能不完整。", bundle: #bundle)))
        try applyInitialModeIfNeeded()
        return sessionSnapshot()
    }

    func controlRequest(_ method: String, params: Record? = nil, timeout: Double = defaultControlTimeout) throws -> Record {
        let response = try protocolClient.request(.init(method: method, params: params), timeout: timeout)
        if let error = response.error { throw ACPEventMapper.failure(from: error) }
        return response.resultRecord ?? [:]
    }

    private func applyInitialModeIfNeeded() throws {
        guard let targetMode = configuration.initialModeID else { return }
        let current = stateLock.withLock { metadata }
        guard !ACPJSON.sameID(current.currentModeID(), targetMode),
              current.availableModesList().contains(where: { $0.id.utf8.elementsEqual(targetMode.utf8) }) else { return }
        _ = try setMode(targetMode)
    }

    // MARK: - Session Snapshot & Configuration

    private func withInboundDispatch<T>(_ body: () throws -> T) rethrows -> T {
        if let sharedHost { return try sharedHost.withInboundDispatch(body) }
        return try inboundDispatchLock.withLock(body)
    }

    private func drainInbound<T>(then read: () throws -> T) rethrows -> T {
        if let sharedHost { return try sharedHost.drainInbound(then: read) }
        return try inboundDispatchLock.withLock {
            handleInboundMessages(client.rpc.drainInbound().messages)
            return try read()
        }
    }

    // The caller holds stateLock while applying session configuration.
    private func mergeSessionMetadata(_ response: JSONRPCResponse) {
        guard let result = response.resultRecord else { return }
        if let options = ACPSessionConfigOption.parseList(result["configOptions"]) {
            replaceConfigOptions(options, receiveOrder: response.receiveOrder)
        }
        if let modes = ACPSessionModeState.parseSetupResult(result) {
            replaceLegacyMode(modes.currentModeID, modes: modes.availableModes, receiveOrder: response.receiveOrder)
        }
    }

    private func replaceConfigOptions(_ options: [ACPSessionConfigOption], receiveOrder: Int) {
        guard receiveOrder >= configOptionsReceiveOrder else { return }
        if configOptionsReceiveOrder == 0 || metadata.configOptions != options { configurationRevision += 1 }
        configOptionsReceiveOrder = receiveOrder
        metadata.configOptions = options
    }

    @discardableResult
    private func replaceLegacyMode(_ id: String, modes: [ACPSessionMode]? = nil, receiveOrder: Int) -> Bool {
        guard receiveOrder >= legacyModeReceiveOrder else { return false }
        legacyModeReceiveOrder = receiveOrder
        let changed = !ACPJSON.sameID(metadata.legacyModeID, id) || modes.map { $0 != metadata.legacyModes } == true
        metadata.legacyModeID = id
        if let modes { metadata.legacyModes = modes }
        guard changed, metadata.configOptions == nil else { return false }
        configurationRevision += 1
        return true
    }

    func sessionSnapshot() -> RuntimeSession { sessionSnapshotWithMetadata().session }

    private func sessionSnapshotWithMetadata() -> (session: RuntimeSession, metadata: ACPSessionMetadata) {
        let (id, currentMetadata, revision) = stateLock.withLock { (sessionID ?? "", metadata, configurationRevision) }
        let models = currentMetadata.availableRuntimeModels(defaultProvider: defaultProvider)
        let thinkingLevels = currentMetadata.availableThinkingLevels()
        let modes = currentMetadata.availableModesList()
        var capabilities: Set<RuntimeCapability> = [.streaming, .tools, .interruption, .usageReporting]
        if initializeResult.agentCapabilities.canRestoreSession {
            capabilities.insert(.sessionResume)
        }
        if initializeResult.agentCapabilities.sessions.contains("delete") {
            capabilities.insert(.sessionDelete)
        }
        if !models.isEmpty || !thinkingLevels.isEmpty {
            capabilities.insert(.modelConfiguration)
        }
        if !modes.isEmpty {
            capabilities.insert(.modeSelection)
        }

        let currentModelID = currentMetadata.currentModelID()
        let displayModel = currentMetadata.currentModelDisplayName(
            fallback: String(localized: "默认模型", bundle: #bundle)
        )
        let session = RuntimeSession(
            id: id,
            model: displayModel,
            thinking: currentMetadata.currentThinkingLevel(),
            capabilities: capabilities,
            file: nil,
            provider: currentModelID == nil ? nil : defaultProvider,
            modelID: currentModelID,
            runtimeID: configuration.runtimeID,
            modeID: currentMetadata.currentModeID(),
            availableModes: modes,
            resumable: initializeResult.agentCapabilities.canRestoreSession,
            replaysHistory: initializeResult.agentCapabilities.loadSession,
            configurationRevision: revision,
            additionalConfigurationOptions: currentMetadata.additionalConfigurationOptions
        )
        return (session, currentMetadata)
    }

    func configurationOptions() -> RuntimeConfigurationOptions {
        let currentMetadata = stateLock.withLock { metadata }
        return RuntimeConfigurationOptions(
            models: currentMetadata.availableRuntimeModels(defaultProvider: defaultProvider),
            thinkingLevels: currentMetadata.availableThinkingLevels(),
            modelSelectionDeclared: currentMetadata.configOption(category: "model") != nil,
            modeCount: currentMetadata.configOption(category: "mode").map { $0.options.count }
        )
    }

    func availableModels() -> [RuntimeModel] {
        stateLock.withLock { metadata.availableRuntimeModels(defaultProvider: defaultProvider) }
    }

    func thinkingLevels(forModelID modelID: String? = nil) throws -> [String] {
        try stateLock.withLock {
            if let modelID, !ACPJSON.sameID(metadata.currentModelID(), modelID) {
                throw ACPEventMapper.failure("ACP protocol response did not confirm the selected model")
            }
            return metadata.availableThinkingLevels()
        }
    }

    func usage() -> RuntimeUsage {
        let id = stateLock.withLock { sessionID ?? "" }
        let (snapshot, promptUsage) = mapperLock.withLock { (mapper.latestUsage, latestPromptUsage) }
        return ACPEventMapper.runtimeUsage(sessionID: id, snapshot: snapshot, promptUsage: promptUsage)
    }

    func configure(_ selection: RuntimeSelection) throws -> RuntimeSession {
        try requireIdleForConfiguration()
        let (id, before) = drainInbound { stateLock.withLock { (sessionID, metadata) } }
        guard let id else {
            throw RuntimeFailure(.connection, String(localized: "尚未建立 ACP 会话。", bundle: #bundle))
        }

        let expectedModelID = selection.modelID
        let expectedThinking = selection.thinking
        let modelChanged = !ACPJSON.sameID(before.currentModelID(), expectedModelID)
        if modelChanged {
            try applyModel(sessionID: id, modelID: selection.modelID)
        }

        if let thinking = expectedThinking {
            let current = drainInbound { stateLock.withLock { metadata } }
            guard ACPJSON.sameID(current.currentModelID(), expectedModelID) else {
                throw ACPEventMapper.failure("ACP protocol response did not confirm the selected model")
            }
            guard let thoughtOption = current.configOption(category: "thought_level") else {
                throw RuntimeFailure(.setup, String(localized: "当前 ACP Agent 不支持推理强度配置。", bundle: #bundle))
            }
            guard thoughtOption.options.contains(where: { $0.value.utf8.elementsEqual(thinking.utf8) }) else {
                throw RuntimeFailure(.setup, String(localized: "该模型不支持所选推理强度，请重新选择。", bundle: #bundle))
            }
            try applyConfigOption(sessionID: id, configID: thoughtOption.id, value: thinking)
        }

        let updated = drainInbound { sessionSnapshot() }
        guard ACPJSON.sameID(updated.modelID, expectedModelID),
              (expectedThinking == nil || ACPJSON.sameID(updated.thinking, expectedThinking)) else {
            throw ACPEventMapper.failure("ACP protocol response did not confirm the selected model or thinking level")
        }
        emit(.sessionUpdated(updated))
        return updated
    }

    func setMode(_ modeID: String) throws -> RuntimeSession {
        try requireIdleForConfiguration()
        let (id, current) = stateLock.withLock { (sessionID, metadata) }
        guard let id else {
            throw RuntimeFailure(.connection, String(localized: "尚未建立 ACP 会话。", bundle: #bundle))
        }
        guard current.availableModesList().contains(where: { $0.id.utf8.elementsEqual(modeID.utf8) }) else {
            throw RuntimeFailure(.setup, String(localized: "无效的执行模式。", bundle: #bundle))
        }
        if let option = current.configOption(category: "mode") {
            try applyConfigOption(sessionID: id, configID: option.id, value: modeID)
        } else {
            let response: JSONRPCResponse
            do {
                response = try protocolClient.request(.setMode(sessionID: id, modeID: modeID), timeout: Self.defaultControlTimeout)
            } catch {
                throw ACPEventMapper.failure(String(describing: error))
            }
            if let error = response.error { throw ACPEventMapper.failure(from: error) }
            guard response.resultRecord != nil else {
                throw ACPEventMapper.failure("Malformed session/set_mode response: expected result object")
            }
            let updated = drainInbound {
                _ = stateLock.withLock { replaceLegacyMode(modeID, receiveOrder: response.receiveOrder) }
                return sessionSnapshot()
            }
            emit(.sessionUpdated(updated))
            return updated
        }

        let updated = drainInbound { sessionSnapshot() }
        if !ACPJSON.sameID(updated.modeID, modeID),
           updated.availableModes.contains(where: { $0.id.utf8.elementsEqual(modeID.utf8) }) {
            throw ACPEventMapper.failure("ACP protocol response did not confirm the selected mode")
        }
        emit(.sessionUpdated(updated))
        return updated
    }

    private func applyModel(sessionID: String, modelID: String) throws {
        let option = stateLock.withLock { metadata.configOption(category: "model") }
        guard let option, option.options.contains(where: { $0.value.utf8.elementsEqual(modelID.utf8) }) else {
            throw RuntimeFailure(.setup, String(localized: "当前 ACP Agent 不支持模型配置。", bundle: #bundle))
        }
        try applyConfigOption(sessionID: sessionID, configID: option.id, value: modelID)
    }

    func setBooleanOption(_ configID: String, value: Bool) throws -> RuntimeSession {
        let (id, option) = stateLock.withLock {
            (sessionID, metadata.booleanOptions.first { $0.id.utf8.elementsEqual(configID.utf8) })
        }
        guard let id, let option else {
            throw RuntimeFailure(.setup, String(localized: "此会话配置已不可用。", bundle: #bundle))
        }
        if option.value != value {
            try applyConfigOption(.setConfigOption(sessionID: id, configID: configID, value: value))
        }
        let updated = drainInbound { sessionSnapshot() }
        emit(.sessionUpdated(updated))
        return updated
    }

    func setSelectOption(_ configID: String, value: String) throws -> RuntimeSession {
        let (id, option) = drainInbound {
            stateLock.withLock { (sessionID, metadata.additionalSelectOption(id: configID)) }
        }
        guard let id, let option, option.options.contains(where: { ACPJSON.sameID($0.value, value) }) else {
            throw RuntimeFailure(.setup, String(localized: "此会话配置已不可用。", bundle: #bundle))
        }
        if !ACPJSON.sameID(option.currentValue, value) {
            try applyConfigOption(sessionID: id, configID: configID, value: value)
        }
        let (updated, latest) = drainInbound { sessionSnapshotWithMetadata() }
        emit(.sessionUpdated(updated))
        let confirmed = latest.configOptions?.first { ACPJSON.sameID($0.id, configID) }
        guard case .select(let retained)? = confirmed,
              ACPJSON.sameID(retained.currentValue, value),
              retained.options.contains(where: { ACPJSON.sameID($0.value, value) }) else {
            throw RuntimeFailure(.setup, String(localized: "ACP Agent 未确认所选配置。请检查当前值后重试。", bundle: #bundle))
        }
        return updated
    }

    private func applyConfigOption(sessionID: String, configID: String, value: String) throws {
        try applyConfigOption(.setConfigOption(sessionID: sessionID, configID: configID, value: value))
    }

    private func applyConfigOption(_ call: ACPCall) throws {
        let response: JSONRPCResponse
        do {
            response = try protocolClient.request(call, timeout: Self.defaultControlTimeout)
        } catch {
            throw ACPEventMapper.failure(String(describing: error))
        }
        if let rpcError = response.error {
            throw ACPEventMapper.failure(from: rpcError)
        }
        guard let options = ACPSessionConfigOption.parseList(response.resultRecord?["configOptions"]) else {
            throw ACPEventMapper.failure("Malformed session/set_config_option response: expected configOptions")
        }
        stateLock.withLock { replaceConfigOptions(options, receiveOrder: response.receiveOrder) }
    }

    private func requireIdleForConfiguration() throws {
        let active: Bool = turnCondition.withLock { activePromptID != nil }
        guard !active else {
            throw RuntimeFailure(.setup, String(localized: "运行期间不能修改模型配置。", bundle: #bundle))
        }
    }

    // MARK: - Prompt Execution & Cancellation

    func send(_ prompt: UserPrompt) throws -> PromptDisposition {
        let id = stateLock.withLock { sessionID }
        guard let id else {
            throw RuntimeFailure(.connection, String(localized: "尚未建立 ACP 会话。", bundle: #bundle))
        }

        let blocks = Self.buildTypedPromptBlocks(
            prompt: prompt,
            supportsImage: initializeResult.agentCapabilities.promptCapabilities.image
        )
        let promptID = prompt.id
        let isHandoff = prompt.handoffContext != nil
        drainInbound {
            if turnCondition.withLock({ activePromptID == nil }),
               case let previous = mapperLock.withLock({ mapper.finishBackgroundOutput() }), !previous.isEmpty {
                emit(.backgroundOutput(previous))
            }
        }
        let requestID = try issuePrompt(sessionID: id, blocks: blocks, promptID: promptID, isHandoff: isHandoff)

        client.rpc.onResponse(id: requestID) { [weak self] result in
            self?.handlePromptResponse(requestID: requestID, promptID: promptID, isHandoff: isHandoff, result: result)
        }

        return isHandoff ? .awaitingAcceptance : .started
    }

    private func issuePrompt(sessionID: String, blocks: [ACPContentBlock], promptID: UUID, isHandoff: Bool) throws -> JSONRPCID {
        try turnCondition.withLock {
            guard activePromptID == nil, stoppingPromptID == nil else {
                throw RuntimeFailure(.setup, String(localized: "当前 ACP 会话正在运行，不支持并发排队发送。", bundle: #bundle))
            }
            let requestID: JSONRPCID
            let boundary = JSONRPCResponseBoundary()
            do {
                guard !client.rpc.isTransportEnding,
                      stateLock.withLock({ !closing && !sharedCloseRequested && !disposed && !connectionEnded }) else {
                    throw RuntimeFailure(.setup, String(localized: "尚未建立 ACP 会话。", bundle: #bundle))
                }
                requestID = try protocolClient.start(.prompt(sessionID: sessionID, contentBlocks: blocks),
                                                   writeGate: sharedHost.map { host in { try host.admitRequest($0) } },
                                                   responseBoundary: boundary)
            } catch let failure as RuntimeFailure {
                throw failure
            } catch {
                throw ACPEventMapper.failure(String(describing: error))
            }
            activePromptID = requestID
            promptBoundary = (boundary, promptID, isHandoff)
            unconfirmedPromptID = isHandoff ? nil : promptID
            emit(.phase(.running))
            emit(.runStarted)
            return requestID
        }
    }

    private func takeUnconfirmedPrompt(requestID: JSONRPCID? = nil) -> UUID? {
        turnCondition.withLock {
            guard requestID == nil || activePromptID == requestID else { return nil }
            defer { unconfirmedPromptID = nil }
            return unconfirmedPromptID
        }
    }

    static func buildPromptBlocks(prompt: UserPrompt, supportsImage: Bool) -> [Record] {
        buildTypedPromptBlocks(prompt: prompt, supportsImage: supportsImage).map(\.record)
    }

    private static func buildTypedPromptBlocks(prompt: UserPrompt, supportsImage: Bool) -> [ACPContentBlock] {
        var fallbackPaths: [String] = []
        var attachments: [ACPContentBlock] = []
        for file in prompt.files {
            if supportsImage, let image = typedImageBlock(file) {
                attachments.append(image)
            } else {
                fallbackPaths.append(file.path.debugDescription)
                if let link = ACPContentBlock.resourceLink(uri: file.absoluteString, name: file.lastPathComponent) {
                    attachments.append(link)
                }
            }
        }

        var text = prompt.messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fallbackPaths.isEmpty {
            let prefix = text.isEmpty ? "请查看以下文件。" : text
            text = "\(prefix)\n\n本地文件引用（按需读取）\n\(fallbackPaths.joined(separator: "\n"))"
        } else if text.isEmpty && !attachments.isEmpty {
            text = "请查看以下图片。"
        }
        return (text.isEmpty ? [] : [.text(text)]) + attachments
    }

    static func encodeImageBlock(_ url: URL) -> Record? { typedImageBlock(url)?.record }

    private static func typedImageBlock(_ url: URL) -> ACPContentBlock? {
        guard let mimeType = RuntimeACPInlineImage.mimeType(for: url),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let fileSize = values.fileSize,
              fileSize > 0, fileSize <= ACPJSON.maximumImageBytes,
              let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= ACPJSON.maximumImageBytes else {
            return nil
        }
        return .image(data, mimeType: mimeType)
    }

    private func handlePromptResponse(requestID: JSONRPCID, promptID: UUID, isHandoff: Bool, result: Result<JSONRPCResponse, Error>) {
        // Serialize with the inbound pump so all session/update frames emitted before
        // the prompt response are processed before turn settlement.
        if let sharedHost {
            sharedHost.drainInbound {
                settlePrompt(requestID: requestID, promptID: promptID, isHandoff: isHandoff, result: result)
            }
        } else {
            inboundDispatchLock.withLock {
                handleInboundMessages(client.rpc.drainInbound().messages)
                settlePrompt(requestID: requestID, promptID: promptID, isHandoff: isHandoff, result: result)
            }
        }
    }

    func ownsPromptRequest(_ id: JSONRPCID) -> Bool {
        turnCondition.withLock { activePromptID == id }
    }

    private func settlePrompt(requestID: JSONRPCID, promptID: UUID, isHandoff: Bool, result: Result<JSONRPCResponse, Error>) {
        guard ownsPromptRequest(requestID) else { return }
        let shouldEmit = stateLock.withLock {
            guard !disposed else { return false }
            if !closing && !sharedCloseRequested { return true }
            guard case .success(let response) = result else { return false }
            return isBeforeCloseReceipt(response.receiveOrder)
        }
        var finalEvents: [AgentEvent] = []
        defer {
            turnCondition.withLock {
                if activePromptID == requestID {
                    promptBoundary = nil
                    activePromptID = nil
                    unconfirmedPromptID = nil
                }
                // Keep new prompt admission behind publication of this round's final state.
                for event in finalEvents { emit(event) }
                turnCondition.broadcast()
            }
        }
        guard shouldEmit else { return }

        broker.cancelAll(reason: .cancelled, send: !client.rpc.isTransportEnding)
        if case .success = result {
            let confirmedStop = turnCondition.withLock {
                guard stoppingPromptID == requestID else { return false }
                stoppingPromptID = nil
                return true
            }
            if confirmedStop { resumeInteractionsIfOpen() }
        }

        func reportAcceptance(_ acceptance: RuntimePromptAcceptance) {
            if isHandoff { emit(.promptAcceptance(promptID, acceptance)) }
        }

        switch result {
        case .failure(let error):
            reportAcceptance(.unknown)
            let failure = (error as? RuntimeFailure) ?? ACPEventMapper.failure(String(describing: error))
            let hasUnconfirmedStop = turnCondition.withLock { stoppingPromptID == requestID }
            let outcome = hasUnconfirmedStop && !failure.kind.leavesTurnOutcomeUnknown ? Self.unconfirmedStop : failure
            finalEvents = mapperLock.withLock { mapper.finishTurnWithError(outcome) }

        case .success(let response):
            if let rpcError = response.error {
                let rejected = [-32600, -32601, -32602].contains(rpcError.code)
                reportAcceptance(rejected ? .rejected : .unknown)
                if rejected, let ordinaryPromptID = takeUnconfirmedPrompt(requestID: requestID) {
                    emit(.promptAcceptance(ordinaryPromptID, .rejected))
                }
                let data = rpcError.dataObject as? JSONRecord
                let message = rpcError.message
                let primaryMessage = message.range(of: "Request echo:", options: .caseInsensitive)
                    .map { String(message[..<$0.lowerBound]) } ?? message
                let lengthRejection = rpcError.code == ACPProtocol.ErrorCode.authRequired ? nil :
                    (RuntimeFailure.promptLengthRejection(data?["code"] as? String)
                     ?? RuntimeFailure.promptLengthRejection(primaryMessage))
                let failure: RuntimeFailure
                if let lengthRejection {
                    failure = rejected ? lengthRejection : .init(.outcomeUnknown, String(localized:
                        "运行时报告请求超出输入长度限制。请先核实送达，再缩短内容。", bundle: #bundle))
                } else if rpcError.code == ACPProtocol.ErrorCode.internalError,
                          primaryMessage.range(of: "EPROTO: The TLS handshake failed", options: .caseInsensitive) != nil {
                    // The Agent returned a terminal response for the model request over the live ACP channel.
                    failure = .init(.model, String(localized:
                        "模型服务 TLS 握手失败。请检查 Agent 的服务地址和代理设置后再试。", bundle: #bundle), rawDetail: primaryMessage)
                } else {
                    failure = ACPEventMapper.failure(from: rpcError)
                }
                finalEvents = mapperLock.withLock { mapper.finishTurnWithError(failure) }
                return
            }

            guard let record = response.resultRecord,
                  let parsed = ACPPromptResponse.parse(record) else {
                reportAcceptance(.unknown)
                let failure = RuntimeFailure(.protocolError, String(localized: "ACP 回合结束响应格式无效。", bundle: #bundle))
                finalEvents = mapperLock.withLock { mapper.finishTurnWithError(failure) }
                return
            }

            reportAcceptance(.accepted)
            if parsed.stopReason != .cancelled, let ordinaryPromptID = takeUnconfirmedPrompt(requestID: requestID) {
                emit(.promptConfirmed(ordinaryPromptID))
            }
            if let usage = parsed.usage {
                mapperLock.withLock { latestPromptUsage = usage }
                emit(.usageUpdated(self.usage()))
            }

            finalEvents = mapperLock.withLock { mapper.finishTurn(stopReason: parsed.stopReason) }
        }
    }

    func stop() throws {
        let requestedTurn = turnCondition.withLock { activePromptID }
        let target: JSONRPCID?
        do {
            target = try drainInbound {
                // The response callback may still be queued after its wire receipt.
                if let pending = turnCondition.withLock({ promptBoundary }),
                   let response = pending.scope.observedResponse {
                    settlePrompt(requestID: response.id, promptID: pending.promptID, isHandoff: pending.isHandoff,
                                 result: .success(response))
                }
                return try turnCondition.withLock {
                    guard !client.rpc.isTransportEnding,
                          let id = stateLock.withLock({
                              closing || sharedCloseRequested || disposed || connectionEnded ? nil : sessionID
                          }) else {
                        throw RuntimeFailure(.connection, String(localized: "尚未建立 ACP 会话。", bundle: #bundle))
                    }
                    let active = activePromptID
                    guard active == requestedTurn else { return requestedTurn }
                    if let active, stoppingPromptID == active { return active }
                    stoppingPromptID = active
                    broker.pause()
                    defer {
                        broker.cancelAll(reason: .cancelled, send: !client.rpc.isTransportEnding)
                        if active == nil { resumeInteractionsIfOpen() }
                    }
                    if active != nil { emit(.phase(.stopping)) }
                    try protocolClient.cancelPrompt(sessionID: id)
                    let interruptions = mapperLock.withLock { mapper.interruptRunningTools() }
                    if active != nil {
                        for event in interruptions { emit(event) }
                    } else if !interruptions.isEmpty {
                        emit(.backgroundOutput(interruptions))
                    }
                    return active
                }
            }
        } catch let failure as RuntimeFailure {
            throw failure
        } catch {
            throw ACPEventMapper.failure(String(describing: error))
        }

        guard let target else { return }
        let deadline = Date().addingTimeInterval(max(0.1, configuration.cancelTimeoutSeconds))
        let settled = turnCondition.withLock {
            while activePromptID == target && Date() < deadline {
                if stateLock.withLock({ closing || sharedCloseRequested || disposed || connectionEnded }) { return false }
                turnCondition.wait(until: deadline)
            }
            return activePromptID != target && stoppingPromptID != target &&
                stateLock.withLock { !closing && !sharedCloseRequested && !disposed && !connectionEnded }
        }
        guard settled else { throw Self.unconfirmedStop }
    }

    private static var unconfirmedStop: RuntimeFailure {
        .init(.outcomeUnknown, String(localized: "任务尚未确认停止，请强制结束受管进程。", bundle: #bundle))
    }

    // Call under inbound dispatch so close cannot race broker recovery.
    private func resumeInteractionsIfOpen() {
        guard !client.rpc.isTransportEnding else { return }
        stateLock.withLock {
            guard !closing, !sharedCloseRequested, !disposed, !connectionEnded else { return }
            broker.resume()
        }
    }

    func close(force: Bool, notify: Bool = true) throws {
        workTools?.revoke()
        closeLock.lock()
        defer { closeLock.unlock() }
        guard !stateLock.withLock({ disposed }) else { return }
        if let sharedHost {
            try closeShared(on: sharedHost, force: force, notify: notify)
            return
        }
        let target = stateLock.withLock { sessionID }
        let boundary = !force && target != nil && initializeResult.agentCapabilities.sessions.contains("close")
            ? JSONRPCResponseBoundary() : nil
        withInboundDispatch {
            stateLock.withLock {
                closing = true
                closeResponseBoundary = boundary
                authenticationInteraction?.1.finish()
            }
        }
        broker.pause()
        broker.cancelAll(reason: .disconnected, send: !force)
        closeChildInteractions(send: !force)
        turnCondition.withLock { turnCondition.broadcast() }
        if force {
            client.crash()
        } else if let boundary, let target {
            _ = try? Self.sessionMutationReceipt(requestClose(target, boundary: boundary, timeout: 2))
            finishCloseNotifications()
        }
        let childTerminalsClosed = closeChildTerminals()
        let rootTerminalsClosed = clientServices.close()
        withInboundDispatch { refreshEmbeddedTerminalOutput(force: true) }
        do {
            try client.close()
            if client.supervisionStatusURL != nil {
                guard client.supervisionStatus["state"] as? String == "clean" else {
                    throw RuntimeFailure(.supervision, String(localized: "工具进程清理未确认。", bundle: #bundle))
                }
            }
            guard childTerminalsClosed, rootTerminalsClosed, configuration.handoffCleanup?.isConfirmed != false else {
                throw RuntimeFailure(.supervision, String(localized: "终端进程清理未确认。", bundle: #bundle))
            }
            invalidateChildControl()
            stateLock.withLock { disposed = true }
            discardPromptState()
            if notify { emit(.disconnected(cleanupConfirmed: true)) }
        } catch let failure as RuntimeFailure {
            stateLock.withLock { closing = false }
            throw failure
        } catch {
            stateLock.withLock { closing = false }
            throw ACPEventMapper.failure(String(describing: error))
        }
    }

    private func closeShared(on host: ACPSharedHost, force: Bool, notify: Bool) throws {
        let send = !force && host.isRunning
        let target = stateLock.withLock { sessionID }
        let boundary = !force && sharedSessionMayBeOpen && !sharedSessionClosed && target != nil
            ? JSONRPCResponseBoundary() : nil
        host.withInboundDispatch {
            stateLock.withLock {
                closing = true
                sharedCloseRequested = true
                closeResponseBoundary = boundary
                authenticationInteraction?.1.finish()
            }
            broker.pause()
            broker.cancelAll(reason: .disconnected, send: send)
            closeChildInteractions(send: send)
            if send {
                clientServices.cancelPendingTerminalWaits()
                for child in childEndpoints { child.services.cancelPendingTerminalWaits() }
            }
        }
        defer { stateLock.withLock { closing = false } }
        let remoteClose = Result<Void, Error> {
            if force {
                try host.shutdown(force: true)
            } else if host.hasUnknownCreation(for: self) {
                throw RuntimeFailure(.outcomeUnknown, String(localized: "ACP 会话创建结果待核实。", bundle: #bundle))
            } else if let boundary, let target {
                try releaseSharedSession(target, on: host, boundary: boundary)
            } else if !isControl, !host.isRunning || client.isTransportEnding {
                try confirmEndedHost(host)
            }
        }
        if boundary != nil { finishCloseNotifications() }
        let childTerminalsClosed = closeChildTerminals()
        let rootTerminalsClosed = clientServices.close()
        host.withInboundDispatch {
            refreshEmbeddedTerminalOutput(force: true)
            invalidateChildControl()
        }
        try remoteClose.get()
        guard rootTerminalsClosed, childTerminalsClosed else {
            throw RuntimeFailure(.supervision, String(localized: "终端进程清理未确认。", bundle: #bundle))
        }
        if sharedSessionClosed || !sharedSessionMayBeOpen { try configuration.handoffCleanup?.recordSharedSessionClose() }
        guard configuration.handoffCleanup?.isConfirmed != false else {
            throw RuntimeFailure(.supervision, String(localized: "终端进程清理未确认。", bundle: #bundle))
        }
        stateLock.withLock { disposed = true }
        discardPromptState()
        host.withInboundDispatch { host.detach(self) }
        if notify { emit(.disconnected(cleanupConfirmed: true)) }
    }

    private func discardPromptState() {
        turnCondition.withLock {
            activePromptID = nil
            stoppingPromptID = nil
            promptBoundary = nil
            unconfirmedPromptID = nil
            turnCondition.broadcast()
        }
    }

    private func requestClose(_ id: String, boundary: JSONRPCResponseBoundary, timeout: Double) throws -> JSONRPCResponse {
        // Host-driven projection keeps child display state available until the
        // inbound dispatcher has processed every frame before the close receipt.
        let request = try protocolClient.start(.closeSession(id: id), responseBoundary: boundary)
        return try client.rpc.waitResponse(id: request, timeout: timeout)
    }

    private func finishCloseNotifications() {
        drainInbound {
            // A response without a following update still belongs ahead of
            // close if the reader observed it before the close receipt.
            if let pending = turnCondition.withLock({ promptBoundary }),
               let response = pending.scope.observedResponse {
                settlePrompt(requestID: response.id, promptID: pending.promptID, isHandoff: pending.isHandoff,
                             result: .success(response))
            }
            stateLock.withLock { closeResponseBoundary = nil }
        }
    }

    // The caller holds stateLock.
    private func isBeforeCloseReceipt(_ receiveOrder: Int) -> Bool {
        guard let boundary = closeResponseBoundary else { return false }
        return boundary.observedResponse.map { receiveOrder < $0.receiveOrder } ?? true
    }

    private func releaseSharedSession(_ id: String, on host: ACPSharedHost, boundary: JSONRPCResponseBoundary) throws {
        guard host.isRunning, !client.isTransportEnding else { return try confirmEndedHost(host) }
        let response: JSONRPCResponse
        do {
            response = try requestClose(id, boundary: boundary, timeout: 5)
        } catch {
            guard client.isTransportEnding || !host.isRunning else { throw error }
            return try confirmEndedHost(host)
        }
        do {
            _ = try Self.sessionMutationReceipt(response)
        } catch let error as JSONRPCError {
            if error.code == -32601 { host.markIncompatible() }
            throw ACPEventMapper.failure(from: error)
        }
        sharedSessionClosed = true
    }

    private func confirmEndedHost(_ host: ACPSharedHost) throws {
        // EOF can reach a response waiter before the host's pump has finished cleanup.
        // The host rechecks all endpoints together. This close also checks its own terminals below.
        try? host.shutdown(force: false)
        try host.confirmCleanup()
    }

    static func requireObjectReceipt(_ response: JSONRPCResponse) throws {
        if let error = response.error { throw error }
        guard response.resultRecord != nil else { throw invalidSuccessReceipt }
    }

    static var invalidSuccessReceipt: RuntimeFailure {
        .init(.protocolError, String(localized: "ACP Agent 响应格式无效。", bundle: #bundle))
    }

    static func sessionMutationReceipt(_ response: JSONRPCResponse) throws -> ACPSessionMutationReceipt {
        do {
            return try ACPSessionMutationReceipt.decode(response)
        } catch ACPClientError.invalidSessionMutationResult {
            throw invalidSuccessReceipt
        }
    }

    func revokeWorkTools() { workTools?.revoke() }

    func sharedConnectionEnded(clean: Bool, failed: Bool) -> Bool {
        workTools?.revoke()
        let first = stateLock.withLock {
            let first = !connectionEnded && !disposed
            connectionEnded = true
            if first { authenticationInteraction?.1.finish() }
            return first
        }
        if first {
            broker.cancelAll(reason: .disconnected, send: false)
            closeChildInteractions(send: false)
            discardPromptState()
        }
        let childTerminalsClean = closeChildTerminals()
        let rootTerminalsClean = clientServices.close()
        withInboundDispatch {
            refreshEmbeddedTerminalOutput(force: true)
            if first { invalidateChildControl() }
        }
        let terminalsClean = rootTerminalsClean && childTerminalsClean
        let confirmed = clean && terminalsClean && configuration.handoffCleanup?.isConfirmed != false
        let notification = stateLock.withLock { () -> (failure: Bool, disconnected: Bool) in
            let becameConfirmed = confirmed && !sharedDisconnectConfirmed
            sharedDisconnectConfirmed = confirmed
            guard !disposed, !deferDisconnectEvents else { return (false, false) }
            return (first && !closing && (!isControl || failed || !confirmed), first || becameConfirmed)
        }
        if notification.failure {
            emit(.failure(.init(failed ? .protocolError : .connection, confirmed
                                ? String(localized: "ACP 运行时连接已中断，受管进程已清理。不会自动重发任务。", bundle: #bundle)
                                : String(localized: "ACP 运行时连接已中断，进程清理尚未确认。", bundle: #bundle))))
        }
        if notification.disconnected { emit(.disconnected(cleanupConfirmed: confirmed)) }
        return confirmed
    }

    func expirePendingInteractions() {
        do { try broker.expire() }
        catch { emit(.failure(ACPEventMapper.failure(String(describing: error)))) }
        for child in childEndpoints { try? child.broker.expire() }
        refreshEmbeddedTerminalOutput()
    }

    // The inbound dispatcher also serializes terminal-driven changes with tool frames.
    private func refreshEmbeddedTerminalOutput(force: Bool = false) {
        let now = ContinuousClock.now
        guard force || lastTerminalProjection.duration(to: now) >= .milliseconds(100) else { return }
        lastTerminalProjection = now
        guard !mapperLock.withLock({ pendingReplaySessionID != nil }) else { return }
        let root = mapperLock.withLock { mapper.refreshEmbeddedTerminals() }
        if !root.isEmpty { emit(.backgroundOutput(root)) }
        for id in childrenInAnnouncementOrder {
            if childEndpoint(id)?.refreshEmbeddedTerminals() == true { publishChild(id) }
        }
    }

    // MARK: - Inbound Pump & Dispatch

    private func emit(_ event: AgentEvent) {
        sink.send(.init(instanceID: instanceID, event: event))
    }

    private func pump() {
        while !stateLock.withLock({ disposed }) {
            // A prompt reply or approval action can dispatch while the transport is idle.
            client.rpc.waitForInboundActivity(timeout: 0.02)
            let observation: (ended: Bool, failed: Bool) = inboundDispatchLock.withLock {
                expirePendingInteractions()
                let batch = client.rpc.drainInbound()
                let stopped = !client.isRunning
                if stopped || batch.ended || batch.failure != nil { revokeWorkTools() }
                handleInboundMessages(batch.messages)
                if batch.ended || batch.failure != nil { return (true, batch.failure != nil) }
                guard stopped else { return (false, false) }
                return (true, client.dispatchFinalInbound(handleInboundMessages))
            }

            if observation.ended {
                let canUseTerminal = authentication.methods.contains { $0.kind == .terminal }
                let shouldNotify = stateLock.withLock { () -> Bool? in
                    guard !closing, !disposed else { return nil }
                    connectionEnded = true
                    if !canUseTerminal { authenticationInteraction?.1.finish() }
                    return !deferDisconnectEvents
                }
                guard let shouldNotify else { continue }
                let until = Date().addingTimeInterval(4)
                while client.isRunning && Date() < until {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                let agentClean: Bool
                if client.supervisionStatusURL != nil {
                    agentClean = client.supervisionStatus["state"] as? String == "clean" && !client.isRunning
                } else {
                    agentClean = !client.isRunning
                }
                broker.cancelAll(reason: .disconnected, send: false)
                closeChildInteractions(send: false)
                let childTerminalsClean = closeChildTerminals()
                let rootTerminalsClean = clientServices.close()
                withInboundDispatch {
                    refreshEmbeddedTerminalOutput(force: true)
                    invalidateChildControl()
                }
                let terminalsClean = rootTerminalsClean && childTerminalsClean
                let clean = agentClean && terminalsClean && configuration.handoffCleanup?.isConfirmed != false
                discardPromptState()
                if shouldNotify {
                    emit(.failure(.init(
                        observation.failed ? .protocolError : .connection,
                        clean
                            ? String(localized: "ACP 运行时连接已中断，受管进程已清理。不会自动重发任务。", bundle: #bundle)
                            : String(localized: "ACP 运行时连接已中断，进程清理尚未确认。", bundle: #bundle)
                    )))
                    emit(.disconnected(cleanupConfirmed: clean))
                }
                return
            }
        }
    }

    func handleInboundMessages(_ messages: [JSONRPCInboundMessage]) {
        for message in messages {
            if let pending = turnCondition.withLock({ promptBoundary }),
               let response = pending.scope.observedResponse, response.receiveOrder < message.receiveOrder {
                settlePrompt(requestID: response.id, promptID: pending.promptID, isHandoff: pending.isHandoff,
                             result: .success(response))
            }
            if let response = mapperLock.withLock({ pendingReplayBoundary })?.observedResponse,
               message.receiveOrder > response.receiveOrder {
                finishReplay(response: response)
            }
            switch message {
            case .notification(let notification):
                if sharedHost == nil, dedicatedOpeningRouter.isOpeningNewSession(for: instanceID),
                   notification.method == ACPProtocol.Method.sessionUpdate {
                    _ = dedicatedOpeningRouter.route(message)
                } else {
                    handleNotification(notification)
                }
            case .request(let request):
                handleAgentRequest(request)
            }
        }
    }

    private func handleNotification(_ notification: JSONRPCNotification) {
        switch notification.method {
        case ACPProtocol.Method.cancelRequest:
            return
        case ACPProtocol.Method.elicitationComplete:
            elicitationCompletions.complete(notification)
            return
        default: break
        }
        guard stateLock.withLock({
                  !disposed && !recoveringSessionFailed
                      && ((!closing && !sharedCloseRequested) || isBeforeCloseReceipt(notification.receiveOrder))
              }),
              notification.method == ACPProtocol.Method.sessionUpdate,
              let targetSessionID = notification.params["sessionId"] as? String,
              let update = notification.params["update"] as? Record else {
            return
        }

        let activeID = stateLock.withLock { sessionID }
        let replay = mapperLock.withLock { (pendingReplaySessionID, mapper.replayingHistory) }
        guard let rootID = replay.0 ?? activeID else { return }
        let isRoot = targetSessionID.utf8.elementsEqual(rootID.utf8)
        let child = isRoot ? nil : childEndpoint(targetSessionID)
        guard isRoot || child != nil else { return }
        if update["sessionUpdate"] as? String == "subagent_update" {
            handleSubagentAnnouncement(notification, update: update, parentID: targetSessionID,
                                       historical: replay.1, duringRecovery: replay.0 != nil)
            return
        }
        if let child {
            if replay.0 != nil, !replay.1, update["sessionUpdate"] as? String == "notice" {
                mapperLock.withLock { recoveryControls.stageResumeUpdate(notification) }
                return
            }
            if !replay.1 {
                child.broker.receiveToolUpdate(update, sessionID: targetSessionID)
            }
            child.update(update, historical: replay.1, sessionInfo: ACPSessionInfoUpdate(notification),
                         knowsSession: protocolClient.knowsToolReference)
            if !replay.1, update["sessionUpdate"] as? String == "notice", let notice = ACPNotice(update) {
                let label = protocolClient.subagentForDisplay(targetSessionID, belongingTo: rootID)?.title ?? targetSessionID
                emit(.liveNotice(.init(severity: notice.severity, title: label + " · " + notice.title, detail: notice.description)))
            }
            if replay.0 == nil { publishChild(targetSessionID) }
            return
        }

        if let sessionInfo = ACPSessionInfoUpdate(notification) {
            let info = ACPJSON.sessionInfoUpdate(sessionInfo)
            guard info.hasChanges else { return }
            if replay.0 != nil {
                mapperLock.withLock {
                    if recoveryControls.sessionInfo == nil {
                        recoveryControls.sessionInfo = info
                    } else {
                        recoveryControls.sessionInfo?.merge(info)
                    }
                }
            } else {
                emit(.sessionInfoUpdated(info))
            }
            return
        }

        if let mode = ACPCurrentModeUpdate(update) {
            if replay.0 != nil {
                mapperLock.withLock { recoveryControls.mode = (mode.currentModeID, notification.receiveOrder) }
            } else if stateLock.withLock({
                replaceLegacyMode(mode.currentModeID, receiveOrder: notification.receiveOrder)
            }) {
                emit(.sessionUpdated(sessionSnapshot()))
            }
            return
        }
        if let update = ACPAvailableCommandsUpdate(update) {
            let commands = update.availableCommands.map {
                RuntimeSlashCommand(name: $0.name, description: $0.description, inputHint: $0.inputHint)
            }
            if replay.0 != nil {
                mapperLock.withLock { recoveryControls.commands = commands }
            } else {
                emit(.availableCommandsUpdated(commands))
            }
            return
        }

        // Buffer live root output until resume succeeds. Recovery controls and child scopes
        // are already staged separately above or in the mapper.
        if replay.0 != nil, !replay.1, update["sessionUpdate"] as? String != "config_option_update" {
            mapperLock.withLock { recoveryControls.stageResumeUpdate(notification) }
            return
        }

        let mapped: (events: [AgentEvent], metadata: ACPEventMapper.MetadataUpdate, replaying: Bool) = mapperLock.withLock {
            let result = mapper.mapSessionUpdate(update, knowsSession: protocolClient.knowsToolReference,
                                                 embeddedTerminal: clientServices.embeddedTerminal)
            return (result.events, result.metadata, mapper.replayingHistory)
        }
        if !mapped.replaying, let activeID, targetSessionID.utf8.elementsEqual(activeID.utf8) {
            // Output from the active prompt proves receipt. Configuration and usage
            // notifications can arrive outside a prompt and do not prove receipt.
            let kind = update["sessionUpdate"] as? String
            let hasTurnOutput = ["agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update", "plan"]
                .contains(kind ?? "") && !mapped.events.isEmpty
            let echoedInput = kind == "user_message_chunk" && !ACPJSON.textFromContentBlock(update["content"]).isEmpty
            if hasTurnOutput || echoedInput, let promptID = takeUnconfirmedPrompt() {
                emit(.promptConfirmed(promptID))
            }
            broker.receiveToolUpdate(update, sessionID: activeID)
        }

        let configOptions = mapped.metadata.configOptions
        if let configOptions {
            if replay.0 != nil {
                mapperLock.withLock { recoveryControls.configuration = (configOptions, notification.receiveOrder) }
            } else {
                stateLock.withLock { replaceConfigOptions(configOptions, receiveOrder: notification.receiveOrder) }
            }
        }

        let background = !mapped.replaying && turnCondition.withLock { activePromptID == nil }
        for event in mapped.events {
            switch event {
            case .assistantStarted, .assistantCompleted, .textDelta, .assistantImage, .assistantAudio,
                 .assistantResource, .tool, .thought, .contextCompaction, .sessionMessage:
                if background { emit(.backgroundOutput([event])) } else { emit(event) }
            default:
                emit(event)
            }
        }

        if !mapped.replaying {
            if configOptions != nil && activeID != nil && replay.0 == nil {
                emit(.sessionUpdated(sessionSnapshot()))
            }
            if mapped.metadata.usage != nil && activeID != nil {
                emit(.usageUpdated(usage()))
            }
        }
    }

    private var childEndpoints: [ACPSubagentEndpoint] { stateLock.withLock { Array(children.values) } }

    private func childEndpoint(_ id: String) -> ACPSubagentEndpoint? { stateLock.withLock { children[Data(id.utf8)] } }

    private func closeChildInteractions(send: Bool) {
        for child in childEndpoints {
            child.broker.pause()
            child.broker.cancelAll(reason: .disconnected, send: send)
        }
    }

    private func discardRecoveredChildren() {
        let recovered = stateLock.withLock {
            let endpoints = Array(children.values)
            childCleanupPending.append(contentsOf: endpoints)
            children.removeAll()
            childrenInAnnouncementOrder.removeAll()
            return endpoints
        }
        for child in recovered {
            child.broker.pause()
            child.broker.cancelAll(reason: .disconnected, send: client.isRunning)
            if child.services.close() {
                stateLock.withLock { childCleanupPending.removeAll { $0 === child } }
            }
        }
    }

    private func closeChildTerminals() -> Bool {
        let endpoints = stateLock.withLock { Array(children.values) + childCleanupPending }
        return endpoints.map { $0.services.close() }.allSatisfy { $0 }
    }

    private func invalidateChildControl() {
        let rootID = stateLock.withLock {
            defer { ownedRootSessionID = nil }
            return ownedRootSessionID
        }
        if let rootID { protocolClient.detachRootSession(rootID) }
    }

    private func handleSubagentAnnouncement(_ notification: JSONRPCNotification, update raw: Record,
                                            parentID: String, historical: Bool, duringRecovery: Bool) {
        guard let update = ACPSubagentUpdate(raw),
              let announced = protocolClient.observeReceivedSubagent(notification, historical: historical),
              sharedHost?.bindChild(announced.id, parentID: parentID, endpoint: self) != false else { return }
        let key = Data(announced.id.utf8)
        let child = stateLock.withLock {
            if let child = children[key] { return child }
            let child = ACPSubagentEndpoint(id: announced.id, instanceID: instanceID, client: protocolClient,
                                            configuration: configuration,
                                            permissions: clientServices.advertisedPermissions, sink: sink, restoring: duringRecovery,
                                            elicitationCompletions: elicitationCompletions)
            children[key] = child
            childrenInAnnouncementOrder.append(announced.id)
            return child
        }
        child.updateDirectories(update, historical: historical)
        if !historical, case .replace(let state) = update.state, state.record["state"] as? String == "idle" {
            child.finishThought()
            if state.record["stopReason"] as? String == "cancelled" {
                child.confirmCancellationFromAgent()
            }
        }
        if mapperLock.withLock({ pendingReplaySessionID == nil }) {
            refreshChildDirectoryScopes()
            for id in childrenInAnnouncementOrder { publishChild(id) }
        }
    }

    private func refreshChildDirectoryScopes() {
        let scopes = resolvedChildDirectoryScopes()
        for id in childrenInAnnouncementOrder {
            childEndpoint(id)?.applyDirectoryScope(scopes[Data(id.utf8)])
        }
    }

    private func resolvedChildDirectoryScopes() -> [Data: ACPDirectoryScope] {
        guard let rootID = stateLock.withLock({ sessionID }) else { return [:] }
        let rootScope = clientServices.rootScope
        // Announcements are parent-first. Resolve the two declarations independently
        // so a child that declares its own directories can ignore an unknown ancestor.
        var cwdBySession: [Data: ACPProjectFiles] = [Data(rootID.utf8): rootScope.cwd]
        var extrasBySession: [Data: [ACPProjectFiles]] = [Data(rootID.utf8): rootScope.additional]
        var scopes: [Data: ACPDirectoryScope] = [:]
        for id in childrenInAnnouncementOrder {
            guard let child = protocolClient.subagent(id, belongingTo: rootID),
                  let endpoint = childEndpoint(id) else { continue }
            let parent = Data(child.parentID.utf8)
            switch endpoint.cwd {
            case .unconfirmed: break
            case .inherit: cwdBySession[Data(id.utf8)] = cwdBySession[parent]
            case .confirmed(let cwd): cwdBySession[Data(id.utf8)] = cwd
            }
            switch endpoint.additionalDirectories {
            case .unconfirmed: break
            case .inherit: extrasBySession[Data(id.utf8)] = extrasBySession[parent]
            case .confirmed(let extras): extrasBySession[Data(id.utf8)] = extras
            }
            let key = Data(id.utf8)
            if let cwd = cwdBySession[key], let extras = extrasBySession[key] {
                scopes[key] = .init(cwd: cwd, additional: extras)
            }
        }
        return scopes
    }

    private func publishChild(_ id: String) {
        guard let root = stateLock.withLock({ sessionID }),
              let child = protocolClient.subagentForDisplay(id, belongingTo: root),
              let endpoint = childEndpoint(id) else { return }
        emit(.subagentUpdated(endpoint.snapshot(child, workingDirectory: endpoint.directoryScope?.cwd.declaredRoot)))
    }

    func stopSubagent(_ id: String) throws {
        try drainInbound {
            guard let root = stateLock.withLock({ closing || sharedCloseRequested || disposed || connectionEnded ? nil : sessionID }),
                  protocolClient.subagent(id, belongingTo: root)?.canCancel == true,
                  let child = childEndpoint(id) else {
                throw RuntimeFailure(.setup, String(localized: "此子会话当前无法停止。", bundle: #bundle))
            }
            try protocolClient.cancelPrompt(sessionID: id)
            // Request cancellation is local. The Agent still owns the tool
            // outcomes until it reports the child as idle and cancelled.
            child.broker.cancelAll()
        }
    }

    private func handleChildRequest(_ request: JSONRPCRequest, scope: ACPSubagentEndpoint, sessionID: String) {
        guard let root = stateLock.withLock({ self.sessionID }),
              protocolClient.subagent(sessionID, belongingTo: root) != nil else {
            try? protocolClient.rejectUnhandled(request)
            return
        }
        do {
            switch request.clientMethod {
            case .requestPermission:
                guard let directory = scope.services.confirmedPermissionDirectory() else {
                    try protocolClient.respond(to: request, errorCode: -32001,
                                                     message: "Subagent working directory is unconfirmed or outside the workspace")
                    return
                }
                try scope.broker.accept(request, workingDirectory: directory)
            case .elicit:
                handleElicitation(request, broker: scope.broker)
            case .readTextFile:
                // Resume announcements describe current directories. Apply their scope to this
                // read without publishing child state or enabling side effects before the receipt.
                let resuming = mapperLock.withLock { pendingReplaySessionID != nil && !mapper.replayingHistory }
                let readScope = resuming ? resolvedChildDirectoryScopes()[Data(sessionID.utf8)] : nil
                scope.services.handle(request, sessionID: sessionID, broker: scope.broker, recoveryReadScope: readScope)
            default:
                scope.services.handle(request, sessionID: sessionID, broker: scope.broker)
            }
        } catch {
            // Reverse requests belong to the child even when their payload cannot be presented.
            try? protocolClient.rejectUnhandled(request)
        }
    }

    private func handleElicitation(_ request: JSONRPCRequest, broker: ACPInteractionBroker) {
        do {
            guard let message = request.params["message"] as? String,
                  message.utf8.count <= ACPInteractionBroker.maximumMessageBytes,
                  let elicitation = try ACPElicitation(request.params) else {
                throw ACPClientError.invalidParameters("Invalid ACP elicitation")
            }
            let name = initializeResult.agentInfo?.displayName ?? defaultProvider
            try broker.acceptElicitation(request, elicitation: elicitation, agentName: name,
                                         message: message, parentID: request.parentRequestID,
                                         parentIsPending: client.rpc.hasPendingRequest)
        } catch ACPElicitation.PresentationError.unsupportedRequiredField {
            try? protocolClient.rejectUnhandled(request)
        } catch ACPClientError.invalidParameters(let message) {
            try? protocolClient.respond(to: request, errorCode: ACPProtocol.ErrorCode.invalidParams, message: message)
        } catch {
            // A failed transport write must not be attempted a second time.
        }
    }

    private func handleAgentRequest(_ request: JSONRPCRequest) {
        guard let managed = request.managed, !managed.isCancelled else { return }
        if sharedHost == nil, request.clientMethod == .elicit,
           (try? protocolClient.rejectInvalidElicitation(request)) != false { return }
        if request.clientMethod == nil {
            try? protocolClient.rejectUnhandled(request)
            return
        }
        if stateLock.withLock({
            if closing || sharedCloseRequested || disposed || connectionEnded { return true }
            guard recoveringSessionFailed else { return false }
            // Recovery has closed the session scope. Its authentication retry can still
            // receive Elicitation tied to a pending authenticate on this endpoint.
            guard request.clientMethod == .elicit, let id = request.parentRequestID else { return true }
            return !pendingAuthenticationIDs.contains(id)
        }) {
            try? protocolClient.respond(to: request, errorCode: ACPProtocol.ErrorCode.resourceNotFound, message: "Session is closing")
            return
        }
        if let id = request.sessionID, let child = childEndpoint(id) {
            handleChildRequest(request, scope: child, sessionID: id)
            return
        }
        switch request.clientMethod {
        case .elicit:
            let requestSession = request.sessionID
            let parentID = request.parentRequestID
            let validScope: Bool
            if let requestSession {
                validScope = stateLock.withLock { sessionID.map { $0.utf8.elementsEqual(requestSession.utf8) } == true }
            } else {
                validScope = parentID.map(client.rpc.hasPendingRequest) ?? false
            }
            guard validScope else {
                try? protocolClient.respond(to: request, errorCode: ACPProtocol.ErrorCode.resourceNotFound,
                                                 message: "Unknown session or request")
                return
            }
            handleElicitation(request, broker: broker)
        case .requestPermission:
            guard let id = request.sessionID,
                  let activeID = stateLock.withLock({ sessionID }),
                  id.utf8.elementsEqual(activeID.utf8) else {
                try? protocolClient.respond(to: request, errorCode: ACPProtocol.ErrorCode.resourceNotFound,
                                              message: "Unknown session")
                return
            }
            do {
                try broker.accept(request, workingDirectory: configuration.workspace.path)
                if let promptID = takeUnconfirmedPrompt() { emit(.promptConfirmed(promptID)) }
            } catch is CancellationError {
                return
            } catch {
                emit(.failure((error as? RuntimeFailure) ?? ACPEventMapper.failure(String(describing: error))))
                if sharedHost == nil { client.crash() }
            }
        default:
            clientServices.handle(request, sessionID: stateLock.withLock { sessionID }, broker: broker)
        }
    }
}
