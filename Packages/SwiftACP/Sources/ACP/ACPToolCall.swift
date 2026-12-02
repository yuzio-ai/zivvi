import Foundation

public enum ACPToolStatus: Sendable, Equatable {
    case pending, inProgress, completed, failed
    case unknown(String)

    public init(_ raw: String) {
        switch raw {
        case "pending": self = .pending
        case "in_progress": self = .inProgress
        case "completed": self = .completed
        case "failed": self = .failed
        default: self = .unknown(raw)
        }
    }
}

/// A file location reported for display. Line numbers are one-based.
public struct ACPToolLocation: Sendable, Equatable {
    public let path: String
    public let line: UInt32?
    public let wire: ACPWireObject

    public init?(_ record: JSONRecord) {
        guard let path = record["path"] as? String, ACPSessionSetupOptions.isAbsoluteWirePath(path),
            let wire = ACPWireObject(record)
        else { return nil }
        line = JSONRPCWireFrame.parseJSONInt(record["line"]).flatMap { number in
            number > 0 ? UInt32(exactly: number) : nil
        }
        self.path = path
        self.wire = wire
    }
}

public struct ACPToolContent: Sendable, Equatable {
    public enum Value: Sendable, Equatable {
        case content(ACPContentBlock)
        case diff(ACPDiffBlock)
        case terminal(String)
        case session(String)
        case unknown(String)
    }

    public let value: Value
    public let wire: ACPWireObject

    public init?(_ record: JSONRecord) {
        guard let type = record["type"] as? String, !type.isEmpty, let wire = ACPWireObject(record) else {
            return nil
        }
        switch type {
        case "content":
            guard let raw = record["content"] as? JSONRecord, let content = ACPContentBlock(inbound: raw) else {
                return nil
            }
            value = .content(content)
        case "diff":
            guard let path = record["path"] as? String, ACPSessionSetupOptions.isAbsoluteWirePath(path),
                let newText = record["newText"] as? String
            else { return nil }
            value = .diff(.init(path: path, oldText: record["oldText"] as? String, newText: newText))
        case "terminal":
            guard let id = record["terminalId"] as? String else { return nil }
            value = .terminal(id)
        case "session":
            guard let id = record["sessionId"] as? String else { return nil }
            value = .session(id)
        default: value = .unknown(type)
        }
        self.wire = wire
    }
}

/// A v1 update, also used by session/request_permission. Null and missing fields are no-ops.
public struct ACPToolCallUpdate: Sendable, Equatable {
    public let id: String
    public let title: String?
    public let name: String?
    public let kind: String?
    public let status: ACPToolStatus?
    public let locations: [ACPToolLocation]?
    public let content: [ACPToolContent]?
    public let wire: ACPWireObject

    public var rawInput: Any? { Self.nonNull(wire.record["rawInput"]) }
    public var rawOutput: Any? { Self.nonNull(wire.record["rawOutput"]) }

    public init?(_ record: JSONRecord) {
        guard let id = record["toolCallId"] as? String, let wire = ACPWireObject(record) else { return nil }
        self.id = id
        title = record["title"] as? String
        name = record["name"] as? String
        kind = record["kind"] as? String
        status = (record["status"] as? String).map(ACPToolStatus.init)
        locations = Self.parseItems(record["locations"], using: ACPToolLocation.init)
        content = Self.parseItems(record["content"], using: ACPToolContent.init)
        self.wire = wire
    }

    /// Applies only v1 tool fields. Unknown metadata remains available on the wire event.
    public func applying(to prior: JSONRecord) -> JSONRecord {
        var merged = prior
        let record = wire.record
        merged["toolCallId"] = id
        for field in ["title", "name", "kind", "status"] {
            if let value = record[field] as? String { merged[field] = value }
        }
        for field in ["rawInput", "rawOutput"] {
            if let value = Self.nonNull(record[field]) { merged[field] = value }
        }
        if let content { merged["content"] = content.map(\.wire.record) }
        if let locations { merged["locations"] = locations.map(\.wire.record) }
        return merged
    }

    private static func nonNull(_ value: Any?) -> Any? {
        value is NSNull ? nil : value
    }

    private static func parseItems<T>(_ raw: Any?, using parse: (JSONRecord) -> T?) -> [T]? {
        guard let items = raw as? [Any] else { return nil }
        return items.compactMap { ($0 as? JSONRecord).flatMap(parse) }
    }
}

/// A v1 tool announcement. A later update can modify its reported fields.
public struct ACPToolCall: Sendable, Equatable {
    public let title: String
    public let fields: ACPToolCallUpdate
    public var id: String { fields.id }
    public var status: ACPToolStatus { fields.status ?? .pending }
    public var kind: String { fields.kind ?? "other" }

    public init?(_ record: JSONRecord) {
        guard let fields = ACPToolCallUpdate(record), let title = fields.title else { return nil }
        self.fields = fields
        self.title = title
    }
}
