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

extension JSONRPCRequest {
    public var clientMethod: ACPClientMethod? { ACPClientMethod(rawValue: method) }
    public var sessionID: String? { params["sessionId"] as? String }
    public var parentRequestID: JSONRPCID? { JSONRPCID(jsonValue: params["requestId"]) }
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
    case url(id: String, address: String)
    case form(properties: [String: JSONRecord], required: Set<String>)

    public init?(_ params: JSONRecord, maximumFormFields: Int? = nil) {
        switch params["mode"] as? String {
        case "url":
            guard let id = params["elicitationId"] as? String, !id.isEmpty,
                  let address = params["url"] as? String else { return nil }
            self = .url(id: id, address: address)
        case "form":
            guard let schema = params["requestedSchema"] as? JSONRecord,
                  schema["type"] as? String == "object",
                  let properties = schema["properties"] as? [String: JSONRecord],
                  maximumFormFields.map({ properties.count <= $0 }) ?? true else { return nil }
            let required = Set(schema["required"] as? [String] ?? [])
            guard required.isSubset(of: Set(properties.keys)) else { return nil }
            self = .form(properties: properties, required: required)
        default:
            return nil
        }
    }
}
