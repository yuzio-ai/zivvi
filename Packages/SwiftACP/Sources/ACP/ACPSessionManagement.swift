import Foundation

public struct ACPSessionInfo: Sendable, Equatable {
    public let sessionID: String
    public let cwd: String
    public let title: String?
    public let updatedAt: String?
    /// Agent-reported roots in wire order. They do not grant access.
    public let additionalDirectories: [String]
    public let metadata: ACPWireObject?

    fileprivate init?(_ record: JSONRecord, supportsAdditionalDirectories: Bool) {
        guard let sessionID = record["sessionId"] as? String,
            let cwd = record["cwd"] as? String, ACPSessionSetupOptions.isAbsoluteWirePath(cwd)
        else { return nil }
        if supportsAdditionalDirectories, let paths = record["additionalDirectories"] as? [Any] {
            self.additionalDirectories = paths.compactMap { entry in
                guard let path = entry as? String, ACPSessionSetupOptions.isAbsoluteWirePath(path) else { return nil }
                return path
            }
        } else {
            self.additionalDirectories = []
        }
        self.sessionID = sessionID
        self.cwd = cwd
        self.title = record["title"] as? String
        self.updatedAt = record["updatedAt"] as? String
        self.metadata = (record["_meta"] as? JSONRecord).flatMap(ACPWireObject.init)
    }
}

public struct ACPSessionListPage: Sendable, Equatable {
    public let sessions: [ACPSessionInfo]
    /// Pass this value unchanged as the cursor for the next request.
    public let nextCursor: String?
    public let metadata: ACPWireObject?

    /// Decodes a matched session/list reply. Invalid entries are skipped in wire order.
    public static func decode(
        _ response: JSONRPCResponse, capabilities: ACPAgentCapabilities
    ) throws -> Self {
        if let error = response.error { throw error }
        guard let record = response.resultRecord, let rawSessions = record["sessions"] else {
            throw ACPClientError.invalidSessionListResult
        }
        let entries = rawSessions as? [Any] ?? []
        let supportsAdditionalDirectories = capabilities.sessions.contains("additionalDirectories")
        let sessions = entries.compactMap { entry in
            (entry as? JSONRecord).flatMap {
                ACPSessionInfo($0, supportsAdditionalDirectories: supportsAdditionalDirectories)
            }
        }
        return Self(
            sessions: sessions, nextCursor: record["nextCursor"] as? String,
            metadata: (record["_meta"] as? JSONRecord).flatMap(ACPWireObject.init))
    }
}

public struct ACPSessionInfoUpdate: Sendable, Equatable {
    public let sessionID: String
    public let title: ACPPatch<String>
    public let updatedAt: ACPPatch<String>
    public let metadata: ACPWireObject?

    /// Reads a session_info_update from the regular ordered notification stream.
    public init?(_ notification: JSONRPCNotification) {
        guard notification.method == ACPProtocol.Method.sessionUpdate,
            let sessionID = notification.params["sessionId"] as? String,
            let update = notification.params["update"] as? JSONRecord,
            update["sessionUpdate"] as? String == "session_info_update"
        else { return nil }
        self.sessionID = sessionID
        self.title = (try? ACPPatch<String>.parse(update, "title")) ?? .unchanged
        self.updatedAt = (try? ACPPatch<String>.parse(update, "updatedAt")) ?? .unchanged
        self.metadata = update["_meta"].flatMap(ACPWireObject.object)
    }
}

public enum ACPSessionMutationReceipt: Sendable, Equatable {
    case confirmed(metadata: ACPWireObject?)
    case alreadyAbsent

    /// Decodes a matched session/delete or session/close reply.
    public static func decode(_ response: JSONRPCResponse) throws -> Self {
        if let error = response.error {
            if error.code == ACPProtocol.ErrorCode.resourceNotFound { return .alreadyAbsent }
            throw error
        }
        guard let result = response.resultRecord else { throw ACPClientError.invalidSessionMutationResult }
        return .confirmed(metadata: result["_meta"].flatMap(ACPWireObject.object))
    }
}
