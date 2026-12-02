import CoreFoundation
import Foundation

public enum ACPClientMethod: String, Sendable {
    case requestPermission = "session/request_permission"
    case elicit = "elicitation/create"
    case readTextFile = "fs/read_text_file"
    case writeTextFile = "fs/write_text_file"
    case createTerminal = "terminal/create"
    case terminalOutput = "terminal/output"
    case waitForTerminal = "terminal/wait_for_exit"
    case killTerminal = "terminal/kill"
    case releaseTerminal = "terminal/release"
}

struct ACPReverseCapabilities: Sendable {
    static let none = Self(capabilities: nil)

    let readTextFile: Bool
    let writeTextFile: Bool
    let terminal: Bool

    init?(method: String, params: JSONRecord?) {
        guard method == ACPProtocol.Method.initialize,
            JSONRPCWireFrame.parseJSONInt(params?["protocolVersion"]) == ACPProtocol.supportedVersion
        else { return nil }
        self.init(capabilities: params?["clientCapabilities"] as? JSONRecord)
    }

    private init(capabilities: JSONRecord?) {
        let files = capabilities?["fs"] as? JSONRecord
        readTextFile = Self.isEnabled(files?["readTextFile"])
        writeTextFile = Self.isEnabled(files?["writeTextFile"])
        terminal = Self.isEnabled(capabilities?["terminal"])
    }

    func permits(_ method: ACPClientMethod?) -> Bool {
        switch method {
        case .readTextFile: readTextFile
        case .writeTextFile: writeTextFile
        case .createTerminal, .terminalOutput, .waitForTerminal, .killTerminal, .releaseTerminal: terminal
        default: true
        }
    }

    private static func isEnabled(_ raw: Any?) -> Bool {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }
}

extension JSONRPCRequest {
    public var clientMethod: ACPClientMethod? { ACPClientMethod(rawValue: method) }
    public var sessionID: String? { params["sessionId"] as? String }

    /// The optional unsigned output buffer size from a `terminal/create` request.
    public func terminalOutputByteLimit() throws -> UInt64? {
        guard let raw = params["outputByteLimit"], !(raw is NSNull) else { return nil }
        guard let limit = ACPJSON.uint64(raw, allowsFloatingPointRepresentation: false) else {
            throw ACPClientError.invalidParameters("outputByteLimit")
        }
        return limit
    }

    public var parentRequestID: JSONRPCID? {
        guard sessionID == nil else { return nil }
        return JSONRPCID(jsonValue: params["requestId"])
    }

    var hasValidElicitationScope: Bool {
        if let rawSession = params["sessionId"], !(rawSession is NSNull) {
            guard sessionID != nil,
                params["requestId"] == nil || params["requestId"] is NSNull
            else { return false }
            if let toolCall = params["toolCallId"] {
                return toolCall is NSNull || toolCall is String
            }
            return true
        }
        return parentRequestID != nil && (params["toolCallId"] == nil || params["toolCallId"] is NSNull)
    }
}

/// Tracks accepted URL elicitations in the same order as response writes and incoming notifications.
final class ACPElicitationTimeline: @unchecked Sendable {
    enum Registration {
        case allowed, duplicateRequest, duplicateElicitation, full
    }

    enum Completion {
        case ignored, deliver(requestOwner: UUID?)
    }

    private struct URLRequest {
        let externalID: Data
        let session: Data?
        let receiveOrder: Int
        var requestOwner: UUID?
    }

    private let lock = NSLock()
    private var modes: Set<String>?
    private var pending: [JSONRPCID: URLRequest] = [:]
    private var accepted: [Data: URLRequest] = [:]

    func configure(_ modes: Set<String>) { lock.withLock { self.modes = modes } }

    func permits(_ request: JSONRPCRequest) -> Bool {
        guard let mode = request.params["mode"] as? String,
            lock.withLock({ modes?.contains(mode) == true }),
            request.hasValidElicitationScope, request.params["message"] is String
        else { return false }
        return ACPElicitationPayload(request.params) != nil
    }

    func registerURL(_ request: JSONRPCRequest) -> Registration {
        guard request.params["mode"] as? String == "url", let id = request.params["elicitationId"] as? String
        else { return .allowed }
        let key = Data(id.utf8)
        return lock.withLock {
            guard pending[request.id] == nil else { return .duplicateRequest }
            guard accepted[key] == nil, !pending.values.contains(where: { $0.externalID == key }) else {
                return .duplicateElicitation
            }
            guard pending.count + accepted.count < 4_096 else { return .full }
            pending[request.id] = URLRequest(
                externalID: key, session: request.sessionID.map { Data($0.utf8) }, receiveOrder: request.receiveOrder)
            return .allowed
        }
    }

    func associate(_ request: JSONRPCRequest, withRequestOwner owner: UUID) {
        lock.withLock {
            guard let entry = pending[request.id], entry.receiveOrder == request.receiveOrder,
                entry.session == nil, entry.requestOwner == nil
            else { return }
            pending[request.id]?.requestOwner = owner
        }
    }

    func tracks(_ id: JSONRPCID) -> Bool { lock.withLock { pending[id] != nil } }

    func writeResponse(id: JSONRPCID, acceptsURL: Bool, write: () throws -> Bool) throws -> Bool {
        try lock.withLock {
            guard try write() else { return false }
            if let request = pending.removeValue(forKey: id), acceptsURL, accepted[request.externalID] == nil {
                accepted[request.externalID] = request
            }
            return true
        }
    }

    func consumeCompletion(_ notification: JSONRPCNotification) -> Completion {
        lock.withLock {
            guard modes != nil else { return .deliver(requestOwner: nil) }
            guard let id = notification.params["elicitationId"] as? String,
                let request = accepted.removeValue(forKey: Data(id.utf8))
            else { return .ignored }
            return .deliver(requestOwner: request.requestOwner)
        }
    }

    func detach(_ sessions: Set<Data>) {
        lock.withLock {
            pending = pending.filter { $0.value.session.map(sessions.contains) != true }
            accepted = accepted.filter { $0.value.session.map(sessions.contains) != true }
        }
    }

    func detachRequestOwner(_ owner: UUID) {
        lock.withLock {
            pending = pending.filter { $0.value.requestOwner != owner }
            accepted = accepted.filter { $0.value.requestOwner != owner }
        }
    }

    func clear() {
        lock.withLock {
            pending.removeAll()
            accepted.removeAll()
        }
    }
}

public enum ACPPermissionOutcome: Sendable {
    case cancelled
    case selected(String)

    public var payload: JSONRecord {
        switch self {
        case .cancelled: ["outcome": ["outcome": "cancelled"]]
        case .selected(let id): ["outcome": ["outcome": "selected", "optionId": id]]
        }
    }
}

/// The advertised v1 elicitation modes and their wire data. Hosts decide how
/// to validate, present, and authorize a form or external URL.
public enum ACPElicitationPayload {
    public struct FormProperty: Sendable, Equatable, Identifiable {
        public let id: Data
        public let name: String
        public let wire: ACPWireObject
        public let minimumCount: UInt64?
        public let maximumCount: UInt64?
        public var record: JSONRecord { wire.record }

        /// The schema fields used for rendering and validation, with protocol defaults applied.
        /// The original field data remains available in `wire` and `record`.
        public var normalizedRecord: JSONRecord {
            ACPElicitationPayload.normalizeFormProperty(record)
        }
    }

    case url(id: String, address: String)
    case form(properties: [FormProperty], required: Set<Data>)

    public init?(_ params: JSONRecord, maximumFormFields: Int? = nil) {
        switch params["mode"] as? String {
        case "url":
            guard let id = params["elicitationId"] as? String,
                let address = params["url"] as? String, URLComponents(string: address)?.scheme != nil
            else { return nil }
            self = .url(id: id, address: address)
        case "form":
            // The schema type always defaults to object, including when malformed.
            guard let schema = params["requestedSchema"] as? JSONRecord else { return nil }
            // Foundation keeps wire object keys that Swift String considers canonically equivalent.
            let rawProperties = schema["properties"]
            guard let properties = (rawProperties ?? NSDictionary()) as? NSDictionary,
                maximumFormFields.map({ properties.count <= $0 }) ?? true
            else { return nil }
            let rawRequired = schema["required"]
            guard rawRequired == nil || rawRequired is NSNull || rawRequired is [String] else { return nil }
            let required = Set((rawRequired as? [String] ?? []).map { Data($0.utf8) })
            var parsed: [FormProperty] = []
            for (key, value) in properties {
                guard let name = key as? String, let property = value as? JSONRecord,
                    let field = Self.parseFormProperty(name: name, property)
                else { return nil }
                parsed.append(field)
            }
            guard required.isSubset(of: Set(parsed.map(\.id))) else { return nil }
            self = .form(properties: parsed, required: required)
        default:
            return nil
        }
    }

    private static func parseFormProperty(name: String, _ property: JSONRecord) -> FormProperty? {
        guard let kind = property["type"] as? String, !kind.isEmpty,
            isFormProperty(property, kind: kind), let wire = ACPWireObject(property)
        else { return nil }
        let keys: (minimum: String, maximum: String, limit: UInt64)
        switch kind {
        case "string": keys = ("minLength", "maxLength", UInt64(UInt32.max))
        case "array": keys = ("minItems", "maxItems", UInt64.max)
        default:
            return FormProperty(id: Data(name.utf8), name: name, wire: wire, minimumCount: nil, maximumCount: nil)
        }
        let rawMinimum = nonNull(property[keys.minimum])
        let rawMaximum = nonNull(property[keys.maximum])
        let minimum = ACPJSON.uint64(rawMinimum)
        let maximum = ACPJSON.uint64(rawMaximum)
        guard rawMinimum == nil || minimum.map({ $0 <= keys.limit }) == true,
            rawMaximum == nil || maximum.map({ $0 <= keys.limit }) == true
        else { return nil }
        return FormProperty(id: Data(name.utf8), name: name, wire: wire, minimumCount: minimum, maximumCount: maximum)
    }

    private static func isFormProperty(_ property: JSONRecord, kind: String) -> Bool {
        switch kind {
        case "string":
            return (nonNull(property["enum"]).map(validEnum) ?? true)
                && (nonNull(property["oneOf"]).map(validChoices) ?? true)
                && validStrings(property, ["format", "pattern"])
        case "number", "integer":
            return ["minimum", "maximum"].allSatisfy { key in
                guard let value = nonNull(property[key]) else { return true }
                return kind == "integer" ? jsonInteger(value) != nil : jsonNumber(value) != nil
            }
        case "array":
            guard let items = property["items"] as? JSONRecord else { return false }
            switch items["type"] {
            case nil:
                return nonNull(items["enum"]) == nil && validChoices(items["anyOf"])
            case let type as String where !type.isEmpty:
                // Custom and future item types stay opaque for the host.
                return type != "string" || validEnum(items["enum"])
            default:
                return false
            }
        case "object", "null":
            return false
        default:
            return true  // Extension and future property schemas stay opaque.
        }
    }

    private static func normalizeFormProperty(_ raw: JSONRecord) -> JSONRecord {
        guard let kind = raw["type"] as? String else { return raw }
        var property = raw
        switch kind {
        case "string":
            normalizeOptional(&property, "default") { $0 as? String }
            normalizeChoices(&property, "oneOf")
        case "integer":
            normalizeOptional(&property, "default", decode: jsonInteger)
        case "number":
            normalizeOptional(&property, "default", decode: jsonNumber)
        case "boolean":
            normalizeOptional(&property, "default") { raw -> Bool? in
                guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
                return value.boolValue
            }
        case "array":
            normalizeOptional(&property, "default") { raw in
                (raw as? [Any])?.compactMap { $0 as? String }
            }
            if var items = property["items"] as? JSONRecord,
                items["type"] == nil || items["type"] as? String == "string"
            {
                normalizeOptional(&items, "_meta") { $0 as? JSONRecord }
                if items["type"] == nil {
                    normalizeChoices(&items, "anyOf")
                }
                property["items"] = items
            }
        default:
            return raw
        }
        normalizeOptional(&property, "title") { $0 as? String }
        normalizeOptional(&property, "description") { $0 as? String }
        normalizeOptional(&property, "_meta") { $0 as? JSONRecord }
        return property
    }

    private static func normalizeChoices(_ record: inout JSONRecord, _ key: String) {
        guard let choices = record[key] as? [JSONRecord] else { return }
        record[key] = choices.map { raw in
            var choice = raw
            normalizeOptional(&choice, "description") { $0 as? String }
            normalizeOptional(&choice, "_meta") { $0 as? JSONRecord }
            return choice
        }
    }

    private static func normalizeOptional<Value>(
        _ record: inout JSONRecord, _ key: String, decode: (Any) -> Value?
    ) {
        guard let raw = nonNull(record[key]) else { return }
        if let value = decode(raw) {
            record[key] = value
        } else {
            record.removeValue(forKey: key)
        }
    }

    private static func validStrings(_ property: JSONRecord, _ keys: [String]) -> Bool {
        keys.allSatisfy { key in nonNull(property[key]).map { $0 is String } ?? true }
    }

    private static func jsonInteger(_ raw: Any) -> Int? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        if let integer = Int(value.stringValue) { return integer }
        guard let decimal = Decimal(string: value.stringValue, locale: Locale(identifier: "en_US_POSIX")) else {
            return nil
        }
        return Int(NSDecimalNumber(decimal: decimal).stringValue)
    }

    private static func jsonNumber(_ raw: Any) -> Double? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
            value.doubleValue.isFinite
        else { return nil }
        return value.doubleValue
    }

    private static func nonNull(_ value: Any?) -> Any? {
        value is NSNull ? nil : value
    }

    private static func validEnum(_ raw: Any?) -> Bool {
        guard let values = raw as? [String], !values.isEmpty else { return false }
        return Set(values.map { Data($0.utf8) }).count == values.count
    }

    private static func validChoices(_ raw: Any?) -> Bool {
        guard let choices = raw as? [JSONRecord], !choices.isEmpty else { return false }
        let values = choices.compactMap { choice -> String? in
            guard choice["title"] is String else { return nil }
            return choice["const"] as? String
        }
        return values.count == choices.count && validEnum(values)
    }
}
