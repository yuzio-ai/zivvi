import CoreFoundation
import Darwin
import Foundation
import OrchestrationCore

/// One host-issued lease and one listener per work session opening. Nothing is shared
/// with the ACP transport pool. The random address is carried only in ACP setup.
final class TaskMCPServer: @unchecked Sendable {
    let socketPath: String
    private let directory: String
    private let listener: DispatchSourceRead
    private let workingDirectory: String?
    private let domain: any TaskWorkspace
    private let access: WorkAccess
    private let guidance: SemanticGuidanceChannel?
    private let onEvent: @Sendable (TaskToolEvent) -> Void
    private let lock = NSLock()
    private enum State { case opening, active, revoked }
    private var state: State = .opening
    private var clients = Set<Int32>()
    private let admission = TaskMCPAdmission()

    init(domain: any TaskWorkspace, access: WorkAccess, workingDirectory: String? = nil, guidance: SemanticGuidanceChannel? = nil,
         onEvent: @escaping @Sendable (TaskToolEvent) -> Void) throws {
        guard access.binding != nil, case .agent = access.author else { throw WorkRefusal.forbidden }
        self.guidance = guidance
        self.domain = domain
        self.workingDirectory = workingDirectory
        self.access = access
        self.onEvent = onEvent
        directory = "/tmp/zivvi-task-" + UUID().uuidString
        socketPath = directory + "/mcp"
        guard mkdir(directory, 0o700) == 0 else { throw POSIXError(.EIO) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        do {
            guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
            let path = Array(socketPath.utf8) + [0]
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0, chmod(socketPath, 0o600) == 0, listen(fd, 4) == 0 else { throw POSIXError(.EIO) }
        } catch {
            if fd >= 0 { close(fd) }
            unlink(socketPath)
            rmdir(directory)
            throw error
        }
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "Zivvi.TaskMCP.accept"))
        listener.setEventHandler { [weak self] in self?.acceptClients(fd) }
        listener.setCancelHandler { close(fd) }
        listener.resume()
    }

    var isActive: Bool { lock.withLock { state == .active } }

    func activate() {
        lock.withLock { if state == .opening { state = .active } }
    }

    func revoke() {
        // The store checks the same handle under its transaction lock. When this returns
        // even a request already waiting for the store can no longer commit.
        access.revoke()
        guidance?.revoke()
        lock.withLock {
            guard state != .revoked else { return }
            state = .revoked
            listener.cancel()
            for fd in clients { shutdown(fd, SHUT_RDWR) }
            unlink(socketPath)
            rmdir(directory)
        }
    }

    deinit { revoke() }

    private func acceptClients(_ listenerFD: Int32) {
        // Bound work per dispatch so cancellation is serviced under connection churn.
        for _ in 0..<8 {
            let fd = accept(listenerFD, nil, nil)
            guard fd >= 0 else { return }
            var uid: uid_t = 0
            var gid: gid_t = 0
            var enabled: Int32 = 1
            guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
                  fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, 0) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  lock.withLock({ state != .revoked && clients.count < 4 && clients.insert(fd).inserted }) else {
                close(fd)
                continue
            }
            let session = TaskMCPProtocol(admission: admission)
            Task { [weak self] in
                // The descriptor stays owned by this reader until it has left both
                // read and write. shutdown in revoke only wakes it and cannot recycle it.
                defer {
                    if let self { _ = self.lock.withLock { self.clients.remove(fd) } }
                    close(fd)
                }
                var buffer = Data()
                while let chunk = await TaskMCPSocket.read(fd) {
                    buffer.append(chunk)
                    while let newline = buffer.firstIndex(of: 10) {
                        guard buffer.distance(from: buffer.startIndex, to: newline) <= Self.maxFrame,
                              let self else { return }
                        let data = Data(buffer[..<newline])
                        buffer.removeSubrange(...newline)
                        let state = self.lock.withLock { self.state }
                        guard state != .revoked else { return }
                        let reply = await session.reply(to: data, domain: self.domain, access: self.access,
                                                        active: state == .active, guidance: self.guidance, directory: self.workingDirectory, event: self.onEvent)
                        if let reply {
                            guard await TaskMCPSocket.write(reply, to: fd) else { return }
                            if let event = session.deliveryEvent { self.onEvent(event) }
                        }
                    }
                    if buffer.count > Self.maxFrame { return }
                }
            }
        }
    }

    private static let maxFrame = 128 * 1024
}

private enum TaskMCPSocket {
    // Blocking system calls run off the Swift cooperative pool. Each listener admits
    // at most four clients and processes requests in order per client.
    static func read(_ fd: Int32) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var bytes = [UInt8](repeating: 0, count: 8192)
                var count: Int
                repeat { count = Darwin.read(fd, &bytes, bytes.count) } while count < 0 && errno == EINTR
                continuation.resume(returning: count > 0 ? Data(bytes.prefix(count)) : nil)
            }
        }
    }

    static func write(_ data: Data, to fd: Int32) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let success = data.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { return true }
                    var offset = 0
                    while offset < bytes.count {
                        let count = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                        if count < 0 && errno == EINTR { continue }
                        guard count > 0 else { return false }
                        offset += count
                    }
                    return true
                }
                continuation.resume(returning: success)
            }
        }
    }
}

/// All clients of one grant share a sliding ten-second window. Recovery has its own
/// quota, so a burst of submissions cannot prevent the lookup of their receipts.
private final class TaskMCPAdmission: @unchecked Sendable {
    private let lock = NSLock()
    private var ordinary: [ContinuousClock.Instant] = []
    private var recovery: [ContinuousClock.Instant] = []

    func retryAfterMilliseconds(for tool: TaskMCPTool?) -> Int? {
        lock.withLock {
            if tool == .outcome { return Self.take(from: &recovery, limit: 12) }
            return Self.take(from: &ordinary, limit: 32)
        }
    }

    private static func take(from timestamps: inout [ContinuousClock.Instant], limit: Int) -> Int? {
        let now = ContinuousClock.now
        let interval = Duration.seconds(10)
        timestamps.removeAll { $0.duration(to: now) >= interval }
        if timestamps.count == limit, let first = timestamps.first {
            let remaining = now.duration(to: first.advanced(by: interval))
            return max(1, Int(ceil(remaining / .milliseconds(1))))
        }
        timestamps.append(now)
        return nil
    }
}

/// MCP initialization belongs to the individual stdio connection, independently of
/// the ACP work lease. Only unprivileged discovery and guidance are available early.
private final class TaskMCPProtocol {
    private enum Stage { case fresh, initializing, ready }
    private var stage: Stage = .fresh
    private(set) var deliveryEvent: TaskToolEvent?
    private let admission: TaskMCPAdmission
    private var supportsStructuredContent = false
    // The March 2025 revision requires JSON-RPC batching; this transport uses single frames.
    private let versions = ["2025-11-25", "2025-06-18", "2024-11-05"]

    init(admission: TaskMCPAdmission) { self.admission = admission }

    func reply(to data: Data, domain: any TaskWorkspace, access: WorkAccess, active: Bool,
               guidance: SemanticGuidanceChannel?, directory: String?,
               event: @Sendable (TaskToolEvent) -> Void) async -> Data? {
        deliveryEvent = nil
        let json: Any
        do { json = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) }
        catch { return rpcError(NSNull(), -32700, "Parse error") }
        guard let frame = json as? [String: Any], frame["jsonrpc"] as? String == "2.0",
              let method = frame["method"] as? String else { return rpcError(NSNull(), -32600, "Invalid request") }
        guard let id = frame["id"] else {
            if method == "notifications/initialized", stage == .initializing { stage = .ready }
            return nil
        }
        let number = id as? NSNumber
        guard id is String || (number.map { CFGetTypeID($0) != CFBooleanGetTypeID() } == true && id is Int) else {
            return rpcError(NSNull(), -32600, "Invalid request id")
        }
        let params: [String: Any]
        if let raw = frame["params"] {
            guard let object = raw as? [String: Any] else { return rpcError(id, -32602, "Invalid parameters") }
            params = object
        } else { params = [:] }
        var result: [String: Any]
        switch method {
        case "initialize":
            guard stage == .fresh, let requested = params["protocolVersion"] as? String,
                  params["capabilities"] is [String: Any], let info = params["clientInfo"] as? [String: Any],
                  info["name"] is String, info["version"] is String else { return rpcError(id, -32602, "Invalid initialization") }
            stage = .initializing
            let negotiated = versions.contains(requested) ? requested : versions[0]
            supportsStructuredContent = negotiated >= "2025-06-18"
            result = ["protocolVersion": negotiated,
                      "capabilities": ["tools": [String: Any]()],
                      "serverInfo": ["name": "zivvi-task", "version": "1"],
                      "instructions": guidance == nil
                        ? "When the user intends to manage tracked work, read task_management_skill and task_context."
                        : "Read task_management_skill for optional suggestions from published plans. Creating a task needs a separate user confirmation."]
        case "ping": result = [:]
        case "tools/list" where stage == .ready:
            deliveryEvent = .discovered
            result = ["tools": (guidance == nil ? TaskMCPTool.workspace : TaskMCPTool.semantic).map(\.descriptor)]
        case "tools/call" where stage == .ready:
            let tool = (params["name"] as? String).flatMap(TaskMCPTool.init(rawValue:))
            if let delay = admission.retryAfterMilliseconds(for: tool) {
                guard let limited = try? TaskMCPTool.result(["status": "rateLimited", "retryAfterMilliseconds": delay],
                                                            error: true) else { return rpcError(id, -32603, "Tool unavailable") }
                result = limited
                break
            }
            guard let tool, (guidance == nil ? TaskMCPTool.workspace : TaskMCPTool.semantic).contains(tool),
                  params["arguments"] == nil || params["arguments"] is [String: Any] else {
                return rpcError(id, -32602, "Unknown tool or invalid parameters")
            }
            do {
                result = try await tool.call(params["arguments"] as? [String: Any] ?? [:], domain: domain,
                                             access: access, active: active, guidance: guidance, directory: directory, event: event)
                if tool == .skill { deliveryEvent = .skillRead }
            } catch WorkContinuityError.stale(let current) {
                guard let body = try? TaskMCPTool.result(["status": "conflict", "current": current], error: true) else {
                    return rpcError(id, -32603, "Tool unavailable")
                }
                result = body
            } catch let refusal as WorkRefusal {
                guard let body = try? TaskMCPTool.refusal(refusal) else { return rpcError(id, -32603, "Tool unavailable") }
                result = body
            } catch {
                // Read failures can include store URLs. Keep diagnostics outside the wire.
                guard let body = try? TaskMCPTool.result(["status": "unavailable"], error: true) else {
                    return rpcError(id, -32603, "Tool unavailable")
                }
                result = body
            }
        case "tools/list", "tools/call": return rpcError(id, -32002, "Session is not initialized")
        default: return rpcError(id, -32601, "Method not found")
        }
        if method == "tools/call", !supportsStructuredContent { result.removeValue(forKey: "structuredContent") }
        return frameData(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func rpcError(_ id: Any, _ code: Int, _ message: String) -> Data? {
        frameData(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func frameData(_ frame: [String: Any]) -> Data? {
        guard var data = try? JSONSerialization.data(withJSONObject: frame) else { return nil }
        data.append(10)
        return data
    }
}
