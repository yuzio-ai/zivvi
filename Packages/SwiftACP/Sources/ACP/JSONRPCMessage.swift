import Foundation
import CoreFoundation

public typealias JSONRecord = [String: Any]

public enum JSONRPCConnectionError: Error, CustomStringConvertible {
    case failure(String)

    public var description: String {
        switch self {
        case .failure(let message): message
        }
    }
}

/// Preserves the JSON-RPC 2.0 ID type and the UTF-8 bytes of string IDs.
public enum JSONRPCID: Hashable, Sendable, Codable, CustomStringConvertible {
    case int(Int)
    case string(String)
    case null

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.int(let left), .int(let right)): left == right
        case (.string(let left), .string(let right)): left.utf8.elementsEqual(right.utf8)
        case (.null, .null): true
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .int(let value):
            hasher.combine(0)
            hasher.combine(value)
        case .string(let value):
            hasher.combine(1)
            hasher.combine(value.utf8.count)
            for byte in value.utf8 { hasher.combine(byte) }
        case .null:
            hasher.combine(2)
        }
    }

    public init?(jsonValue: Any?) {
        guard let value = jsonValue else { return nil }
        if value is NSNull {
            self = .null
            return
        }
        if let string = value as? String {
            self = .string(string)
            return
        }
        if let intValue = JSONRPCWireFrame.parseJSONInt(value) {
            self = .int(intValue)
            return
        }
        return nil
    }

    public var jsonValue: Any {
        switch self {
        case .int(let value): return value
        case .string(let value): return value
        case .null: return NSNull()
        }
    }

    public var description: String {
        switch self {
        case .int(let value): return String(value)
        case .string(let value): return value
        case .null: return "null"
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
            return
        }
        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
            return
        }
        throw DecodingError.typeMismatch(
            JSONRPCID.self,
            DecodingError.Context(
                codingPath: decoder.codingPath, debugDescription: "JSON-RPC ID must be an integer, string, or null")
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

/// Structured JSON-RPC 2.0 error payload.
public struct JSONRPCError: Error, Sendable, Equatable, CustomStringConvertible {
    public let code: Int
    public let message: String
    public let dataJSON: Data?

    public init(code: Int, message: String, dataJSON: Data? = nil) {
        self.code = code
        self.message = message
        self.dataJSON = dataJSON
    }

    public var dataObject: Any? {
        guard let dataJSON else { return nil }
        return try? JSONSerialization.jsonObject(with: dataJSON, options: [.fragmentsAllowed])
    }

    public var description: String { "JSON-RPC error \(code): \(message)" }
}

/// Inbound JSON-RPC 2.0 response matched to an outbound client request.
// Wire objects are decoded by JSONSerialization without mutable containers.
public struct JSONRPCResponse: @unchecked Sendable {
    public let id: JSONRPCID
    public let result: Any?
    public let resultJSON: Data?
    public let error: JSONRPCError?
    public let raw: JSONRecord
    public internal(set) var receiveOrder = 0

    fileprivate init(id: JSONRPCID, result: Any?, resultJSON: Data?, error: JSONRPCError?, raw: JSONRecord) {
        self.id = id
        self.result = result
        self.resultJSON = resultJSON
        self.error = error
        self.raw = raw
    }

    public var isError: Bool { error != nil }
    public var resultRecord: JSONRecord? { result as? JSONRecord }

    public func decodeResult<T: Decodable>(_ type: T.Type, decoder: JSONDecoder = JSONDecoder()) throws -> T {
        guard let resultJSON else {
            throw JSONRPCConnectionError.failure("JSON-RPC response missing result payload")
        }
        return try decoder.decode(type, from: resultJSON)
    }
}

/// Observes one opted-in response at its exact position in the inbound stream.
/// Reading the boundary does not claim the request's response waiter.
public final class JSONRPCResponseBoundary: @unchecked Sendable {
    private let lock = NSLock()
    private var response: JSONRPCResponse?

    public init() {}

    public var observedResponse: JSONRPCResponse? { lock.withLock { response } }

    func record(_ response: JSONRPCResponse) {
        lock.withLock {
            if self.response == nil { self.response = response }
        }
    }
}

/// Inbound JSON-RPC 2.0 request initiated by the agent (both `id` and `method` present).
public struct JSONRPCRequest: @unchecked Sendable {
    public internal(set) var receiveOrder = 0
    var elicitationPreflightError: JSONRPCError?
    /// Present when the ACP client opted into managed reverse requests.
    public internal(set) var managed: ACPIncomingRequest?
    public let id: JSONRPCID
    public let method: String
    public let params: JSONRecord
    public let paramsJSON: Data?
    public let raw: JSONRecord

    fileprivate init(id: JSONRPCID, method: String, params: JSONRecord, paramsJSON: Data?, raw: JSONRecord) {
        self.id = id
        self.method = method
        self.params = params
        self.paramsJSON = paramsJSON
        self.raw = raw
    }

    /// Constructs a host-generated request, taking an immutable JSON snapshot.
    public init(id: JSONRPCID, method: String, params: JSONRecord) throws {
        let record: JSONRecord = ["jsonrpc": "2.0", "id": id.jsonValue, "method": method, "params": params]
        guard case .request(let request) = try JSONRPCWireFrame.classify(record) else {
            throw JSONRPCConnectionError.failure("Malformed JSON-RPC request")
        }
        self = request
    }

    public func decodeParams<T: Decodable>(_ type: T.Type, decoder: JSONDecoder = JSONDecoder()) throws -> T {
        guard let paramsJSON else {
            throw JSONRPCConnectionError.failure("JSON-RPC request missing params payload")
        }
        return try decoder.decode(type, from: paramsJSON)
    }
}

enum ACPSubagentProjection {
    case unprocessed, historical, projected
}

/// Inbound JSON-RPC 2.0 notification (no `id`, has `method`).
public struct JSONRPCNotification: @unchecked Sendable {
    public let method: String
    public let params: JSONRecord
    public let paramsJSON: Data?
    public let raw: JSONRecord
    public internal(set) var receiveOrder = 0
    /// Local endpoint identity for a completion matched to a host-associated request-scoped URL.
    public internal(set) var requestScopedElicitationOwner: UUID?
    var subagentProjection = ACPSubagentProjection.unprocessed

    fileprivate init(method: String, params: JSONRecord, paramsJSON: Data?, raw: JSONRecord) {
        self.method = method
        self.params = params
        self.paramsJSON = paramsJSON
        self.raw = raw
    }

    public func decodeParams<T: Decodable>(_ type: T.Type, decoder: JSONDecoder = JSONDecoder()) throws -> T {
        guard let paramsJSON else {
            throw JSONRPCConnectionError.failure("JSON-RPC notification missing params payload")
        }
        return try decoder.decode(type, from: paramsJSON)
    }
}

/// Ordered inbound non-response message delivered to upper-layer protocol consumers.
public enum JSONRPCInboundMessage: Sendable {
    case request(JSONRPCRequest)
    case notification(JSONRPCNotification)

    public var receiveOrder: Int {
        switch self {
        case .request(let request): request.receiveOrder
        case .notification(let notification): notification.receiveOrder
        }
    }
}

/// Classification of any decoded JSON-RPC 2.0 wire object.
public enum JSONRPCWireFrame: Sendable {
    case response(JSONRPCResponse)
    case request(JSONRPCRequest)
    case notification(JSONRPCNotification)
}

extension JSONRPCWireFrame {
    static func parseJSONInt(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            !CFNumberIsFloatType(number as CFNumber)
        else { return nil }
        return Int(number.stringValue)
    }

    public static func classify(_ record: JSONRecord) throws -> JSONRPCWireFrame {
        guard JSONSerialization.isValidJSONObject(record) else {
            throw JSONRPCConnectionError.failure("Invalid JSON-RPC payload")
        }
        let frame = try JSONSerialization.data(withJSONObject: record)
        return try classifyDecoded(decodeRecord(frame))
    }

    static func decodeRecord(_ frame: Data) throws -> JSONRecord {
        let json = try decodeJSON(frame)
        guard let record = json as? JSONRecord else {
            throw JSONRPCConnectionError.failure("Protocol record is not an object")
        }
        return record
    }

    static func decodeJSON(_ frame: Data) throws -> Any {
        guard !frame.contains(0), String(data: frame, encoding: .utf8) != nil else {
            throw JSONRPCConnectionError.failure("Malformed protocol record")
        }
        do { return try JSONSerialization.jsonObject(with: frame, options: [.fragmentsAllowed]) } catch {
            throw JSONRPCConnectionError.failure("Malformed protocol record")
        }
    }

    static func classifyDecoded(_ record: JSONRecord) throws -> JSONRPCWireFrame {
        guard record["jsonrpc"] as? String == "2.0" else {
            throw JSONRPCConnectionError.failure("Unsupported JSON-RPC version")
        }

        let hasResult = record.keys.contains("result")
        let hasError = record.keys.contains("error")
        if record.keys.contains("method") {
            guard let method = record["method"] as? String, !method.isEmpty, !hasResult, !hasError else {
                throw JSONRPCConnectionError.failure("Malformed JSON-RPC request or notification")
            }
            let params: JSONRecord
            let paramsJSON: Data?
            if let rawParams = record["params"] {
                if let dict = rawParams as? JSONRecord {
                    params = dict
                    paramsJSON = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
                } else if JSONSerialization.isValidJSONObject(rawParams) {
                    params = [:]
                    paramsJSON = try JSONSerialization.data(withJSONObject: rawParams, options: [.fragmentsAllowed])
                } else {
                    throw JSONRPCConnectionError.failure("Malformed JSON-RPC params")
                }
            } else {
                params = [:]
                paramsJSON = nil
            }

            if !record.keys.contains("id") {
                return .notification(
                    JSONRPCNotification(method: method, params: params, paramsJSON: paramsJSON, raw: record))
            }
            guard let id = JSONRPCID(jsonValue: record["id"]) else {
                throw JSONRPCConnectionError.failure("Malformed JSON-RPC request ID")
            }
            return .request(JSONRPCRequest(id: id, method: method, params: params, paramsJSON: paramsJSON, raw: record))
        }

        guard hasResult != hasError else {
            throw JSONRPCConnectionError.failure("JSON-RPC response must contain exactly one of result or error")
        }
        if hasError {
            guard let errorDict = record["error"] as? JSONRecord,
                let code = parseJSONInt(errorDict["code"]),
                let message = errorDict["message"] as? String
            else {
                throw JSONRPCConnectionError.failure("Malformed JSON-RPC error object")
            }
            let dataJSON: Data?
            if let rawData = errorDict["data"] {
                dataJSON = try JSONSerialization.data(withJSONObject: rawData, options: [.fragmentsAllowed])
            } else {
                dataJSON = nil
            }
            if record["id"] == nil {
                throw JSONRPCConnectionError.failure("JSON-RPC error \(code): \(message)")
            }
            guard let id = JSONRPCID(jsonValue: record["id"]) else {
                throw JSONRPCConnectionError.failure("Malformed JSON-RPC response ID")
            }
            let error = JSONRPCError(code: code, message: message, dataJSON: dataJSON)
            return .response(JSONRPCResponse(id: id, result: nil, resultJSON: nil, error: error, raw: record))
        }

        guard let id = JSONRPCID(jsonValue: record["id"]), let result = record["result"] else {
            throw JSONRPCConnectionError.failure("Malformed JSON-RPC response ID or result")
        }
        let resultJSON = try JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed])
        return .response(JSONRPCResponse(id: id, result: result, resultJSON: resultJSON, error: nil, raw: record))
    }
}
