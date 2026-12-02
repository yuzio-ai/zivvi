import Foundation
import CoreFoundation

/// ACP v1 (`protocolVersion: 1`) wire constants and strongly typed payload parsers.
public enum ACPProtocol {
    public static let supportedVersion = 1

    public enum Method {
        public static let initialize = "initialize"
        public static let authenticate = "authenticate"
        public static let logout = "logout"
        public static let sessionList = "session/list"
        public static let sessionResume = "session/resume"
        public static let sessionClose = "session/close"
        public static let sessionDelete = "session/delete"
        public static let cancelRequest = "$/cancel_request"
        public static let elicitationCreate = ACPClientMethod.elicit.rawValue
        public static let elicitationComplete = "elicitation/complete"
        public static let sessionNew = "session/new"
        public static let sessionLoad = "session/load"
        public static let sessionPrompt = "session/prompt"
        public static let sessionCancel = "session/cancel"
        public static let sessionUpdate = "session/update"
        public static let sessionRequestPermission = ACPClientMethod.requestPermission.rawValue
        public static let sessionSetConfigOption = "session/set_config_option"
        public static let sessionSetMode = "session/set_mode"
    }

    public enum ErrorCode {
        public static let parseError = -32700
        public static let invalidRequest = -32600
        public static let methodNotFound = -32601
        public static let invalidParams = -32602
        public static let internalError = -32603
        public static let requestCancelled = -32800
        public static let authRequired = -32000
        public static let resourceNotFound = -32002
    }
}

public struct ACPImplementationInfo: Sendable, Equatable {
    public let name: String
    public let title: String?
    public let version: String?
    public let metadata: ACPWireObject?

    public var displayName: String {
        if let title, !title.isEmpty { return title }
        return name
    }

    public init(name: String, title: String? = nil, version: String? = nil, metadata: ACPWireObject? = nil) {
        self.name = name
        self.title = title
        self.version = version
        self.metadata = metadata
    }

    public static func parse(_ record: JSONRecord?) -> ACPImplementationInfo? {
        guard let record, let name = record["name"] as? String, !name.isEmpty else { return nil }
        return ACPImplementationInfo(
            name: name,
            title: record["title"] as? String,
            version: record["version"] as? String,
            metadata: record["_meta"].flatMap(ACPWireObject.object)
        )
    }
}

public struct ACPPromptCapabilities: Sendable, Equatable {
    public let image: Bool
    public let audio: Bool
    public let embeddedContext: Bool

    public init(image: Bool = false, audio: Bool = false, embeddedContext: Bool = false) {
        self.image = image
        self.audio = audio
        self.embeddedContext = embeddedContext
    }

    public static func parse(_ record: JSONRecord?) -> ACPPromptCapabilities {
        guard let record else { return .init() }
        return ACPPromptCapabilities(
            image: ACPJSON.bool(record["image"]),
            audio: ACPJSON.bool(record["audio"]),
            embeddedContext: ACPJSON.bool(record["embeddedContext"])
        )
    }
}

public struct ACPMCPCapabilities: Sendable, Equatable {
    public let http: Bool
    public let sse: Bool

    public init(http: Bool = false, sse: Bool = false) {
        self.http = http
        self.sse = sse
    }

    public static func parse(_ record: JSONRecord?) -> ACPMCPCapabilities {
        guard let record else { return .init() }
        return ACPMCPCapabilities(
            http: ACPJSON.bool(record["http"]),
            sse: ACPJSON.bool(record["sse"])
        )
    }
}

public struct ACPAgentCapabilities: Sendable, Equatable {
    public let loadSession: Bool
    /// A Swift string view of the advertised modes. Use supportsSystemPromptMode(_:) for exact matching.
    public var systemPromptModes: Set<String> {
        Set(systemPromptModeIDs.map { String(decoding: $0, as: UTF8.self) })
    }
    private var systemPromptModeIDs: Set<Data>
    public let sessions: Set<String>
    public let logout: Bool
    public var canRestoreSession: Bool { loadSession || sessions.contains("resume") }
    public let promptCapabilities: ACPPromptCapabilities
    public let mcpCapabilities: ACPMCPCapabilities
    /// The advertised capability object, including fields this SDK does not interpret.
    public private(set) var rawCapabilities: ACPWireObject?
    public var metadata: ACPWireObject? {
        (rawCapabilities?.record["_meta"]).flatMap(ACPWireObject.object)
    }

    public init(
        loadSession: Bool = false,
        promptCapabilities: ACPPromptCapabilities = .init(),
        mcpCapabilities: ACPMCPCapabilities = .init(),
        sessions: Set<String> = [], logout: Bool = false, systemPromptModes: Set<String> = []
    ) {
        self.loadSession = loadSession
        self.sessions = sessions
        self.systemPromptModeIDs = Set(systemPromptModes.map { Data($0.utf8) })
        if sessions.contains("systemPrompt") {
            systemPromptModeIDs.insert(Data("append".utf8))
        }
        self.logout = logout
        self.promptCapabilities = promptCapabilities
        self.mcpCapabilities = mcpCapabilities
    }

    /// Checks the mode against the exact UTF-8 bytes advertised by the Agent.
    public func supportsSystemPromptMode(_ mode: String) -> Bool {
        systemPromptModeIDs.contains(Data(mode.utf8))
    }

    public static func parse(_ record: JSONRecord?) -> ACPAgentCapabilities {
        guard let record else { return .init() }
        let sessions = record["sessionCapabilities"] as? JSONRecord ?? [:]
        let prompt = sessions["systemPrompt"] as? JSONRecord
        var capabilities = ACPAgentCapabilities(
            loadSession: ACPJSON.bool(record["loadSession"]),
            promptCapabilities: .parse(record["promptCapabilities"] as? JSONRecord),
            mcpCapabilities: .parse(record["mcpCapabilities"] as? JSONRecord),
            sessions: Set(sessions.compactMap { key, value in key != "_meta" && value is JSONRecord ? key : nil }),
            logout: (record["auth"] as? JSONRecord)?["logout"] is JSONRecord
        )
        // Bridging these JSON keys to a Swift dictionary would merge canonically equivalent modes.
        if let modes = prompt?["mode"] as? NSDictionary {
            for (key, value) in modes {
                guard let mode = key as? String, mode != "_meta", value is NSDictionary else { continue }
                capabilities.systemPromptModeIDs.insert(Data(mode.utf8))
            }
        }
        capabilities.rawCapabilities = ACPWireObject(record)
        return capabilities
    }
}

public struct ACPAuthMethod: Sendable, Equatable {
    public let id: String
    public let name: String
    public let description: String?
    public let type: String
    public let arguments: [String]
    public let environment: [String: String]
    public let metadata: ACPWireObject?

    public init(
        id: String, name: String, description: String? = nil, type: String = "agent",
        arguments: [String] = [], environment: [String: String] = [:], metadata: ACPWireObject? = nil
    ) {
        self.type = type
        self.id = id
        self.name = name
        self.description = description
        self.arguments = arguments
        self.environment = environment
        self.metadata = metadata
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id.utf8.elementsEqual(rhs.id.utf8) && lhs.name == rhs.name && lhs.description == rhs.description
            && lhs.type == rhs.type && lhs.arguments == rhs.arguments && lhs.environment == rhs.environment
            && lhs.metadata == rhs.metadata
    }

    public static func parseList(_ raw: Any?) -> [ACPAuthMethod] {
        guard let items = raw as? [Any] else { return [] }
        var seen: Set<Data> = []
        return items.compactMap { item in
            guard let record = item as? JSONRecord, let id = record["id"] as? String else { return nil }
            let type: String
            if let rawType = record["type"] {
                guard let value = rawType as? String, !value.isEmpty else { return nil }
                type = value
            } else {
                type = "agent"
            }
            let arguments = record["args"] as? [String]
            let environment = record["env"] as? [String: String]
            if type == "terminal" {
                guard record["args"] == nil || record["args"] is NSNull || arguments != nil,
                    record["env"] == nil || record["env"] is NSNull || environment != nil
                else { return nil }
            }
            guard seen.insert(Data(id.utf8)).inserted else { return nil }
            return ACPAuthMethod(
                id: id,
                name: (record["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id,
                description: record["description"] as? String,
                type: type,
                arguments: arguments ?? [],
                environment: environment ?? [:],
                metadata: record["_meta"].flatMap(ACPWireObject.object)
            )
        }
    }
}

public struct ACPInitializeResult: Sendable, Equatable {
    public let protocolVersion: Int
    public let agentInfo: ACPImplementationInfo?
    public let agentCapabilities: ACPAgentCapabilities
    public let authMethods: [ACPAuthMethod]
    public let loadSessionDeclaration: Bool?
    public let imagePromptDeclaration: Bool?
    /// The `_meta` object on the initialize result itself.
    public private(set) var metadata: ACPWireObject?

    public init(
        protocolVersion: Int,
        agentInfo: ACPImplementationInfo? = nil,
        agentCapabilities: ACPAgentCapabilities = .init(),
        authMethods: [ACPAuthMethod] = [],
        loadSessionDeclaration: Bool? = nil,
        imagePromptDeclaration: Bool? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.agentInfo = agentInfo
        self.agentCapabilities = agentCapabilities
        self.authMethods = authMethods
        self.loadSessionDeclaration = loadSessionDeclaration
        self.imagePromptDeclaration = imagePromptDeclaration
    }

    public static func parse(_ record: JSONRecord) -> ACPInitializeResult? {
        guard let version = ACPJSON.int(record["protocolVersion"]) else { return nil }
        let capabilities = record["agentCapabilities"] as? JSONRecord
        let prompt = capabilities?["promptCapabilities"] as? JSONRecord
        var result = ACPInitializeResult(
            protocolVersion: version,
            agentInfo: .parse(record["agentInfo"] as? JSONRecord),
            agentCapabilities: .parse(capabilities),
            authMethods: ACPAuthMethod.parseList(record["authMethods"]),
            loadSessionDeclaration: ACPJSON.optionalBool(capabilities?["loadSession"]),
            imagePromptDeclaration: ACPJSON.optionalBool(prompt?["image"])
        )
        result.metadata = record["_meta"].flatMap(ACPWireObject.object)
        return result
    }
}

public struct ACPConfigSelectOption: Sendable, Equatable {
    public let value: String
    public let name: String
    public let description: String?
    public let groupID: String?
    public let groupName: String?
    public let metadata: ACPWireObject?

    public init(
        value: String, name: String, description: String? = nil, groupID: String? = nil, groupName: String? = nil,
        metadata: ACPWireObject? = nil
    ) {
        self.value = value
        self.name = name
        self.description = description
        self.groupID = groupID
        self.groupName = groupName
        self.metadata = metadata
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.value.utf8.elementsEqual(rhs.value.utf8)
            && lhs.name == rhs.name && lhs.description == rhs.description
            && lhs.groupID.map { Data($0.utf8) } == rhs.groupID.map { Data($0.utf8) }
            && lhs.groupName == rhs.groupName && lhs.metadata == rhs.metadata
    }
}

public struct ACPConfigSelectGroup: Sendable, Equatable {
    public let id: String
    public let name: String
    public let options: [ACPConfigSelectOption]
    public let metadata: ACPWireObject?

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id.utf8.elementsEqual(rhs.id.utf8) && lhs.name == rhs.name
            && lhs.options == rhs.options && lhs.metadata == rhs.metadata
    }
}

public struct ACPConfigOption: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let description: String?
    public let category: String?
    public let currentValue: String
    /// Options in wire order, flattened when the Agent supplies groups.
    public let options: [ACPConfigSelectOption]
    /// Original groups, including empty groups. `nil` denotes an ungrouped list.
    public private(set) var optionGroups: [ACPConfigSelectGroup]?
    public let metadata: ACPWireObject?

    public init(
        id: String, name: String, description: String? = nil, category: String? = nil,
        currentValue: String, options: [ACPConfigSelectOption], metadata: ACPWireObject? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.category = category
        self.currentValue = currentValue
        self.options = options
        self.metadata = metadata
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id.utf8.elementsEqual(rhs.id.utf8)
            && lhs.name == rhs.name && lhs.description == rhs.description && lhs.category == rhs.category
            && lhs.currentValue.utf8.elementsEqual(rhs.currentValue.utf8) && lhs.options == rhs.options
            && lhs.optionGroups == rhs.optionGroups && lhs.metadata == rhs.metadata
    }

    public static func parseList(_ raw: Any?) -> [ACPConfigOption]? {
        guard let items = raw as? [Any] else { return nil }
        var ids: Set<Data> = []
        return items.compactMap { item in
            guard let record = item as? JSONRecord, let option = parse(record),
                ids.insert(Data(option.id.utf8)).inserted
            else { return nil }
            return option
        }
    }

    public static func parse(_ record: JSONRecord) -> ACPConfigOption? {
        guard record["type"] as? String == "select", let id = record["id"] as? String,
            let name = record["name"] as? String, let currentValue = record["currentValue"] as? String,
            let rawOptions = record["options"] as? [Any]
        else { return nil }

        let records = rawOptions.compactMap { $0 as? JSONRecord }
        var valueIDs: Set<Data> = []
        let flatOptions = records.compactMap { parseSelectOption($0) }
            .filter { valueIDs.insert(Data($0.value.utf8)).inserted }
        var groupIDs: Set<Data> = []
        let groups = records.compactMap { group -> ACPConfigSelectGroup? in
            guard group["value"] == nil, let groupID = group["group"] as? String,
                let groupName = group["name"] as? String, let values = group["options"] as? [Any],
                groupIDs.insert(Data(groupID.utf8)).inserted
            else { return nil }
            let options = values.compactMap { raw -> ACPConfigSelectOption? in
                guard let option = raw as? JSONRecord else { return nil }
                return parseSelectOption(option, groupID: groupID, groupName: groupName)
            }
            .filter { valueIDs.insert(Data($0.value.utf8)).inserted }
            return ACPConfigSelectGroup(
                id: groupID, name: groupName, options: options, metadata: group["_meta"].flatMap(ACPWireObject.object))
        }
        guard flatOptions.isEmpty || groups.isEmpty else { return nil }
        var option = ACPConfigOption(
            id: id,
            name: name,
            description: record["description"] as? String,
            category: record["category"] as? String,
            currentValue: currentValue,
            options: groups.isEmpty ? flatOptions : groups.flatMap(\.options),
            metadata: record["_meta"].flatMap(ACPWireObject.object)
        )
        if !groups.isEmpty { option.optionGroups = groups }
        return option
    }

    private static func parseSelectOption(
        _ record: JSONRecord, groupID: String? = nil, groupName: String? = nil
    ) -> ACPConfigSelectOption? {
        guard record["options"] == nil, let value = record["value"] as? String,
            let name = record["name"] as? String
        else { return nil }
        return ACPConfigSelectOption(
            value: value,
            name: name,
            description: record["description"] as? String,
            groupID: groupID,
            groupName: groupName,
            metadata: record["_meta"].flatMap(ACPWireObject.object)
        )
    }
}

public enum ACPStopReason: String, Sendable, Equatable {
    case endTurn = "end_turn"
    case maxTokens = "max_tokens"
    case maxTurnRequests = "max_turn_requests"
    case refusal = "refusal"
    case cancelled = "cancelled"
}

public struct ACPPromptUsage: Sendable, Equatable {
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let cachedReadTokens: Int?
    public let cachedWriteTokens: Int?
    public let thoughtTokens: Int?
    public let totalTokens: Int?

    public static func parse(_ record: JSONRecord?) -> ACPPromptUsage? {
        guard let record else { return nil }
        let parsed = ACPPromptUsage(
            inputTokens: ACPJSON.int(record["inputTokens"]),
            outputTokens: ACPJSON.int(record["outputTokens"]),
            cachedReadTokens: ACPJSON.int(record["cachedReadTokens"]),
            cachedWriteTokens: ACPJSON.int(record["cachedWriteTokens"]),
            thoughtTokens: ACPJSON.int(record["thoughtTokens"]),
            totalTokens: ACPJSON.int(record["totalTokens"])
        )
        guard
            parsed.inputTokens != nil || parsed.outputTokens != nil || parsed.cachedReadTokens != nil
                || parsed.cachedWriteTokens != nil || parsed.thoughtTokens != nil || parsed.totalTokens != nil
        else { return nil }
        return parsed
    }
}

public struct ACPPromptResponse: Sendable, Equatable {
    public let stopReason: ACPStopReason
    public let usage: ACPPromptUsage?
    public let metadata: ACPWireObject?

    public static func parse(_ record: JSONRecord) -> ACPPromptResponse? {
        guard let rawReason = record["stopReason"] as? String,
            let stopReason = ACPStopReason(rawValue: rawReason)
        else { return nil }
        return ACPPromptResponse(
            stopReason: stopReason,
            usage: .parse(record["usage"] as? JSONRecord),
            metadata: record["_meta"].flatMap(ACPWireObject.object)
        )
    }
}

public struct ACPDiffBlock: Sendable, Equatable {
    public let path: String
    public let oldText: String?
    public let newText: String

    public init(path: String, oldText: String?, newText: String) {
        self.path = path
        self.oldText = oldText
        self.newText = newText
    }
}

public struct ACPPlanEntry: Sendable, Equatable {
    public let content: String
    public let priority: String
    public let status: String
    public let metadata: ACPWireObject?

    public init(content: String, priority: String, status: String, metadata: ACPWireObject? = nil) {
        self.content = content
        self.priority = priority
        self.status = status
        self.metadata = metadata
    }

    public static func parseList(_ raw: Any?) -> [ACPPlanEntry]? {
        guard let items = raw as? [Any] else { return nil }
        return items.compactMap { raw in
            guard let item = raw as? JSONRecord, let content = item["content"] as? String,
                let priority = item["priority"] as? String, ["high", "medium", "low"].contains(priority),
                let status = item["status"] as? String, ["pending", "in_progress", "completed"].contains(status)
            else { return nil }
            return ACPPlanEntry(
                content: content, priority: priority, status: status,
                metadata: item["_meta"].flatMap(ACPWireObject.object))
        }
    }
}

public struct ACPUsageSnapshot: Sendable, Equatable {
    public struct Cost: Sendable, Equatable {
        public let amount: Double
        public let currency: String
        public let metadata: ACPWireObject?

        fileprivate init?(_ record: JSONRecord) {
            guard let amount = ACPJSON.double(record["amount"]), let currency = record["currency"] as? String
            else { return nil }
            self.amount = amount
            self.currency = currency
            metadata = record["_meta"].flatMap(ACPWireObject.object)
        }
    }

    public let used: UInt64
    public let size: UInt64
    public let cost: Cost?
    public let metadata: ACPWireObject?

    public static func parse(_ record: JSONRecord) -> ACPUsageSnapshot? {
        guard let used = ACPJSON.uint64(record["used"]), let size = ACPJSON.uint64(record["size"])
        else { return nil }
        return ACPUsageSnapshot(
            used: used, size: size, cost: (record["cost"] as? JSONRecord).flatMap(Cost.init),
            metadata: record["_meta"].flatMap(ACPWireObject.object)
        )
    }
}

public struct ACPPermissionOptionPayload: Sendable, Equatable {
    public let optionID: String
    public let name: String
    public let kind: String

    public init(optionID: String, name: String, kind: String) {
        self.optionID = optionID
        self.name = name
        self.kind = kind
    }

    public static func parseList(_ raw: Any?) -> [ACPPermissionOptionPayload] {
        guard let records = raw as? [JSONRecord] else { return [] }
        return records.compactMap { record in
            guard let optionID = record["optionId"] as? String,
                let name = record["name"] as? String
            else { return nil }
            return ACPPermissionOptionPayload(
                optionID: optionID,
                name: name,
                kind: record["kind"] as? String ?? "other"
            )
        }
    }
}

enum ACPJSON {
    static func bool(_ raw: Any?) -> Bool {
        optionalBool(raw) ?? false
    }

    static func optionalBool(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func int(_ raw: Any?) -> Int? {
        JSONRPCWireFrame.parseJSONInt(raw)
    }

    static func uint64(_ raw: Any?, allowsFloatingPointRepresentation: Bool = true) -> UInt64? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            allowsFloatingPointRepresentation || !CFNumberIsFloatType(number as CFNumber)
        else { return nil }
        return UInt64(number.stringValue)
    }

    static func double(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        return value.isFinite ? value : nil
    }
}
