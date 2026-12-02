import Foundation

private final class OneShotResponseWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<JSONRPCResponse, Error>?
    private var timeoutTask: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<JSONRPCResponse, Error>) {
        self.continuation = continuation
    }

    func attachTimeout(_ task: Task<Void, Never>) {
        let shouldCancel: Bool = lock.withLock {
            guard continuation != nil else { return true }
            timeoutTask = task
            return false
        }
        if shouldCancel { task.cancel() }
    }

    func resume(with result: Result<JSONRPCResponse, Error>) {
        let (target, task): (CheckedContinuation<JSONRPCResponse, Error>?, Task<Void, Never>?) = lock.withLock {
            let current = continuation
            let currentTask = timeoutTask
            continuation = nil
            timeoutTask = nil
            return (current, currentTask)
        }
        task?.cancel()
        target?.resume(with: result)
    }
}

private final class WriteCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }

    func admit(_ write: () throws -> Void) throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            try write()
        }
    }
}

/// A single bidirectional JSON-RPC connection over an injected frame transport.
/// Use one inbound consumer and one response waiter per request.
public final class JSONRPCConnection: @unchecked Sendable {
    private let transport: any ACPTransport
    private let started = Date()
    private let lock = NSCondition()
    private let submissionQueue = DispatchQueue(label: "swiftacp.jsonrpc.submit")
    private let callbackQueue = DispatchQueue(label: "swiftacp.jsonrpc.callbacks")

    let incomingRequests = ACPIncomingRequests()
    let elicitationTimeline = ACPElicitationTimeline()
    private let incomingReplyQueue = DispatchQueue(label: "swiftacp.jsonrpc.incoming-replies")
    private let incomingCancellationQueue = DispatchQueue(label: "swiftacp.jsonrpc.incoming-cancellations")

    private let maximumRecordBytes: Int
    private let maximumQueueCount: Int
    private let maximumQueueBytes: Int
    private let maximumPendingRequests = 64

    private typealias ResponseHandler = @Sendable (Result<JSONRPCResponse, Error>) -> Void
    private typealias WireObserver = @Sendable (JSONRPCWireFrame, Int, String?) throws -> ACPSubagentProjection
    private struct ResponseWaiter {
        let token: UUID
        let handler: ResponseHandler?
    }

    private var nextRequestID = 1
    private var issuedExplicitIDs = Set<JSONRPCID>()
    private var observedResponses = Set<JSONRPCID>()
    private var wireObserver: WireObserver?
    private var sessionControls: ACPSessionControlTimeline?
    private var reverseAdvertisement: (capabilities: ACPReverseCapabilities, startOrder: Int)?
    private var knownSessions: Set<Data> = []
    private var observedCreationID: Data?
    private var responseBoundaries: [JSONRPCID: JSONRPCResponseBoundary] = [:]
    private enum RequestWriteState { case reserved, sent }
    private var pendingRequests: [JSONRPCID: RequestWriteState] = [:]
    private var awaitingWireNullResponse = false
    private var queuedPeerCancellations = 0
    private var responses: [JSONRPCID: Result<JSONRPCResponse, Error>] = [:]
    private var responseWaiters: [JSONRPCID: ResponseWaiter] = [:]

    private var inboundMessages: [JSONRPCInboundMessage] = []
    private var inboundSizes: [Int] = []
    private typealias InboundWaiter = CheckedContinuation<JSONRPCInboundMessage?, Never>
    private var inboundWaiter: (id: UUID, continuation: InboundWaiter)?
    private var inboundBytes = 0
    // Lifecycle admission can sample the same watermark inside a tracked first-byte write.
    private let receiveOrderLock = NSRecursiveLock()
    private var receivedCount = 0

    private var timeline: [JSONRecord] = []
    private var protocolFailure: (any Error)?

    private var stdoutFinished = false
    private var streamClosing = false
    // A transport can query this during a first-byte attempt under the connection lock.
    private let endingLock = NSLock()
    private var transportEnding = false

    public var bufferStatus: (inbound: Int, inboundBytes: Int, pendingRequests: Int, bufferedResponses: Int) {
        lock.withLock { (inboundMessages.count, inboundBytes, pendingRequests.count, responses.count) }
    }

    public init(
        transport: any ACPTransport,
        maximumRecordBytes: Int = ACPStdioTransport.defaultMaximumRecordBytes,
        maximumQueueCount: Int = 128,
        maximumQueueBytes: Int = 8 * 1_024 * 1_024
    ) {
        self.transport = transport
        self.maximumRecordBytes = max(0, maximumRecordBytes)
        self.maximumQueueCount = max(1, maximumQueueCount)
        self.maximumQueueBytes = max(1_024, maximumQueueBytes)
        Thread.detachNewThread { [self] in readFrames() }
    }

    public var isTransportEnding: Bool {
        endingLock.withLock { transportEnding }
    }

    // Called with the connection lock held when publishing a terminal state.
    private func markTransportEnding() {
        endingLock.withLock { transportEnding = true }
    }

    /// Internal protocol state projection, never an application callback.
    func setWireObserver(
        _ observer: @escaping @Sendable (JSONRPCWireFrame, Int, String?) throws -> ACPSubagentProjection
    ) {
        lock.withLock { wireObserver = observer }
    }

    func enableSessionControls() {
        lock.withLock { sessionControls = ACPSessionControlTimeline(maximumPendingReceipts: maximumPendingRequests) }
    }

    func rememberBoundSession(_ id: String) -> Bool {
        lock.withLock {
            let key = Data(id.utf8)
            guard observedCreationID != key, !streamClosing, !stdoutFinished, protocolFailure == nil else {
                return false
            }
            knownSessions.insert(key)
            return true
        }
    }

    /// Serializes one nonblocking write with reservation of orders for a read batch.
    func withReceiveOrder<T>(_ body: (Int) throws -> T) rethrows -> T {
        try receiveOrderLock.withLock { try body(receivedCount) }
    }

    private static func encodeObject(_ value: JSONRecord) throws -> Data {
        guard JSONSerialization.isValidJSONObject(value) else {
            throw JSONRPCConnectionError.failure("Invalid JSON-RPC payload")
        }
        return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private func sendObject(
        _ value: JSONRecord, kind: String, method: String?, id: JSONRPCID?,
        writeGate: ACPWriteGate? = nil, firstByteGate: ACPFirstByteGate? = nil
    ) throws {
        try writeFrame(
            Self.encodeObject(value), kind: kind, method: method, id: id,
            writeGate: writeGate, firstByteGate: firstByteGate)
    }

    private func writeFrame(
        _ data: Data, kind: String, method: String?, id: JSONRPCID?,
        writeGate: ACPWriteGate? = nil, firstByteGate: ACPFirstByteGate? = nil
    ) throws {
        do {
            if let firstByteGate {
                try transport.write(data, observingFirstByte: firstByteGate, isEnding: { self.isTransportEnding })
            } else {
                try transport.write(data, admitting: writeGate, isEnding: { self.isTransportEnding })
            }
        } catch let error as ACPTransportFailure {
            failProtocol(error)
            throw error
        }
        lock.withLock {
            appendTimeline(direction: "send", kind: kind, method: method, id: id)
        }
    }

    /// Sends a JSON-RPC 2.0 request with an auto-incrementing integer ID and returns that ID immediately.
    @discardableResult
    public func sendRequest(
        method: String, params: JSONRecord? = nil, writeGate: ACPWriteGate? = nil,
        responseBoundary: JSONRPCResponseBoundary? = nil, register: ((JSONRPCID) throws -> Void)? = nil
    ) throws -> JSONRPCID {
        try sendRequest(
            method: method, wireParams: params, writeGate: writeGate, responseBoundary: responseBoundary,
            register: register)
    }

    /// Sends a JSON-RPC request with a positional parameter array.
    @discardableResult
    public func sendRequest(method: String, positionalParams: [Any], writeGate: ACPWriteGate? = nil) throws -> JSONRPCID
    {
        try sendRequest(method: method, wireParams: positionalParams, writeGate: writeGate)
    }

    func sendRequest(
        method: String, wireParams: Any?, writeGate: ACPWriteGate? = nil,
        responseBoundary: JSONRPCResponseBoundary? = nil, register: ((JSONRPCID) throws -> Void)? = nil
    ) throws -> JSONRPCID {
        let id = try reserveRequest()
        if let responseBoundary { lock.withLock { responseBoundaries[id] = responseBoundary } }
        return try sendPreparedRequest(
            id: id, method: method, params: wireParams, writeGate: writeGate, register: register)
    }

    func sendRequest(
        method: String, params: Any?, firstByteGate: @escaping ACPFirstByteGate,
        responseBoundary: JSONRPCResponseBoundary? = nil,
        register: @escaping (JSONRPCID) throws -> Void
    ) throws -> JSONRPCID {
        let id = try reserveRequest()
        if let responseBoundary { lock.withLock { responseBoundaries[id] = responseBoundary } }
        return try sendPreparedRequest(
            id: id, method: method, params: params,
            firstByteGate: firstByteGate, register: register)
    }

    private func reserveRequest(requireOpenTransport: Bool = false) throws -> JSONRPCID {
        try lock.withLock {
            guard !streamClosing, !requireOpenTransport || (!stdoutFinished && protocolFailure == nil) else {
                throw JSONRPCConnectionError.failure("Connection is closing")
            }
            guard pendingRequests.count + queuedPeerCancellations < maximumPendingRequests else {
                throw JSONRPCConnectionError.failure("Too many pending protocol requests")
            }
            // Passed positive integers are recorded by the high-water mark.
            while issuedExplicitIDs.remove(.int(nextRequestID)) != nil { nextRequestID += 1 }
            let id = JSONRPCID.int(nextRequestID)
            nextRequestID += 1
            pendingRequests[id] = .reserved
            return id
        }
    }

    // Reserve from the usual in-flight budget before dispatching a blocking write.
    // A cancelled queued write keeps that reservation until the queue handles it.
    func sendAsyncRequest(
        method: String, params: sending Any? = nil,
        responseBoundary: JSONRPCResponseBoundary? = nil,
        register: ((JSONRPCID) throws -> Void)? = nil,
        admit: (@Sendable (ACPFirstByteWrite) throws -> Void)? = nil
    ) async throws -> JSONRPCID {
        try Task.checkCancellation()
        let id = try reserveRequest(requireOpenTransport: true)
        if let responseBoundary { lock.withLock { responseBoundaries[id] = responseBoundary } }
        let cancellation = WriteCancellation()
        do {
            try register?(id)
            let frame = try Self.encodeObject(Self.requestPayload(id, method: method, params: params))
            let objectParams = params as? JSONRecord
            let sessionID = objectParams?["sessionId"] as? String
            let control = try controlOperation(method: method, params: objectParams)
            let reverseCapabilities = ACPReverseCapabilities(method: method, params: objectParams)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    submissionQueue.async { [self] in
                        do {
                            try writeFrame(
                                frame, kind: "request", method: method, id: id,
                                firstByteGate: requestWriteGate(
                                    method: method, id: id, sessionID: sessionID, control: control,
                                    reverseCapabilities: reverseCapabilities
                                ) {
                                    write in
                                    try cancellation.admit {
                                        if let admit { try admit(write) } else { _ = try write { try $0() } }
                                    }
                                })
                            continuation.resume(returning: id)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            } onCancel: {
                cancellation.cancel()
            }
        } catch {
            incomingRequests.abandonUnwrittenOperation(id)
            if let handler = discardRequest(id) {
                callbackQueue.async { handler(.failure(error)) }
            }
            throw error
        }
    }

    /// Sends a request with a caller-provided ID. An ID can be issued only once
    /// per connection because local cancellation does not settle the wire request.
    @discardableResult
    public func sendRequest(id: JSONRPCID, method: String, params: JSONRecord? = nil) throws -> JSONRPCID {
        try sendRequest(id: id, method: method, wireParams: params)
    }

    @discardableResult
    public func sendRequest(id: JSONRPCID, method: String, positionalParams: [Any]) throws -> JSONRPCID {
        try sendRequest(id: id, method: method, wireParams: positionalParams)
    }

    private func sendRequest(id: JSONRPCID, method: String, wireParams: Any?) throws -> JSONRPCID {
        try lock.withLock {
            guard !streamClosing else { throw JSONRPCConnectionError.failure("Connection is closing") }
            guard pendingRequests.count + queuedPeerCancellations < maximumPendingRequests else {
                throw JSONRPCConnectionError.failure("Too many pending protocol requests")
            }
            if case .int(let value) = id, value > 0, value < nextRequestID {
                throw JSONRPCConnectionError.failure("JSON-RPC request ID already issued")
            }
            guard issuedExplicitIDs.insert(id).inserted else {
                throw JSONRPCConnectionError.failure("JSON-RPC request ID already issued")
            }
            pendingRequests[id] = .reserved
        }
        return try sendPreparedRequest(id: id, method: method, params: wireParams)
    }

    private func sendPreparedRequest(
        id: JSONRPCID, method: String, params: Any?,
        writeGate: ACPWriteGate? = nil, firstByteGate: ACPFirstByteGate? = nil,
        register: ((JSONRPCID) throws -> Void)? = nil
    ) throws -> JSONRPCID {
        do {
            try register?(id)
            let objectParams = params as? JSONRecord
            let sessionID = objectParams?["sessionId"] as? String
            let control = try controlOperation(method: method, params: objectParams)
            let admission: ACPFirstByteGate? =
                firstByteGate
                ?? writeGate.map { gate in
                    { write in try gate { _ = try write { try $0() } } }
                }
            try sendObject(
                Self.requestPayload(id, method: method, params: params),
                kind: "request", method: method, id: id,
                firstByteGate: requestWriteGate(
                    method: method, id: id, sessionID: sessionID, control: control,
                    reverseCapabilities: ACPReverseCapabilities(method: method, params: objectParams),
                    admit: admission))
            return id
        } catch {
            incomingRequests.abandonUnwrittenOperation(id)
            if let handler = discardRequest(id) {
                callbackQueue.async { handler(.failure(error)) }
            }
            throw error
        }
    }

    private func controlOperation(method: String, params: JSONRecord?) throws -> ACPSessionControlTimeline.Operation? {
        guard lock.withLock({ sessionControls != nil }) else { return nil }
        return try ACPSessionControlTimeline.Operation.decode(method: method, params: params)
    }

    private func requestWriteGate(
        method: String, id: JSONRPCID, sessionID: String?, control: ACPSessionControlTimeline.Operation?,
        reverseCapabilities: ACPReverseCapabilities?, admit: ACPFirstByteGate?
    ) -> ACPFirstByteGate {
        let tracksLifecycle: Bool =
            switch control {
            case .close, .restore: true
            default: false
            }
        let managesTurn = tracksLifecycle || (incomingRequests.isEnabled && Self.managesSessionWrite(method))
        return { [self] write in
            try withoutActuallyEscaping(write) { write in
                let trackedWrite: ACPFirstByteWrite = { perform in
                    try withoutActuallyEscaping(perform) { perform in
                        try write { attempt in
                            try withoutActuallyEscaping(attempt) { attempt in
                                func proceed() throws -> Bool {
                                    return try self.lock.withLock {
                                        guard self.pendingRequests[id] == .reserved else { throw CancellationError() }
                                        func write(order: Int) throws -> Bool {
                                            guard try perform(attempt) else { return false }
                                            self.pendingRequests[id] = .sent
                                            if id == .null { self.awaitingWireNullResponse = true }
                                            if let reverseCapabilities {
                                                self.reverseAdvertisement = (reverseCapabilities, order)
                                            }
                                            if let control {
                                                self.sessionControls?.sent(control, id: id, startOrder: order)
                                            }
                                            return true
                                        }
                                        guard control != nil || reverseCapabilities != nil else {
                                            return try write(order: 0)
                                        }
                                        if let control { try self.sessionControls?.validate(control) }
                                        return try self.withReceiveOrder { try write(order: $0) }
                                    }
                                }
                                guard managesTurn, let sessionID else { return try proceed() }
                                if method == ACPProtocol.Method.sessionClose {
                                    return try self.incomingRequests.startClose(
                                        sessionID: sessionID, id: id, write: proceed)
                                }
                                if method == ACPProtocol.Method.sessionLoad
                                    || method == ACPProtocol.Method.sessionResume
                                {
                                    return try self.incomingRequests.startRecovery(
                                        sessionID: sessionID, id: id,
                                        historical: method == ACPProtocol.Method.sessionLoad,
                                        write: proceed)
                                }
                                return try self.incomingRequests.startPrompt(
                                    sessionID: sessionID, id: id, write: proceed)
                            }
                        }
                    }
                }
                if let admit {
                    try admit(trackedWrite)
                } else {
                    _ = try trackedWrite { try $0() }
                }
            }
        }
    }

    private static func managesSessionWrite(_ method: String) -> Bool {
        switch method {
        case ACPProtocol.Method.sessionPrompt, ACPProtocol.Method.sessionClose,
            ACPProtocol.Method.sessionLoad, ACPProtocol.Method.sessionResume:
            true
        default: false
        }
    }

    private static func requestPayload(_ id: JSONRPCID, method: String, params: Any?) -> JSONRecord {
        var payload: JSONRecord = ["jsonrpc": "2.0", "id": id.jsonValue, "method": method]
        payload["params"] = params
        return payload
    }

    @discardableResult
    private func discardRequest(_ id: JSONRPCID, discardingSetterReceipt: Bool = true) -> ResponseHandler? {
        lock.withLock {
            sessionControls?.abandon(id)
            if discardingSetterReceipt { sessionControls?.discardSetterReceipt(id) }
            pendingRequests.removeValue(forKey: id)
            responses.removeValue(forKey: id)
            responseBoundaries.removeValue(forKey: id)
            let handler = responseWaiters.removeValue(forKey: id)?.handler
            lock.broadcast()
            return handler
        }
    }

    /// Sends a JSON-RPC 2.0 notification (no `id` member).
    public func sendNotification(
        method: String, params: JSONRecord? = nil, writeGate: ACPWriteGate? = nil
    ) throws {
        try sendNotification(method: method, wireParams: params, writeGate: writeGate)
    }

    /// Sends a JSON-RPC notification with a positional parameter array.
    public func sendNotification(method: String, positionalParams: [Any], writeGate: ACPWriteGate? = nil) throws {
        try sendNotification(method: method, wireParams: positionalParams, writeGate: writeGate)
    }

    private func sendNotification(method: String, wireParams: Any?, writeGate: ACPWriteGate?) throws {
        var payload: JSONRecord = [
            "jsonrpc": "2.0",
            "method": method,
        ]
        payload["params"] = wireParams
        try sendObject(payload, kind: "notification", method: method, id: nil, writeGate: writeGate)
    }

    func sendSessionCancellation(sessionID: String, metadata: ACPWireObject?, admit: @escaping ACPWriteGate) throws {
        let method = ACPProtocol.Method.sessionCancel
        var params: JSONRecord = ["sessionId": sessionID]
        params["_meta"] = metadata?.record
        guard incomingRequests.isEnabled else {
            try sendNotification(method: method, params: params, writeGate: admit)
            return
        }
        var cancelled: [ACPIncomingRequests.Cancellation] = []
        defer { deliverCancellation(cancelled, sendResponse: !isTransportEnding) }
        try sendObject(
            ["jsonrpc": "2.0", "method": method, "params": params],
            kind: "notification", method: method, id: nil,
            firstByteGate: { write in
                try admit {
                    _ = try write { attempt in
                        var accepted = false
                        cancelled = try self.incomingRequests.cancelSession(sessionID) {
                            accepted = try attempt()
                            return accepted
                        }
                        return accepted
                    }
                }
            })
    }

    func detachManagedSession(_ sessionID: String) {
        finishDetachedSession(incomingRequests.detachSession(sessionID, retire: retireSessionState))
    }

    private func retireSessionState(_ sessions: Set<Data>) {
        lock.withLock {
            for session in sessions { sessionControls?.detach(session) }
        }
        elicitationTimeline.detach(sessions)
    }

    private func finishDetachedSession(_ detached: ACPIncomingRequests.DetachedSession) {
        for id in detached.prompts {
            cancelPendingRequest(id, error: JSONRPCConnectionError.failure("Session closed before the prompt response"))
        }
        deliverCancellation(detached.cancelled, sendResponse: !isTransportEnding)
    }

    func registerManagedChild(
        sessionID: String, scope: ACPIncomingRequests.ChildScope, isIdle: Bool?, cancelled: Bool, receiveOrder: Int
    ) {
        deliverCancellation(
            incomingRequests.registerChild(
                sessionID: sessionID, scope: scope, isIdle: isIdle, cancelled: cancelled, receiveOrder: receiveOrder))
    }

    func cancelIncoming(_ handle: ACPIncomingRequest) {
        if let cancellation = incomingRequests.cancelRequest(handle) { deliverCancellation([cancellation]) }
    }

    /// Releases an endpoint's request-scoped URL reservations without closing the connection.
    public func detachRequestScopedURLs(owner: UUID) {
        elicitationTimeline.detachRequestOwner(owner)
    }

    func respond(to incoming: ACPIncomingRequest, result: Any) throws {
        if let rejection = incoming.request.elicitationPreflightError {
            try respond(to: incoming, errorCode: rejection.code, message: rejection.message, data: nil)
            return
        }
        let frame = try Self.encodeObject(["jsonrpc": "2.0", "id": incoming.request.id.jsonValue, "result": result])
        try writeIncomingResponse(
            frame, kind: "response", incoming: incoming,
            acceptsURL: (result as? JSONRecord)?["action"] as? String == "accept")
    }

    func respond(to incoming: ACPIncomingRequest, errorCode: Int, message: String, data: Any?) throws {
        var error: JSONRecord = ["code": errorCode, "message": message]
        error["data"] = data
        let frame = try Self.encodeObject(["jsonrpc": "2.0", "id": incoming.request.id.jsonValue, "error": error])
        try writeIncomingResponse(frame, kind: "error_response", incoming: incoming)
    }

    private func writeIncomingResponse(
        _ frame: Data, kind: String, incoming: ACPIncomingRequest, acceptsURL: Bool = false, cancelled: Bool = false
    ) throws {
        try writeFrame(
            frame, kind: kind, method: nil, id: incoming.request.id,
            firstByteGate: { write in
                _ = try write { attempt in
                    try self.incomingRequests.writeResponse(incoming, cancelled: cancelled) {
                        if self.elicitationTimeline.tracks(incoming.request.id) {
                            return try self.elicitationTimeline.writeResponse(
                                id: incoming.request.id, acceptsURL: acceptsURL, write: attempt)
                        }
                        return try attempt()
                    }
                }
            })
    }

    private func deliverCancellation(_ cancelled: [ACPIncomingRequests.Cancellation], sendResponse: Bool = true) {
        guard !cancelled.isEmpty else { return }
        incomingCancellationQueue.async {
            for item in cancelled {
                for handler in item.callbacks { handler() }
            }
        }
        guard sendResponse else { return }
        incomingReplyQueue.async { [self] in
            for item in cancelled {
                let request = item.request.request
                do {
                    let value: JSONRecord
                    let kind: String
                    if request.clientMethod == .requestPermission {
                        value = ["result": ACPPermissionOutcome.cancelled.payload]
                        kind = "response"
                    } else if request.clientMethod == .elicit {
                        value = ["result": ["action": "cancel"]]
                        kind = "response"
                    } else {
                        value = [
                            "error": ["code": ACPProtocol.ErrorCode.requestCancelled, "message": "Request cancelled"]
                        ]
                        kind = "error_response"
                    }
                    var payload = value
                    payload["jsonrpc"] = "2.0"
                    payload["id"] = request.id.jsonValue
                    try self.writeIncomingResponse(
                        Self.encodeObject(payload), kind: kind, incoming: item.request, cancelled: true)
                } catch is CancellationError where self.isTransportEnding {
                    return
                } catch {
                    self.failProtocol(error)
                    return
                }
            }
        }
    }

    /// Sends a JSON-RPC 2.0 success response in manual mode.
    public func sendResponse(id: JSONRPCID, result: Any) throws {
        let payload: JSONRecord = [
            "jsonrpc": "2.0",
            "id": id.jsonValue,
            "result": result,
        ]
        try sendUnmanagedResponse(
            payload, kind: "response", id: id,
            acceptsURL: (result as? JSONRecord)?["action"] as? String == "accept")
    }

    /// Sends a JSON-RPC 2.0 error response in manual mode.
    public func sendErrorResponse(id: JSONRPCID, code: Int, message: String, data: Any? = nil) throws {
        var errorObject: JSONRecord = [
            "code": code,
            "message": message,
        ]
        if let data {
            errorObject["data"] = data
        }
        let payload: JSONRecord = [
            "jsonrpc": "2.0",
            "id": id.jsonValue,
            "error": errorObject,
        ]
        try sendUnmanagedResponse(payload, kind: "error_response", id: id)
    }

    private func sendUnmanagedResponse(_ payload: JSONRecord, kind: String, id: JSONRPCID, acceptsURL: Bool = false)
        throws
    {
        guard !incomingRequests.isEnabled else { throw ACPClientError.managedResponseRequired }
        try sendObject(
            payload, kind: kind, method: nil, id: id,
            firstByteGate: { write in
                _ = try write { attempt in
                    try self.incomingRequests.writeUnmanagedResponse {
                        if self.elicitationTimeline.tracks(id) {
                            return try self.elicitationTimeline.writeResponse(
                                id: id, acceptsURL: acceptsURL, write: attempt)
                        }
                        return try attempt()
                    }
                }
            })
    }

    // MARK: - Response Awaiting (Synchronous, Callback, and Async)

    /// Registers one completion callback. Invoked on a dedicated serial queue
    /// so that the reader is never blocked by a response handler.
    public func onResponse(id: JSONRPCID, handler: @escaping @Sendable (Result<JSONRPCResponse, Error>) -> Void) {
        registerCallback(id: id, token: UUID(), handler: handler)
    }

    @discardableResult
    private func registerCallback(id: JSONRPCID, token: UUID, handler: @escaping ResponseHandler) -> Bool {
        let immediate = registerResponseWaiter(id: id, waiter: .init(token: token, handler: handler))
        if let immediate {
            callbackQueue.async { handler(immediate) }
        }
        return immediate == nil
    }

    private func registerResponseWaiter(id: JSONRPCID, waiter: ResponseWaiter) -> Result<JSONRPCResponse, Error>? {
        lock.withLock {
            guard responseWaiters[id] == nil else {
                return .failure(JSONRPCConnectionError.failure("A response waiter is already registered"))
            }
            if let response = responses[id] {
                if waiter.handler != nil {
                    responses.removeValue(forKey: id)
                    pendingRequests.removeValue(forKey: id)
                    return response
                }
            } else {
                if let failure = protocolFailure { return .failure(failure) }
                if streamClosing { return .failure(JSONRPCConnectionError.failure("Connection is closing")) }
                if stdoutFinished {
                    return .failure(JSONRPCConnectionError.failure("Protocol EOF before expected response"))
                }
                guard pendingRequests[id] != nil else { return .failure(CancellationError()) }
            }
            responseWaiters[id] = waiter
            return nil
        }
    }

    /// Cancels local waiting and optionally requests cancellation at the peer.
    /// A received response wins over a concurrent cancellation.
    @discardableResult
    public func cancelPendingRequest(
        _ id: JSONRPCID, error: Error = CancellationError(),
        notifyPeer: Bool = false
    ) -> Bool {
        cancelPendingRequest(id, waiterToken: nil, error: error, notifyPeer: notifyPeer)
    }

    @discardableResult
    private func cancelPendingRequest(
        _ id: JSONRPCID, waiterToken: UUID?,
        error: Error = CancellationError(), notifyPeer: Bool
    ) -> Bool {
        let claim: (state: RequestWriteState, handler: ResponseHandler?)? = lock.withLock {
            guard responses[id] == nil, !observedResponses.contains(id),
                waiterToken == nil || responseWaiters[id]?.token == waiterToken,
                let state = pendingRequests.removeValue(forKey: id)
            else { return nil }
            sessionControls?.abandon(id)
            responseBoundaries.removeValue(forKey: id)
            let handler = responseWaiters.removeValue(forKey: id)?.handler
            // A deferred peer write occupies the same slot as its canceled request.
            if state == .sent && notifyPeer && waiterToken != nil { queuedPeerCancellations += 1 }
            lock.broadcast()
            return (state, handler)
        }
        guard let claim else { return false }
        if let handler = claim.handler {
            callbackQueue.async { handler(.failure(error)) }
        }
        guard claim.state == .sent, notifyPeer else { return true }
        if waiterToken != nil {
            // A task cancellation handler can run on the actor calling Task.cancel().
            submissionQueue.async { [self] in
                defer { lock.withLock { queuedPeerCancellations -= 1 } }
                notifyPeerOfCancellation(id)
            }
        } else {
            notifyPeerOfCancellation(id)
        }
        return true
    }

    private func notifyPeerOfCancellation(_ id: JSONRPCID) {
        try? sendNotification(method: ACPProtocol.Method.cancelRequest, params: ["requestId": id.jsonValue])
    }

    private struct RequestAlreadySettled: Error {}

    /// Requests peer cancellation for a sent, unsettled request, retaining its response waiter.
    @discardableResult
    public func requestCancellation(id: JSONRPCID, metadata: ACPWireObject? = nil) throws -> Bool {
        guard peerCancellationIsPending(id) else { return false }
        var params: JSONRecord = ["requestId": id.jsonValue]
        params["_meta"] = metadata?.record
        do {
            try sendNotification(method: ACPProtocol.Method.cancelRequest, params: params) {
                guard self.peerCancellationIsPending(id) else { throw RequestAlreadySettled() }
                try $0()
            }
        } catch is RequestAlreadySettled {
            return false
        }
        return true
    }

    private func peerCancellationIsPending(_ id: JSONRPCID) -> Bool {
        lock.withLock {
            pendingRequests[id] == .sent && responses[id] == nil && !observedResponses.contains(id)
        }
    }

    public func hasPendingRequest(_ id: JSONRPCID) -> Bool {
        lock.withLock { pendingRequests[id] != nil && responses[id] == nil }
    }

    /// Synchronously waits for the response to a previously submitted request ID.
    /// Supports concurrent long-running requests (e.g. `session/prompt`) alongside short control requests.
    public func waitResponse(
        id: JSONRPCID,
        timeout: Double = 5,
        extendingDeadline: (() -> Date?)? = nil
    ) throws -> JSONRPCResponse {
        if let immediate = registerResponseWaiter(id: id, waiter: .init(token: UUID(), handler: nil)) {
            return try immediate.get()
        }
        defer { discardRequest(id, discardingSetterReceipt: false) }
        let baseDeadline: Date? = timeout.isFinite ? Date().addingTimeInterval(timeout) : nil
        while true {
            // An extension can be granted after the host's snapshot but before the
            // waiter's lock is acquired. Recheck rather than expire from that snapshot.
            let sampledAt = extendingDeadline != nil ? Date() : nil
            let effectiveDeadline: Date?
            if let baseDeadline {
                effectiveDeadline = max(baseDeadline, extendingDeadline?() ?? baseDeadline)
            } else {
                effectiveDeadline = nil
            }

            let stepResult: Result<JSONRPCResponse, Error>? = lock.withLock {
                if let response = responses.removeValue(forKey: id) {
                    pendingRequests.removeValue(forKey: id)
                    return response
                }
                if let failure = protocolFailure {
                    return .failure(failure)
                }
                if streamClosing {
                    return .failure(JSONRPCConnectionError.failure("Connection is closing"))
                }
                if stdoutFinished {
                    return .failure(JSONRPCConnectionError.failure("Protocol EOF before expected response"))
                }
                if pendingRequests[id] == nil {
                    return .failure(CancellationError())
                }
                let now = Date()
                if observedResponses.contains(id) {
                    lock.wait(until: now.addingTimeInterval(0.05))
                    return nil
                }
                if let effectiveDeadline, (sampledAt ?? now) >= effectiveDeadline {
                    pendingRequests.removeValue(forKey: id)
                    return .failure(JSONRPCConnectionError.failure("Deadline exceeded; outcome unknown"))
                }
                let sliceEnd = now.addingTimeInterval(0.05)
                let wakeTime = effectiveDeadline.map { min($0, sliceEnd) } ?? sliceEnd
                lock.wait(until: wakeTime)
                return nil
            }

            if let stepResult {
                return try stepResult.get()
            }
            try transport.checkHealth()
        }
    }

    /// Convenience synchronous request + waitResponse.
    public func request(method: String, params: JSONRecord? = nil, timeout: Double = 5) throws -> JSONRPCResponse {
        let id = try sendRequest(method: method, params: params)
        return try waitResponse(id: id, timeout: timeout)
    }

    /// Convenience synchronous request with a positional parameter array.
    public func request(method: String, positionalParams: [Any], timeout: Double = 5) throws -> JSONRPCResponse {
        let id = try sendRequest(method: method, positionalParams: positionalParams)
        return try waitResponse(id: id, timeout: timeout)
    }

    /// Async non-blocking await for a previously submitted request ID (holds no blocking thread while waiting).
    public func awaitResponse(id: JSONRPCID, timeout: Double? = 5, notifyPeerOnCancel: Bool = false) async throws
        -> JSONRPCResponse
    {
        try await awaitResponse(
            id: id, timeout: timeout, notifyPeerOnCancel: notifyPeerOnCancel, extendingDeadline: nil)
    }

    /// An optional host deadline can extend a finite timeout. The host must bound its extensions.
    public func awaitResponse(
        id: JSONRPCID, timeout: Double?, notifyPeerOnCancel: Bool,
        extendingDeadline: (@Sendable () -> Date?)?
    ) async throws -> JSONRPCResponse {
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let waiter = OneShotResponseWaiter(continuation)
                guard self.registerCallback(id: id, token: token, handler: waiter.resume(with:)) else { return }
                if Task.isCancelled {
                    self.cancelPendingRequest(id, waiterToken: token, notifyPeer: notifyPeerOnCancel)
                }
                if let timeout, timeout.isFinite {
                    let startedAt = ContinuousClock.now
                    let startedDate = Date()
                    let timer = Task.detached { [weak self] in
                        var delay = max(0, timeout)
                        while true {
                            try? await Task.sleep(until: startedAt + .seconds(delay))
                            guard !Task.isCancelled else { return }
                            guard let extensionDate = extendingDeadline?() else { break }
                            let extendedDelay = extensionDate.timeIntervalSince(startedDate)
                            guard extendedDelay.isFinite, extendedDelay > delay else { break }
                            delay = extendedDelay
                        }
                        let error = JSONRPCConnectionError.failure("Deadline exceeded; outcome unknown")
                        _ = self?.cancelPendingRequest(
                            id, waiterToken: token, error: error, notifyPeer: notifyPeerOnCancel)
                    }
                    waiter.attachTimeout(timer)
                }
            }
        } onCancel: {
            self.cancelPendingRequest(id, waiterToken: token, notifyPeer: notifyPeerOnCancel)
        }
    }

    // MARK: - Inbound Queue Observation (Requests & Notifications)

    /// Drains all currently buffered inbound requests and notifications in wire order, releasing backpressure.
    public func drainInbound() -> (messages: [JSONRPCInboundMessage], ended: Bool, failure: String?) {
        lock.withLock {
            let batch = inboundMessages
            inboundMessages = []
            inboundSizes = []
            inboundBytes = 0
            lock.broadcast()
            return (batch, stdoutFinished, protocolFailure.map(String.init(describing:)))
        }
    }

    /// Waits up to `timeout` seconds for at least one inbound message (or EOF/failure/closing), then drains the batch.
    public func waitInbound(timeout: Double = 0.05) -> (
        messages: [JSONRPCInboundMessage], ended: Bool, failure: String?
    ) {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        return lock.withLock {
            while inboundMessages.isEmpty && !stdoutFinished && !streamClosing && protocolFailure == nil
                && Date() < deadline
            {
                lock.wait(until: deadline)
            }
            let batch = inboundMessages
            inboundMessages = []
            inboundSizes = []
            inboundBytes = 0
            lock.broadcast()
            return (batch, stdoutFinished, protocolFailure.map(String.init(describing:)))
        }
    }

    /// Wait without claiming frames when a caller also serializes response dispatch.
    public func waitForInboundActivity(timeout: Double) {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        lock.withLock {
            while inboundMessages.isEmpty && !stdoutFinished && !streamClosing && protocolFailure == nil
                && Date() < deadline
            {
                lock.wait(until: deadline)
            }
        }
    }

    /// Ordered, single-consumer sequence. The next message is removed only on demand.
    public func inboundStream() -> InboundMessages { InboundMessages(connection: self) }

    public struct InboundMessages: AsyncSequence, Sendable {
        public typealias Element = JSONRPCInboundMessage
        fileprivate let connection: JSONRPCConnection

        public struct AsyncIterator: AsyncIteratorProtocol {
            fileprivate let connection: JSONRPCConnection

            public mutating func next() async -> Element? {
                await connection.nextInbound()
            }
        }

        public func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(connection: connection)
        }
    }

    private func nextInbound() async -> JSONRPCInboundMessage? {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let (ready, message): (Bool, JSONRPCInboundMessage?) = lock.withLock {
                    if Task.isCancelled || inboundWaiter != nil { return (true, nil) }
                    if !inboundMessages.isEmpty {
                        let next = inboundMessages.removeFirst()
                        inboundBytes -= inboundSizes.removeFirst()
                        lock.broadcast()
                        return (true, next)
                    }
                    if stdoutFinished || streamClosing || protocolFailure != nil { return (true, nil) }
                    inboundWaiter = (id, continuation)
                    return (false, nil)
                }
                if ready { continuation.resume(returning: message) }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> InboundWaiter? in
                guard inboundWaiter?.id == id else { return nil }
                return takeInboundWaiter()
            }
            waiter?.resume(returning: nil)
        }
    }

    // The connection lock protects claiming a waiter. Resume only after unlocking,
    // because cancellation can call back into the connection.
    private func takeInboundWaiter() -> InboundWaiter? {
        defer { inboundWaiter = nil }
        return inboundWaiter?.continuation
    }

    public func close() {
        let (inbound, orphanedHandlers) = lock.withLock {
            streamClosing = true
            markTransportEnding()
            let waiter = takeInboundWaiter()
            let handlers = finishPendingWaiters()
            lock.broadcast()
            return (waiter, handlers)
        }
        deliverCancellation(incomingRequests.disconnect(), sendResponse: false)
        elicitationTimeline.clear()
        inbound?.resume(returning: nil)
        if !orphanedHandlers.isEmpty {
            let error = JSONRPCConnectionError.failure("Connection is closing")
            callbackQueue.async {
                for handler in orphanedHandlers { handler(.failure(error)) }
            }
        }

        transport.close()
    }

    public func trace() -> [JSONRecord] { lock.withLock { timeline } }

    private func readFrames() {
        do {
            try transport.readFrames { frames in
                // Stdio supplies one 64 KiB read plus any prior partial frame.
                // Bound injected batches to the same envelope before decoding.
                let batchOverhead = 65_536
                guard frames.count <= batchOverhead,
                    frames.reduce(0, { $0 + $1.count }) - maximumRecordBytes <= batchOverhead
                else {
                    throw JSONRPCConnectionError.failure("Protocol frame batch exceeds size limit")
                }
                // Reserve orders for the whole read before decoding or dispatch can
                // wait. An older batch may still be draining at the next write.
                let firstOrder = receiveOrderLock.withLock {
                    receivedCount += frames.count
                    return receivedCount - frames.count + 1
                }
                for (index, frame) in frames.enumerated() {
                    if isTransportEnding { return }
                    guard !frame.isEmpty, frame.count <= maximumRecordBytes else {
                        throw JSONRPCConnectionError.failure("Protocol frame batch exceeds size limit")
                    }
                    if let message = try decodeInboundFrame(frame) {
                        try routeInboundFrame(message, order: firstOrder + index, recordBytes: frame.count)
                    }
                }
            }
        } catch {
            failProtocol(error)
        }

        let (inbound, remainingHandlers, failure) = lock.withLock {
            stdoutFinished = true
            markTransportEnding()
            let waiter = takeInboundWaiter()
            let handlers = finishPendingWaiters()
            let failure = protocolFailure ?? JSONRPCConnectionError.failure("Protocol EOF before expected response")
            lock.broadcast()
            return (waiter, handlers, failure)
        }
        deliverCancellation(incomingRequests.disconnect(), sendResponse: false)
        elicitationTimeline.clear()
        inbound?.resume(returning: nil)
        if !remainingHandlers.isEmpty {
            callbackQueue.async {
                for handler in remainingHandlers { handler(.failure(failure)) }
            }
        }
    }

    private func decodeInboundFrame(_ frame: Data) throws -> JSONRPCWireFrame? {
        let json: Any
        do {
            json = try JSONRPCWireFrame.decodeJSON(frame)
        } catch {
            try sendFrameRejection(id: .null, code: ACPProtocol.ErrorCode.parseError, message: "Parse error")
            return nil
        }
        if let record = json as? JSONRecord {
            do {
                return try JSONRPCWireFrame.classifyDecoded(record)
            } catch {
                if record["method"] == nil, record["result"] != nil || record["error"] != nil { throw error }
                if record["jsonrpc"] as? String == "2.0", (record["method"] as? String)?.isEmpty == false,
                    record["result"] == nil, record["error"] == nil
                {
                    if record["id"] == nil { return nil }
                    if let id = JSONRPCID(jsonValue: record["id"]) {
                        try sendFrameRejection(
                            id: id, code: ACPProtocol.ErrorCode.invalidParams, message: "Invalid params")
                        return nil
                    }
                }
            }
        }
        try sendFrameRejection(id: .null, code: ACPProtocol.ErrorCode.invalidRequest, message: "Invalid Request")
        return nil
    }

    private func sendFrameRejection(id: JSONRPCID, code: Int, message: String) throws {
        guard !incomingRequests.hasPending(id) else {
            throw JSONRPCConnectionError.failure("Rejected frame overlaps an active inbound request ID")
        }
        try sendObject(
            ["jsonrpc": "2.0", "id": id.jsonValue, "error": ["code": code, "message": message]],
            kind: "error_response", method: nil, id: id)
    }

    private func routeInboundFrame(_ frame: JSONRPCWireFrame, order: Int, recordBytes: Int) throws {
        if case .response(let response) = frame, response.id == .null {
            try lock.withLock {
                // Keep the correlation through local cancellation until the peer replies.
                guard awaitingWireNullResponse else {
                    // A null ID can also signal an error with no identifiable request.
                    if let error = response.error { throw JSONRPCConnectionError.failure(error.description) }
                    throw JSONRPCConnectionError.failure("Malformed JSON-RPC response ID or result")
                }
                awaitingWireNullResponse = false
            }
        }
        let (observer, receipt, matchedCreation) = lock.withLock {
            () -> (WireObserver?, Result<String, ACPClientError>?, String?) in
            guard case .response(let response) = frame else { return (wireObserver, nil, nil) }
            let receipt = sessionControls?.takeCreationReceipt(response, order: order, knownSessions: knownSessions)
            let created = try? receipt?.get()
            // Reserve the ID across subagent projection. Publish or release it before exposing the response.
            observedCreationID = created.map { Data($0.utf8) }
            let matched = pendingRequests[response.id] == .sent && responses[response.id] == nil
            if matched, wireObserver != nil || receipt != nil { observedResponses.insert(response.id) }
            return (wireObserver, receipt, matched ? created : nil)
        }
        // Project protocol state in reader order before exposing the frame. Keep the
        // RPC lock free so protocol admission can take a receive-order watermark.
        let subagentProjection: ACPSubagentProjection
        var creation = receipt
        do {
            subagentProjection = try observer?(frame, order, matchedCreation) ?? .unprocessed
        } catch ACPClientError.reusedSessionID where matchedCreation != nil {
            creation = .failure(.reusedSessionID)
            subagentProjection = .unprocessed
        } catch {
            if case .response(let response) = frame {
                lock.withLock {
                    observedResponses.remove(response.id)
                    observedCreationID = nil
                }
            }
            throw error
        }

        switch frame {
        case .response(var response):
            finishDetachedSession(incomingRequests.observeResponse(response, retire: retireSessionState))
            response.receiveOrder = order
            let delivery: Result<JSONRPCResponse, Error>
            if case .failure(let failure)? = creation {
                delivery = .failure(failure)
            } else {
                delivery = .success(response)
            }
            let matchedHandler: ResponseHandler? = lock.withLock {
                sessionControls?.observeSetterReceipt(response)
                if let restored = sessionControls?.takeRestorationIdentity(response) {
                    knownSessions.insert(restored)
                }
                appendTimeline(
                    direction: "receive", kind: response.isError ? "error_response" : "response", method: nil,
                    id: response.id)
                observedResponses.remove(response.id)
                if case .success(let session)? = creation { knownSessions.insert(Data(session.utf8)) }
                observedCreationID = nil
                guard pendingRequests[response.id] == .sent, responses[response.id] == nil else { return nil }
                let boundary = responseBoundaries.removeValue(forKey: response.id)
                switch delivery {
                case .success:
                    sessionControls?.observe(response)
                    boundary?.record(response)
                case .failure:
                    sessionControls?.abandon(response.id)
                }
                if let handler = responseWaiters[response.id]?.handler {
                    responseWaiters.removeValue(forKey: response.id)
                    pendingRequests.removeValue(forKey: response.id)
                    return handler
                }
                responses[response.id] = delivery
                lock.broadcast()
                return nil
            }
            if let matchedHandler {
                callbackQueue.async { matchedHandler(delivery) }
            }

        case .request(var request):
            request.receiveOrder = order
            let capabilities = lock.withLock {
                guard let advertisement = reverseAdvertisement, order > advertisement.startOrder else {
                    return ACPReverseCapabilities.none
                }
                return advertisement.capabilities
            }
            let validElicitation = request.clientMethod == .elicit && elicitationTimeline.permits(request)
            if validElicitation {
                switch elicitationTimeline.registerURL(request) {
                case .allowed: break
                case .duplicateRequest: throw JSONRPCConnectionError.failure("Duplicate inbound request ID")
                case .duplicateElicitation:
                    request.elicitationPreflightError = JSONRPCError(
                        code: ACPProtocol.ErrorCode.invalidParams, message: "Duplicate elicitationId")
                case .full:
                    request.elicitationPreflightError = JSONRPCError(
                        code: ACPProtocol.ErrorCode.internalError,
                        message: "Too many outstanding URL elicitations")
                }
            }
            if incomingRequests.isEnabled {
                let (handle, cancellation) = try incomingRequests.register(
                    request, rpc: self,
                    isTurnInteraction: request.clientMethod == .requestPermission
                        || (validElicitation && request.elicitationPreflightError == nil))
                guard let handle else { return }
                if let cancellation {
                    deliverCancellation([cancellation])
                    return
                }
                request.managed = handle
            }
            guard capabilities.permits(request.clientMethod) else {
                let code = ACPProtocol.ErrorCode.methodNotFound
                let message = "Client capability not enabled"
                if let handle = request.managed {
                    try respond(to: handle, errorCode: code, message: message, data: nil)
                } else {
                    try sendFrameRejection(id: request.id, code: code, message: message)
                }
                return
            }
            enqueueInbound(
                .request(request), recordBytes: recordBytes, kind: "request", method: request.method, id: request.id)

        case .notification(var notification):
            notification.receiveOrder = order
            notification.subagentProjection = subagentProjection
            lock.withLock { sessionControls?.observe(notification, bytes: recordBytes) }
            if notification.method == ACPProtocol.Method.elicitationComplete {
                switch elicitationTimeline.consumeCompletion(notification) {
                case .ignored: return
                case .deliver(let owner): notification.requestScopedElicitationOwner = owner
                }
            }
            if incomingRequests.isEnabled {
                if notification.method == ACPProtocol.Method.cancelRequest,
                    let id = JSONRPCID(jsonValue: notification.params["requestId"]),
                    let cancellation = incomingRequests.cancelRequest(id)
                {
                    deliverCancellation([cancellation])
                } else if notification.method == ACPProtocol.Method.sessionUpdate,
                    let update = notification.params["update"] as? JSONRecord,
                    update["sessionUpdate"] as? String == "subagent_update",
                    let id = update["sessionId"] as? String,
                    let parent = notification.params["sessionId"] as? String,
                    let child = ACPSubagentUpdate(update), let isIdle = child.reportsIdle
                {
                    deliverCancellation(
                        incomingRequests.observeChildState(
                            sessionID: id, parentID: parent, isIdle: isIdle, cancelled: child.reportsCancellation,
                            receiveOrder: order))
                }
            }
            enqueueInbound(
                .notification(notification), recordBytes: recordBytes, kind: "notification",
                method: notification.method,
                id: nil)
        }
    }

    private func enqueueInbound(
        _ message: JSONRPCInboundMessage, recordBytes: Int, kind: String, method: String, id: JSONRPCID?
    ) {
        let delivery = lock.withLock { () -> (InboundWaiter, JSONRPCInboundMessage)? in
            while !streamClosing && protocolFailure == nil && !inboundMessages.isEmpty
                && (inboundMessages.count >= maximumQueueCount || inboundBytes + recordBytes > maximumQueueBytes)
            {
                lock.wait()
            }
            guard !streamClosing, protocolFailure == nil else { return nil }
            defer { lock.broadcast() }
            appendTimeline(direction: "receive", kind: kind, method: method, id: id)
            if let waiter = takeInboundWaiter() { return (waiter, message) }
            inboundMessages.append(message)
            inboundSizes.append(recordBytes)
            inboundBytes += recordBytes
            return nil
        }
        if let (waiter, message) = delivery { waiter.resume(returning: message) }
    }

    var terminalFailure: (any Error)? { lock.withLock { protocolFailure } }

    private func failProtocol(_ reason: any Error) {
        let (inbound, handlers) = lock.withLock {
            if protocolFailure == nil { protocolFailure = reason }
            markTransportEnding()
            let waiter = takeInboundWaiter()
            let drained = finishPendingWaiters()
            lock.broadcast()
            return (waiter, drained)
        }
        deliverCancellation(incomingRequests.disconnect(), sendResponse: false)
        inbound?.resume(returning: nil)
        if !handlers.isEmpty {
            callbackQueue.async {
                for handler in handlers { handler(.failure(reason)) }
            }
        }
    }

    // Keep already-received responses claimable. Requests without a response
    // no longer own an ID after a terminal failure.
    private func finishPendingWaiters() -> [ResponseHandler] {
        let handlers = responseWaiters.values.compactMap(\.handler)
        responseWaiters = responseWaiters.filter { responses[$0.key] != nil }
        responseBoundaries.removeAll()
        observedResponses.removeAll()
        sessionControls = nil
        pendingRequests = pendingRequests.filter { responses[$0.key] != nil }
        return handlers
    }

    private func appendTimeline(direction: String, kind: String, method: String?, id: JSONRPCID?) {
        if timeline.count >= 1_024 { timeline.removeFirst(512) }
        timeline.append([
            "direction": direction,
            "elapsedSeconds": Date().timeIntervalSince(started),
            "kind": kind,
            "method": method ?? NSNull(),
            "id": id?.jsonValue ?? NSNull(),
        ])
    }
}
