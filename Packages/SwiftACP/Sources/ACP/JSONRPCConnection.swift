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

    private let maximumRecordBytes: Int
    private let maximumQueueCount: Int
    private let maximumQueueBytes: Int
    private let maximumPendingRequests = 64

    private typealias ResponseHandler = @Sendable (Result<JSONRPCResponse, Error>) -> Void
    private struct ResponseWaiter {
        let token: UUID
        let handler: ResponseHandler?
    }

    private var nextRequestID = 1
    private var issuedExplicitIDs = Set<JSONRPCID>()
    private var pendingRequests = Set<JSONRPCID>()
    private var queuedPeerCancellations = 0
    private var responses: [JSONRPCID: JSONRPCResponse] = [:]
    private var responseWaiters: [JSONRPCID: ResponseWaiter] = [:]

    private var inboundMessages: [JSONRPCInboundMessage] = []
    private var inboundSizes: [Int] = []
    private typealias InboundWaiter = CheckedContinuation<JSONRPCInboundMessage?, Never>
    private var inboundWaiter: (id: UUID, continuation: InboundWaiter)?
    private var inboundBytes = 0
    private var receivedCount = 0

    private var timeline: [JSONRecord] = []
    private var protocolFailure: (any Error)?

    private var stdoutFinished = false
    private var streamClosing = false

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
        lock.withLock { streamClosing || stdoutFinished || protocolFailure != nil }
    }

    private static func encodeObject(_ value: JSONRecord) throws -> Data {
        guard JSONSerialization.isValidJSONObject(value) else {
            throw JSONRPCConnectionError.failure("Invalid JSON-RPC payload")
        }
        return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private func sendObject(_ value: JSONRecord, kind: String, method: String?, id: JSONRPCID?,
                            writeGate: ACPWriteGate? = nil) throws {
        try writeFrame(Self.encodeObject(value), kind: kind, method: method, id: id, writeGate: writeGate)
    }

    private func writeFrame(_ data: Data, kind: String, method: String?, id: JSONRPCID?,
                            writeGate: ACPWriteGate?) throws {
        do {
            try transport.write(data, admitting: writeGate, isEnding: { self.isTransportEnding })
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
    public func sendRequest(method: String, params: JSONRecord? = nil, writeGate: ACPWriteGate? = nil,
                            register: ((JSONRPCID) throws -> Void)? = nil) throws -> JSONRPCID {
        let id = try reserveRequest()
        return try sendPreparedRequest(id: id, method: method, params: params, writeGate: writeGate, register: register)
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
            pendingRequests.insert(id)
            return id
        }
    }

    // Reserve from the usual in-flight budget before dispatching a blocking write.
    // A cancelled queued write keeps that reservation until the queue handles it.
    func sendAsyncRequest(method: String, params: sending JSONRecord? = nil) async throws -> JSONRPCID {
        try Task.checkCancellation()
        let id = try reserveRequest(requireOpenTransport: true)
        let cancellation = WriteCancellation()
        do {
            let frame = try Self.encodeObject(Self.requestPayload(id, method: method, params: params))
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    submissionQueue.async { [self] in
                        do {
                            try writeFrame(frame, kind: "request", method: method, id: id, writeGate: cancellation.admit)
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
            pendingRequests.insert(id)
        }
        return try sendPreparedRequest(id: id, method: method, params: params)
    }

    private func sendPreparedRequest(id: JSONRPCID, method: String, params: JSONRecord?,
                                     writeGate: ACPWriteGate? = nil, register: ((JSONRPCID) throws -> Void)? = nil) throws -> JSONRPCID {
        do {
            try register?(id)
            try sendObject(Self.requestPayload(id, method: method, params: params),
                           kind: "request", method: method, id: id, writeGate: writeGate)
            return id
        } catch {
            if let handler = discardRequest(id) {
                callbackQueue.async { handler(.failure(error)) }
            }
            throw error
        }
    }

    private static func requestPayload(_ id: JSONRPCID, method: String, params: JSONRecord?) -> JSONRecord {
        var payload: JSONRecord = ["jsonrpc": "2.0", "id": id.jsonValue, "method": method]
        payload["params"] = params
        return payload
    }

    @discardableResult
    private func discardRequest(_ id: JSONRPCID) -> ResponseHandler? {
        lock.withLock {
            pendingRequests.remove(id)
            responses.removeValue(forKey: id)
            let handler = responseWaiters.removeValue(forKey: id)?.handler
            lock.broadcast()
            return handler
        }
    }

    /// Sends a JSON-RPC 2.0 notification (no `id` member).
    public func sendNotification(method: String, params: JSONRecord? = nil) throws {
        var payload: JSONRecord = [
            "jsonrpc": "2.0",
            "method": method
        ]
        if let params {
            payload["params"] = params
        }
        try sendObject(payload, kind: "notification", method: method, id: nil)
    }

    /// Sends a JSON-RPC 2.0 success response echoing the exact raw `id` type (`Int` or `String`).
    public func sendResponse(id: JSONRPCID, result: Any) throws {
        let payload: JSONRecord = [
            "jsonrpc": "2.0",
            "id": id.jsonValue,
            "result": result
        ]
        try sendObject(payload, kind: "response", method: nil, id: id)
    }

    /// Sends a JSON-RPC 2.0 error response echoing the exact raw `id` type (`Int` or `String`).
    public func sendErrorResponse(id: JSONRPCID, code: Int, message: String, data: Any? = nil) throws {
        var errorObject: JSONRecord = [
            "code": code,
            "message": message
        ]
        if let data {
            errorObject["data"] = data
        }
        let payload: JSONRecord = [
            "jsonrpc": "2.0",
            "id": id.jsonValue,
            "error": errorObject
        ]
        try sendObject(payload, kind: "error_response", method: nil, id: id)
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
                    pendingRequests.remove(id)
                    return .success(response)
                }
            } else {
                if let failure = protocolFailure { return .failure(failure) }
                if streamClosing { return .failure(JSONRPCConnectionError.failure("Connection is closing")) }
                if stdoutFinished {
                    return .failure(JSONRPCConnectionError.failure("Protocol EOF before expected response"))
                }
                guard pendingRequests.contains(id) else { return .failure(CancellationError()) }
            }
            responseWaiters[id] = waiter
            return nil
        }
    }

    /// Cancels local waiting and optionally requests cancellation at the peer.
    /// A received response wins over a concurrent cancellation.
    @discardableResult
    public func cancelPendingRequest(_ id: JSONRPCID, error: Error = CancellationError(),
                                     notifyPeer: Bool = false) -> Bool {
        cancelPendingRequest(id, waiterToken: nil, error: error, notifyPeer: notifyPeer)
    }

    @discardableResult
    private func cancelPendingRequest(_ id: JSONRPCID, waiterToken: UUID?,
                                      error: Error = CancellationError(), notifyPeer: Bool) -> Bool {
        let deferPeerWrite = notifyPeer && waiterToken != nil
        let claim: (Bool, ResponseHandler?) = lock.withLock {
            guard responses[id] == nil,
                  waiterToken == nil || responseWaiters[id]?.token == waiterToken,
                  pendingRequests.remove(id) != nil else { return (false, nil) }
            let handler = responseWaiters.removeValue(forKey: id)?.handler
            // A deferred peer write occupies the same slot as its canceled request.
            if deferPeerWrite { queuedPeerCancellations += 1 }
            lock.broadcast()
            return (true, handler)
        }
        guard claim.0 else { return false }
        if let handler = claim.1 {
            callbackQueue.async { handler(.failure(error)) }
        }
        if deferPeerWrite {
            // A task cancellation handler can run on the actor calling Task.cancel().
            submissionQueue.async { [self] in
                defer { lock.withLock { queuedPeerCancellations -= 1 } }
                notifyPeerOfCancellation(id)
            }
        } else if notifyPeer {
            notifyPeerOfCancellation(id)
        }
        return true
    }

    private func notifyPeerOfCancellation(_ id: JSONRPCID) {
        try? sendNotification(method: "$/cancel_request", params: ["requestId": id.jsonValue])
    }

    public func hasPendingRequest(_ id: JSONRPCID) -> Bool {
        lock.withLock { pendingRequests.contains(id) && responses[id] == nil }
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
        defer { discardRequest(id) }
        let baseDeadline: Date? = timeout.isFinite ? Date().addingTimeInterval(timeout) : nil
        while true {
            let effectiveDeadline: Date?
            if let baseDeadline {
                effectiveDeadline = max(baseDeadline, extendingDeadline?() ?? baseDeadline)
            } else {
                effectiveDeadline = nil
            }

            let stepResult: Result<JSONRPCResponse, Error>? = lock.withLock {
                if let response = responses.removeValue(forKey: id) {
                    pendingRequests.remove(id)
                    return .success(response)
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
                if !pendingRequests.contains(id) {
                    return .failure(CancellationError())
                }
                let now = Date()
                if let effectiveDeadline, now >= effectiveDeadline {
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

    /// Async non-blocking await for a previously submitted request ID (holds no blocking thread while waiting).
    public func awaitResponse(id: JSONRPCID, timeout: Double? = 5, notifyPeerOnCancel: Bool = false) async throws -> JSONRPCResponse {
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let waiter = OneShotResponseWaiter(continuation)
                guard self.registerCallback(id: id, token: token, handler: waiter.resume(with:)) else { return }
                if Task.isCancelled {
                    self.cancelPendingRequest(id, waiterToken: token, notifyPeer: notifyPeerOnCancel)
                }
                if let timeout, timeout.isFinite {
                    let clamped = max(0, timeout)
                    let timer = Task.detached { [weak self] in
                        try? await Task.sleep(for: .seconds(clamped))
                        guard !Task.isCancelled else { return }
                        let error = JSONRPCConnectionError.failure("Deadline exceeded; outcome unknown")
                        _ = self?.cancelPendingRequest(id, waiterToken: token, error: error, notifyPeer: notifyPeerOnCancel)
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
    public func waitInbound(timeout: Double = 0.05) -> (messages: [JSONRPCInboundMessage], ended: Bool, failure: String?) {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        return lock.withLock {
            while inboundMessages.isEmpty && !stdoutFinished && !streamClosing && protocolFailure == nil && Date() < deadline {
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
            while inboundMessages.isEmpty && !stdoutFinished && !streamClosing && protocolFailure == nil && Date() < deadline {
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
            let waiter = takeInboundWaiter()
            let handlers = finishPendingWaiters()
            lock.broadcast()
            return (waiter, handlers)
        }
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
                      frames.allSatisfy({ !$0.isEmpty && $0.count <= maximumRecordBytes }),
                      frames.reduce(0, { $0 + $1.count }) - maximumRecordBytes <= batchOverhead else {
                    throw JSONRPCConnectionError.failure("Protocol frame batch exceeds size limit")
                }
                let records = try frames.map(JSONRPCWireFrame.decodeRecord)
                for (index, record) in records.enumerated() {
                    if isTransportEnding { return }
                    routeInboundFrame(try JSONRPCWireFrame.classifyDecoded(record), recordBytes: frames[index].count)
                }
            }
        } catch {
            failProtocol(error)
        }

        let (inbound, remainingHandlers, failure) = lock.withLock {
            stdoutFinished = true
            let waiter = takeInboundWaiter()
            let handlers = finishPendingWaiters()
            let failure = protocolFailure ?? JSONRPCConnectionError.failure("Protocol EOF before expected response")
            lock.broadcast()
            return (waiter, handlers, failure)
        }
        inbound?.resume(returning: nil)
        if !remainingHandlers.isEmpty {
            callbackQueue.async {
                for handler in remainingHandlers { handler(.failure(failure)) }
            }
        }
    }

    private func routeInboundFrame(_ frame: JSONRPCWireFrame, recordBytes: Int) {
        switch frame {
        case .response(var response):
            let matchedHandler: ResponseHandler? = lock.withLock {
                receivedCount += 1
                response.receiveOrder = receivedCount
                appendTimeline(direction: "receive", kind: response.isError ? "error_response" : "response", method: nil, id: response.id)
                if let handler = responseWaiters[response.id]?.handler {
                    responseWaiters.removeValue(forKey: response.id)
                    pendingRequests.remove(response.id)
                    return handler
                }
                if pendingRequests.contains(response.id), responses[response.id] == nil {
                    responses[response.id] = response
                    lock.broadcast()
                }
                return nil
            }
            if let matchedHandler {
                callbackQueue.async { [response] in matchedHandler(.success(response)) }
            }

        case .request(let request):
            enqueueInbound(.request(request), recordBytes: recordBytes, kind: "request", method: request.method, id: request.id)

        case .notification(let notification):
            enqueueInbound(.notification(notification), recordBytes: recordBytes, kind: "notification", method: notification.method, id: nil)
        }
    }

    private func enqueueInbound(_ message: JSONRPCInboundMessage, recordBytes: Int, kind: String, method: String, id: JSONRPCID?) {
        let delivery = lock.withLock { () -> (InboundWaiter, JSONRPCInboundMessage)? in
            receivedCount += 1
            while !streamClosing && protocolFailure == nil && !inboundMessages.isEmpty &&
                    (inboundMessages.count >= maximumQueueCount || inboundBytes + recordBytes > maximumQueueBytes) {
                lock.wait()
            }
            guard !streamClosing, protocolFailure == nil else { return nil }
            defer { lock.broadcast() }
            let ordered: JSONRPCInboundMessage
            if case .notification(var notification) = message {
                notification.receiveOrder = receivedCount
                ordered = .notification(notification)
            } else {
                ordered = message
            }
            appendTimeline(direction: "receive", kind: kind, method: method, id: id)
            if let waiter = takeInboundWaiter() { return (waiter, ordered) }
            inboundMessages.append(ordered)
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
            let waiter = takeInboundWaiter()
            let drained = finishPendingWaiters()
            lock.broadcast()
            return (waiter, drained)
        }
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
        pendingRequests = Set(responses.keys)
        return handlers
    }

    private func appendTimeline(direction: String, kind: String, method: String?, id: JSONRPCID?) {
        if timeline.count >= 1_024 { timeline.removeFirst(512) }
        timeline.append([
            "direction": direction,
            "elapsedSeconds": Date().timeIntervalSince(started),
            "kind": kind,
            "method": method ?? NSNull(),
            "id": id?.jsonValue ?? NSNull()
        ])
    }
}
