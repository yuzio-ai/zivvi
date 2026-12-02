import CoreFoundation
import Foundation

/// Capabilities that require an opt-in from the host consuming session updates.
public struct ACPClientSessionCapabilities: Sendable, Equatable {
    public var booleanConfiguration: Bool
    public var plan: Bool
    public var compaction: Bool
    public var notices: Bool
    public var subagents: Bool

    public init(
        booleanConfiguration: Bool = false, plan: Bool = false, compaction: Bool = false,
        notices: Bool = false, subagents: Bool = false
    ) {
        self.booleanConfiguration = booleanConfiguration
        self.plan = plan
        self.compaction = compaction
        self.notices = notices
        self.subagents = subagents
    }

    public func adding(to capabilities: JSONRecord = [:]) -> JSONRecord {
        var result = capabilities
        var session = capabilities["session"] as? JSONRecord ?? [:]
        if booleanConfiguration {
            var config = session["configOptions"] as? JSONRecord ?? [:]
            config["boolean"] = config["boolean"] as? JSONRecord ?? JSONRecord()
            session["configOptions"] = config
        }
        if compaction { session["compaction"] = session["compaction"] as? JSONRecord ?? JSONRecord() }
        if notices { session["notices"] = session["notices"] as? JSONRecord ?? JSONRecord() }
        if !session.isEmpty { result["session"] = session }
        if plan { result["plan"] = result["plan"] as? JSONRecord ?? JSONRecord() }
        if subagents { result["subagents"] = result["subagents"] as? JSONRecord ?? JSONRecord() }
        return result
    }
}

public struct ACPSessionSetupOptions: Sendable, Equatable {
    public struct SystemPrompt: Sendable, Equatable {
        public let mode: String
        public let textBlocks: [String]

        public init(mode: String = "append", textBlocks: [String]) {
            self.mode = mode
            self.textBlocks = textBlocks
        }

        var record: JSONRecord {
            ["mode": mode, "content": textBlocks.map { ["type": "text", "text": $0] }]
        }
    }

    public let additionalDirectories: [String]?
    public let systemPrompt: SystemPrompt?

    public init(additionalDirectories: [String]? = nil, systemPrompt: SystemPrompt? = nil) {
        self.additionalDirectories = additionalDirectories
        self.systemPrompt = systemPrompt
    }

    public static func isAbsolutePath(_ path: String) -> Bool {
        path.utf8.first == 47 && !path.utf8.contains(0)
    }

    /// ACP paths use the Agent's filesystem syntax, including on custom transports.
    static func isAbsoluteWirePath(_ path: String) -> Bool {
        if isAbsolutePath(path) { return true }
        let bytes = path.utf8
        guard !bytes.contains(0), bytes.count >= 3 else { return false }
        if bytes.starts(with: [92, 92]) {
            let components = bytes.dropFirst(2).split(separator: 92, omittingEmptySubsequences: false)
            return components.count >= 2 && !components[0].isEmpty && !components[1].isEmpty
        }
        let first = bytes[bytes.startIndex]
        let drive = (65...90).contains(first) || (97...122).contains(first)
        return drive && (bytes.dropFirst().starts(with: [58, 92]) || bytes.dropFirst().starts(with: [58, 47]))
    }
}

public struct ACPBooleanConfigOption: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let description: String?
    public let category: String?
    public let currentValue: Bool
    public let metadata: ACPWireObject?

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id.utf8.elementsEqual(rhs.id.utf8)
            && lhs.name == rhs.name && lhs.description == rhs.description && lhs.category == rhs.category
            && lhs.currentValue == rhs.currentValue && lhs.metadata == rhs.metadata
    }
}

public enum ACPSessionConfigOption: Sendable, Equatable, Identifiable {
    case select(ACPConfigOption)
    case boolean(ACPBooleanConfigOption)

    public var id: String {
        switch self {
        case .select(let option): option.id
        case .boolean(let option): option.id
        }
    }

    public static func parseList(_ raw: Any?) -> [Self]? {
        guard let items = raw as? [Any] else { return nil }
        var ids: Set<Data> = []
        return items.compactMap { item in
            guard let record = item as? JSONRecord, let option = parse(record),
                ids.insert(Data(option.id.utf8)).inserted
            else { return nil }
            return option
        }
    }

    private static func parse(_ record: JSONRecord) -> Self? {
        switch record["type"] as? String {
        case "select":
            return ACPConfigOption.parse(record).map(Self.select)
        case "boolean":
            guard let id = record["id"] as? String, let name = record["name"] as? String,
                let value = record["currentValue"] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID()
            else { return nil }
            return .boolean(
                .init(
                    id: id, name: name, description: record["description"] as? String,
                    category: record["category"] as? String, currentValue: value.boolValue,
                    metadata: record["_meta"].flatMap(ACPWireObject.object)))
        default:
            return nil
        }
    }
}

public struct ACPNotice: Sendable, Equatable {
    public let severity: String
    public let title: String
    public let description: String?
    public let metadata: ACPWireObject?

    public init?(_ update: JSONRecord) {
        guard let severity = update["severity"] as? String,
            let title = update["title"] as? String, !title.isEmpty
        else { return nil }
        self.severity = severity
        self.title = title
        self.description = update["description"] as? String
        self.metadata = update["_meta"].flatMap(ACPWireObject.object)
    }
}

public enum ACPPlanUpdate: Sendable, Equatable {
    case items(id: String, entries: [ACPPlanEntry])
    case markdown(id: String, content: String, path: String?)
    case removed(id: String)

    public var id: String {
        switch self {
        case .items(let id, _), .markdown(let id, _, _), .removed(let id): id
        }
    }

    public init?(_ update: JSONRecord) {
        if update["sessionUpdate"] as? String == "plan_removed" {
            guard let id = update["planId"] as? String else { return nil }
            self = .removed(id: id)
            return
        }
        guard update["sessionUpdate"] as? String == "plan_update",
            let plan = update["plan"] as? JSONRecord, let id = plan["planId"] as? String
        else { return nil }
        switch plan["type"] as? String {
        case "items":
            guard let entries = ACPPlanEntry.parseList(plan["entries"]) else { return nil }
            self = .items(id: id, entries: entries)
        case "markdown":
            guard let content = plan["content"] as? String else { return nil }
            let path = plan["path"] as? String
            self = .markdown(
                id: id, content: content,
                path: path.flatMap { ACPSessionSetupOptions.isAbsoluteWirePath($0) ? $0 : nil })
        default: return nil
        }
    }
}

/// Identified plans in first-seen order. Updates replace an entire plan.
public struct ACPIdentifiedPlans: Sendable, Equatable {
    public private(set) var plans: [ACPPlanUpdate] = []

    public init() {}

    public mutating func apply(_ update: ACPPlanUpdate) {
        let key = Data(update.id.utf8)
        let index = plans.firstIndex { Data($0.id.utf8) == key }
        if case .removed = update {
            if let index { plans.remove(at: index) }
        } else if let index {
            plans[index] = update
        } else {
            plans.append(update)
        }
    }
}

/// Optional and nullable wire fields distinguish omission from explicit clearing.
public enum ACPPatch<Value: Sendable>: Sendable {
    case unchanged, clear, replace(Value)

    public func applying(to value: Value?) -> Value? {
        switch self {
        case .unchanged: value
        case .clear: nil
        case .replace(let replacement): replacement
        }
    }

    static func parse(_ record: JSONRecord, _ key: String) throws -> Self {
        try parse(record, key) { $0 as? Value }
    }

    static func parse(_ record: JSONRecord, _ key: String, decode: (Any) -> Value?) throws -> Self {
        guard let raw = record[key] else { return .unchanged }
        if raw is NSNull { return .clear }
        guard let value = decode(raw) else { throw ACPClientError.invalidParameters(key) }
        return .replace(value)
    }
}

extension ACPPatch: Equatable where Value: Equatable {}

/// A transport-independent JSON object that preserves extensions and content block types.
public struct ACPWireObject: Sendable, Equatable {
    public let data: Data

    public init?(_ record: JSONRecord) {
        guard JSONSerialization.isValidJSONObject(record),
            let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        else { return nil }
        self.data = data
    }

    public var record: JSONRecord { (try? JSONSerialization.jsonObject(with: data)) as? JSONRecord ?? [:] }

    static func content(_ raw: Any) -> Self? {
        guard let record = raw as? JSONRecord else { return nil }
        return ACPContentBlock(inbound: record)?.wire
    }

    static func contentList(_ raw: Any) -> [Self]? {
        guard let list = raw as? [Any] else { return nil }
        return list.compactMap(content)
    }

    static func object(_ raw: Any) -> Self? { (raw as? JSONRecord).flatMap(Self.init) }
}

public enum ACPCompactionUpdate: Sendable, Equatable {
    case update(
        id: String, status: String, summary: ACPPatch<[ACPWireObject]>,
        error: ACPPatch<String>, metadata: ACPPatch<ACPWireObject>)
    case chunk(id: String, content: ACPWireObject, metadata: ACPWireObject?)

    public init?(_ update: JSONRecord) {
        guard let id = update["compactionId"] as? String else { return nil }
        let metadata = (try? ACPPatch<ACPWireObject>.parse(update, "_meta", decode: ACPWireObject.object)) ?? .unchanged
        switch update["sessionUpdate"] as? String {
        case "compaction_summary_chunk":
            guard let raw = update["content"], let content = ACPWireObject.content(raw) else { return nil }
            self = .chunk(id: id, content: content, metadata: metadata.applying(to: nil))
        case "compaction_update":
            guard let status = update["status"] as? String else { return nil }
            let summary =
                (try? ACPPatch<[ACPWireObject]>.parse(update, "summary", decode: ACPWireObject.contentList))
                ?? .unchanged
            let error = (try? ACPPatch<String>.parse(update, "error")) ?? .unchanged
            self = .update(id: id, status: status, summary: summary, error: error, metadata: metadata)
        default:
            return nil
        }
    }

    public var id: String {
        switch self {
        case .update(let id, _, _, _, _), .chunk(let id, _, _): id
        }
    }
}

public struct ACPCompaction: Sendable, Equatable {
    public private(set) var status = "in_progress"
    public private(set) var summary: [ACPWireObject]?
    public private(set) var error: String?
    public private(set) var metadata: ACPWireObject?

    public init() {}

    public mutating func apply(_ update: ACPCompactionUpdate) {
        switch update {
        case .update(_, let status, let summary, let error, let metadata):
            self.status = status
            self.summary = summary.applying(to: self.summary).flatMap { $0.isEmpty ? nil : $0 }
            self.error = error.applying(to: self.error)
            self.metadata = metadata.applying(to: self.metadata)
        case .chunk(_, let content, _):
            if summary == nil { summary = [] }
            summary?.append(content)
        }
    }
}
