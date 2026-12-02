import Foundation

/// A v1 content block. The original fields remain available for extensions and forwarding.
public struct ACPContentBlock: Sendable, Equatable {
    public enum Resource: Sendable, Equatable {
        case text(uri: String, mimeType: String?, text: String)
        case blob(uri: String, mimeType: String?, base64: String)
    }

    public enum Value: Sendable, Equatable {
        case text(String)
        case image(mimeType: String, base64: String, uri: String?)
        case audio(mimeType: String, base64: String)
        case resourceLink(uri: String, name: String)
        case resource(Resource)
        case unknown(String)
    }

    public let value: Value
    public let wire: ACPWireObject
    public var record: JSONRecord { wire.record }

    public init?(_ record: JSONRecord) {
        self.init(record, validatesOptionalFields: true)
    }

    init?(inbound record: JSONRecord) {
        self.init(record, validatesOptionalFields: false)
    }

    private init?(_ record: JSONRecord, validatesOptionalFields: Bool) {
        guard let type = record["type"] as? String, !type.isEmpty, let wire = ACPWireObject(record),
            !validatesOptionalFields
                || (Self.optionalObject(record["annotations"]) && Self.optionalObject(record["_meta"]))
        else { return nil }
        let value: Value
        switch type {
        case "text":
            guard let text = record["text"] as? String else { return nil }
            value = .text(text)
        case "image", "audio":
            guard let mime = record["mimeType"] as? String, !mime.isEmpty,
                let data = Self.base64(record["data"])
            else { return nil }
            if type == "image" {
                guard Self.optionalString(record["uri"]) else { return nil }
                value = .image(mimeType: mime, base64: data, uri: record["uri"] as? String)
            } else {
                value = .audio(mimeType: mime, base64: data)
            }
        case "resource_link":
            guard let uri = record["uri"] as? String, !uri.isEmpty, let name = record["name"] as? String,
                ["mimeType", "title", "description"].allSatisfy({ Self.optionalString(record[$0]) }),
                record["size"] == nil || record["size"] is NSNull
                    || (JSONRPCWireFrame.parseJSONInt(record["size"]) ?? -1) >= 0
            else { return nil }
            value = .resourceLink(uri: uri, name: name)
        case "resource":
            guard let resource = record["resource"] as? JSONRecord, let uri = resource["uri"] as? String,
                !uri.isEmpty, Self.optionalString(resource["mimeType"])
            else { return nil }
            let mime = resource["mimeType"] as? String
            if let text = resource["text"] as? String, resource["blob"] == nil {
                value = .resource(.text(uri: uri, mimeType: mime, text: text))
            } else if let blob = Self.base64(resource["blob"]), resource["text"] == nil {
                value = .resource(.blob(uri: uri, mimeType: mime, base64: blob))
            } else {
                return nil
            }
        default:
            value = .unknown(type)
        }
        self.value = value
        self.wire = wire
    }

    private init(value: Value, wire: ACPWireObject) {
        self.value = value
        self.wire = wire
    }

    public static func text(_ text: String) -> Self {
        Self(value: .text(text), wire: ACPWireObject(["type": "text", "text": text])!)
    }

    public static func image(_ data: Data, mimeType: String, uri: String? = nil) -> Self? {
        var record: JSONRecord = ["type": "image", "data": data.base64EncodedString(), "mimeType": mimeType]
        record["uri"] = uri
        return Self(record)
    }

    public static func resourceLink(uri: String, name: String) -> Self? {
        Self(["type": "resource_link", "uri": uri, "name": name])
    }

    func validateForPrompt(capabilities: ACPPromptCapabilities) throws {
        switch value {
        case .text, .resourceLink: break
        case .image:
            guard capabilities.image else { throw ACPClientError.capabilityUnavailable("image") }
        case .audio:
            guard capabilities.audio else { throw ACPClientError.capabilityUnavailable("audio") }
        case .resource:
            guard capabilities.embeddedContext else { throw ACPClientError.capabilityUnavailable("embeddedContext") }
        case .unknown:
            throw ACPClientError.invalidParameters("prompt.content.type")
        }
    }

    private static func base64(_ raw: Any?) -> String? {
        guard let string = raw as? String, Data(base64Encoded: string) != nil else { return nil }
        return string
    }

    private static func optionalString(_ value: Any?) -> Bool {
        value == nil || value is NSNull || value is String
    }

    private static func optionalObject(_ value: Any?) -> Bool {
        value == nil || value is NSNull || value is JSONRecord
    }
}

/// One ordered update of a user message, Agent response, or Agent thought.
public struct ACPMessageChunk: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case user = "user_message_chunk"
        case agent = "agent_message_chunk"
        case thought = "agent_thought_chunk"
    }

    public let kind: Kind
    public let messageID: String?
    public let content: ACPContentBlock
    public let metadata: ACPWireObject?

    public init?(_ update: JSONRecord) {
        guard let tag = update["sessionUpdate"] as? String, let kind = Kind(rawValue: tag),
            let record = update["content"] as? JSONRecord, let content = ACPContentBlock(inbound: record)
        else { return nil }
        self.kind = kind
        self.messageID = update["messageId"] as? String
        self.content = content
        self.metadata = update["_meta"].flatMap(ACPWireObject.object)
    }
}
