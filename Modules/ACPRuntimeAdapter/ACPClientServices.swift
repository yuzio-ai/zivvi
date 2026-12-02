import ACP
import Foundation
import AgentRuntimeCore
import ProcessSupervision

struct ACPDirectoryScope: Equatable, Sendable {
    let cwd: ACPProjectFiles
    let additional: [ACPProjectFiles]

    var roots: [ACPProjectFiles] { [cwd] + additional }
}

final class ACPClientServices: @unchecked Sendable {
    private let client: ACPClient
    private let configuration: ACPConfiguration
    private let files: [ACPProjectFiles]
    let advertisedPermissions: RuntimeACPClientPermissions
    private let lock = NSLock()
    private var terminals: [Data: ACPClientTerminal] = [:]
    private var releasedTerminals: [Data: ACPClientTerminal] = [:]
    private var releasedTerminalOrder: [Data] = []
    private var waiting: [UUID: JSONRPCRequest] = [:]
    private var closed = false
    private var closeDeadline: Date?
    private let isSubagent: Bool
    private var subagentScope: ACPDirectoryScope?

    var rootScope: ACPDirectoryScope { .init(cwd: files[0], additional: Array(files.dropFirst())) }

    init(client: ACPClient, configuration: ACPConfiguration,
         advertisedPermissions: RuntimeACPClientPermissions? = nil, isSubagent: Bool = false) {
        self.client = client
        self.configuration = configuration
        self.isSubagent = isSubagent
        self.advertisedPermissions = advertisedPermissions ?? configuration.effectiveClientPermissions
        files = [ACPProjectFiles(workspace: configuration.workspace)] +
            (configuration.effectiveSessionSetup.additionalDirectories ?? []).filter(ACPSessionSetupOptions.isAbsolutePath).map {
                if configuration.approvedAdditionalDirectories != nil { return ACPProjectFiles(approvedRoot: $0) }
                return ACPProjectFiles(workspace: URL(fileURLWithPath: $0, isDirectory: true))
            }
    }

    func embeddedTerminal(_ id: String) -> ACPClientTerminal? {
        let key = Data(id.utf8)
        return lock.withLock { terminals[key] ?? releasedTerminals[key] }
    }

    func setSubagentScope(_ scope: ACPDirectoryScope?) {
        lock.withLock { subagentScope = scope }
    }

    func confirmedPermissionDirectory() -> String? {
        guard let scope = lock.withLock({ subagentScope }) else { return nil }
        return try? withWorkingDirectory(nil) { _ in scope.cwd.declaredRoot }
    }

    private func allows(_ permission: RuntimeACPClientPermissions) -> Bool {
        advertisedPermissions.contains(permission) && configuration.effectiveClientPermissions.contains(permission)
    }

    func handle(_ request: JSONRPCRequest, sessionID: String?, broker: ACPInteractionBroker,
                recoveryReadScope: ACPDirectoryScope? = nil) {
        guard let managed = request.managed, !managed.isCancelled else { return }
        let permission: RuntimeACPClientPermissions
        switch request.clientMethod {
        case .readTextFile: permission = .readFiles
        case .writeTextFile: permission = .writeFiles
        case .createTerminal, .terminalOutput, .waitForTerminal, .killTerminal, .releaseTerminal:
            permission = .terminals
        default:
            error(request, code: -32601, message: "Unknown client method")
            return
        }
        guard allows(permission) else {
            error(request, code: -32601, message: "Client capability not enabled")
            return
        }
        guard let sessionID, request.sessionID?.utf8.elementsEqual(sessionID.utf8) == true else {
            error(request, code: -32002, message: "Unknown session")
            return
        }
        guard lock.withLock({ !closed }) else {
            error(request, code: ACPProtocol.ErrorCode.resourceNotFound, message: "Session is closing")
            return
        }
        do {
            switch request.clientMethod {
            case .readTextFile:
                let line = try Self.lineCount(request.params, "line", minimum: 1)
                let limit = try Self.lineCount(request.params, "limit", minimum: 0)
                let path = try Self.string(request.params, "path")
                let content = try withFileTarget(path, recoveryReadScope: recoveryReadScope) {
                    try $0.read(line: line, limit: limit)
                }
                try client.respond(to: request, result: ["content": content])
            case .writeTextFile:
                try write(request, broker: broker)
            default:
                try terminalRequest(request)
            }
        } catch {
            respondToError(request, error: error)
        }
    }

    private func finishWrite(
        _ request: JSONRPCRequest, path: String, content: String, approved: ACPProjectFiles.WriteApproval,
        payload: Record
    ) throws {
        let outcome = payload["outcome"] as? Record
        if outcome?["outcome"] as? String == "cancelled" {
            try client.respond(to: request, errorCode: ACPProtocol.ErrorCode.requestCancelled, message: "Request cancelled")
        } else if outcome?["optionId"] as? String == "write", allows(.writeFiles),
                  lock.withLock({ !closed }) {
            do {
                try withFileTarget(path) { target in
                    try target.write(content, expected: .approval(approved)) {
                        _ = try authorizedRoots(for: target)
                        guard allows(.writeFiles), lock.withLock({ !closed }) else { throw Failure.writeDenied }
                        try request.managed?.claimExecution()
                    }
                }
            } catch let cancelled as CancellationError {
                throw cancelled
            } catch {
                respondToError(request, error: error)
                return
            }
            try client.respond(to: request, result: [:] as Record)
        } else {
            try client.respond(to: request, errorCode: -32001, message: "File write denied")
        }
    }

    func cancelPendingTerminalWaits() {
        let requests = lock.withLock { waiting.values.filter { $0.clientMethod == .waitForTerminal } }
        for request in requests { request.managed?.cancel() }
    }

    func close() -> Bool {
        let deadline = Date().addingTimeInterval(5)
        let active = lock.withLock {
            closed = true
            closeDeadline = deadline
            return Array(terminals.values)
        }
        cancelPendingTerminalWaits()
        for terminal in active { terminal.terminate() }
        for terminal in active { _ = try? terminal.wait { Date() >= deadline } }
        return active.allSatisfy(\.didConfirmCleanup)
    }

    private func write(_ request: JSONRPCRequest, broker: ACPInteractionBroker) throws {
        let path = try Self.string(request.params, "path")
        guard let content = request.params["content"] as? String, content.utf8.count <= ACPProjectFiles.maximumBytes else {
            throw Failure.invalidParameters
        }
        let pending = try withFileTarget(path) { target -> ACPProjectFiles.WriteApproval? in
            let identity = try target.identity()
            if try target.requiresConfirmation(roots: authorizedRoots(for: target)) {
                return try target.writeApproval(expected: identity)
            }
            try target.write(content, expected: .identity(identity)) {
                if try target.requiresConfirmation(roots: authorizedRoots(for: target)) {
                    throw ACPProjectFiles.Failure.confirmationRequired
                }
                try request.managed?.claimExecution()
            }
            return nil
        }
        if let pending {
            let previousText = try pending.contents.map { bytes in
                guard let text = String(data: bytes, encoding: .utf8) else { throw ACPProjectFiles.Failure.fileUnavailable }
                return text
            }
            guard (pending.contents?.count ?? 0) + content.utf8.count <= ACPInteractionBroker.maximumApprovalPayloadBytes else {
                throw Failure.approvalTooLarge
            }
            var diff: Record = ["type": "diff", "path": path, "newText": content]
            diff["oldText"] = previousText
            var approval: Record = [
                "toolCall": [
                    "title": String(localized: "批准写入项目配置文件", bundle: #bundle),
                    "kind": "edit", "locations": [["path": path]],
                    "content": [diff]
                ] as Record,
                "options": [
                    ["optionId": "write", "kind": "allow_once", "name": String(localized: "允许写入", bundle: #bundle)],
                    ["optionId": "deny", "kind": "reject_once", "name": String(localized: "拒绝", bundle: #bundle)]
                ]
            ]
            approval["sessionId"] = request.sessionID
            // A host-generated write approval does not have an Agent tool call ID.
            var toolCall = approval["toolCall"] as? Record ?? [:]
            toolCall["toolCallId"] = "local-write:" + UUID().uuidString
            approval["toolCall"] = toolCall
            let sessionDirectory = lock.withLock { subagentScope?.cwd.declaredRoot } ?? configuration.workspace.path
            try broker.accept(id: request.id, params: approval, workingDirectory: sessionDirectory,
                              managed: request.managed) { [self] payload in
                try finishWrite(request, path: path, content: content, approved: pending, payload: payload)
            }
            return
        }
        try client.respond(to: request, result: [:] as Record)
    }

    private func terminalRequest(_ request: JSONRPCRequest) throws {
        if request.clientMethod == .createTerminal {
            try createTerminal(request)
            return
        }
        guard let terminalID = request.params["terminalId"] as? String else { throw Failure.invalidParameters }
        let id = Data(terminalID.utf8)
        guard let terminal = lock.withLock({ terminals[id] }) else { throw Failure.unknownTerminal }
        switch request.clientMethod {
        case .terminalOutput:
            try client.respond(to: request, result: terminal.snapshot())
        case .waitForTerminal:
            try respondAfterExit(request, terminal: terminal, terminate: false)
        case .killTerminal:
            try respondAfterExit(request, terminal: terminal, terminate: true)
        case .releaseTerminal:
            // Keep ownership until the child and its descendants have exited.
            try respondAfterExit(request, terminal: terminal, terminate: true, releasedID: id)
        default:
            throw Failure.invalidParameters
        }
    }

    private func directoryScope() throws -> ACPDirectoryScope? {
        let scope = lock.withLock { subagentScope }
        if isSubagent, scope == nil { throw Failure.scopeUnconfirmed }
        return scope
    }

    private func matchingRoot(_ path: String, childScope: ACPDirectoryScope?, directory: Bool = false) throws -> ACPProjectFiles {
        let candidates = files + (childScope?.roots ?? [])
        guard let root = candidates.compactMap({ root in
            root.matchingPrefixLength(path, directory: directory).map { (root, $0) }
        }).max(by: { $0.1 < $1.1 })?.0 else {
            throw ACPProjectFiles.Failure.outsideWorkspace
        }
        return root
    }

    private func withFileTarget<T>(_ path: String, recoveryReadScope: ACPDirectoryScope? = nil,
                                   _ body: (ACPProjectFiles.Target) throws -> T) throws -> T {
        let root = try matchingRoot(path, childScope: recoveryReadScope ?? directoryScope())
        return try root.withTarget(path) { target in
            _ = try authorizedRoots(for: target, recoveryReadScope: recoveryReadScope)
            return try body(target)
        }
    }

    private func authorizedRoots(for target: ACPProjectFiles.Target,
                                 recoveryReadScope: ACPDirectoryScope? = nil) throws -> [ACPProjectFiles] {
        let path = try target.resolvedPath()
        let hostRoots = files.filter { $0.containsResolvedFile(path) }
        let childRoots = try (recoveryReadScope ?? directoryScope())?.roots.filter { $0.containsResolvedFile(path) }
        guard !hostRoots.isEmpty, childRoots?.isEmpty != true else { throw ACPProjectFiles.Failure.outsideWorkspace }
        return hostRoots + (childRoots ?? [])
    }

    private func withWorkingDirectory<T>(_ requested: String?, _ body: (Int32) throws -> T) throws -> T {
        let childScope = try directoryScope()
        let path = requested ?? childScope?.cwd.declaredRoot ?? files[0].declaredRoot
        let root = try matchingRoot(path, childScope: childScope, directory: true)
        return try root.withWorkingDirectory(path) { descriptor, resolved in
            guard files.contains(where: { $0.authorizesResolvedDirectory(resolved) }),
                  childScope?.roots.contains(where: { $0.authorizesResolvedDirectory(resolved) }) != false else {
                throw ACPProjectFiles.Failure.outsideWorkspace
            }
            return try body(descriptor)
        }
    }

    private func createTerminal(_ request: JSONRPCRequest) throws {
        let command = try Self.string(request.params, "command")
        let args: [String] = try Self.optional(request.params, "args") ?? []
        guard args.allSatisfy({ !$0.utf8.contains(0) }) else { throw Failure.invalidParameters }
        let cwd: String? = try Self.optional(request.params, "cwd")
        let environment: [Record] = try Self.optional(request.params, "env") ?? []
        var overrides: [String: String] = [:]
        for entry in environment {
            let name = try Self.string(entry, "name")
            guard !name.contains("="), !name.hasPrefix("ZIVVI_"),
                  let value = entry["value"] as? String, !value.utf8.contains(0) else { throw Failure.invalidParameters }
            overrides[name] = value
        }
        let requestedLimit = try request.terminalOutputByteLimit()
        let maximum = UInt64(ACPClientTerminal.maximumOutputBytes)
        let limit = Int(min(requestedLimit ?? maximum, maximum))
        var env = try configuration.launchEnvironment(inheriting: ProcessInfo.processInfo.environment)
        env.merge(overrides) { _, override in override }
        let id = UUID().uuidString
        let key = Data(id.utf8)
        try withWorkingDirectory(cwd) { descriptor in
            try lock.withLock {
                guard !closed, terminals.count < 16,
                      allows(.terminals) else { throw Failure.unavailable }
                try request.managed?.claimExecution()
                terminals[key] = try ACPClientTerminal(command: command, args: args, directory: descriptor, environment: env,
                                                      limit: limit, supervisionRoot: configuration.handoffCleanup?.directory)
            }
        }
        try client.respond(to: request, result: ["terminalId": id])
    }

    private func respondAfterExit(
        _ request: JSONRPCRequest, terminal: ACPClientTerminal, terminate: Bool, releasedID: Data? = nil
    ) throws {
        let ticket = UUID()
        try lock.withLock {
            guard !closed, waiting.count < 32 else { throw Failure.unavailable }
            if terminate { try request.managed?.claimExecution() }
            waiting[ticket] = request
        }
        if terminate { terminal.terminate() }
        request.managed?.onCancellation { [weak self] in
            guard let self else { return }
            _ = lock.withLock { waiting.removeValue(forKey: ticket) }
        }
        Thread.detachNewThread { [self] in
            let result = try? terminal.wait {
                if request.managed?.isCancelled == true || client.rpc.isTransportEnding { return true }
                return lock.withLock { waiting[ticket] == nil || closeDeadline.map { $0 <= Date() } == true }
            }
            let claimed = lock.withLock {
                if let releasedID, terminal.didConfirmCleanup,
                   let released = terminals.removeValue(forKey: releasedID) {
                    // Keep recent releases available to ordered tool updates. An existing tool
                    // retains its own reference until it has projected the terminal's final bytes.
                    if releasedTerminalOrder.count == 16 {
                        releasedTerminals.removeValue(forKey: releasedTerminalOrder.removeFirst())
                    }
                    releasedTerminals[releasedID] = released
                    releasedTerminalOrder.append(releasedID)
                }
                return waiting.removeValue(forKey: ticket) != nil
            }
            guard claimed else { return }
            if let result, terminal.didConfirmCleanup {
                try? client.respond(to: request, result: terminate ? [:] : result)
            } else {
                error(request, code: -32603, message: "Terminal cleanup unconfirmed")
            }
        }
    }

    private static func string(_ params: Record, _ key: String) throws -> String {
        guard let value = params[key] as? String, !value.isEmpty, !value.utf8.contains(0) else {
            throw Failure.invalidParameters
        }
        return value
    }

    private static func optional<Value>(_ params: Record, _ key: String) throws -> Value? {
        guard let raw = params[key], !(raw is NSNull) else { return nil }
        guard let value = raw as? Value else { throw Failure.invalidParameters }
        return value
    }

    private static func lineCount(_ params: Record, _ key: String, minimum: UInt32) throws -> Int? {
        guard let raw = params[key], !(raw is NSNull) else { return nil }
        guard case .int(let value) = JSONRPCID(jsonValue: raw),
              let count = UInt32(exactly: value), count >= minimum else { throw Failure.invalidParameters }
        return Int(count)
    }

    private func respondToError(_ request: JSONRPCRequest, error failure: Error) {
        switch failure {
        case is CancellationError:
            break
        case Failure.invalidParameters, ACPClientError.invalidParameters:
            error(request, code: -32602, message: "Invalid client method parameters")
        case Failure.unknownTerminal:
            error(request, code: -32002, message: "Unknown terminal")
        case ACPProjectFiles.Failure.outsideWorkspace:
            error(request, code: -32001, message: "Path is outside the session workspace or crosses a symbolic link")
        case ACPProjectFiles.Failure.approvalStale:
            error(request, code: ACPProtocol.ErrorCode.requestCancelled, message: "File changed since approval was requested")
        case Failure.writeDenied:
            error(request, code: -32001, message: "File write denied")
        case Failure.scopeUnconfirmed:
            error(request, code: -32001, message: "Subagent directory scope is not confirmed; retry after the agent confirms it")
        case Failure.approvalTooLarge:
            error(request, code: -32001, message: "File write is too large to display for approval")
        case let detail as ProbeError:
            error(request, code: -32603, message: detail.description)
        default:
            error(request, code: -32603, message: "Client operation failed")
        }
    }

    private func error(_ request: JSONRPCRequest, code: Int, message: String) {
        try? client.respond(to: request, errorCode: code, message: message)
    }

    private enum Failure: Error {
        case invalidParameters, unknownTerminal, unavailable, approvalTooLarge, scopeUnconfirmed, writeDenied
    }
}
