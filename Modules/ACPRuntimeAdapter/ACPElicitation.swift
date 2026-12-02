import ACP
import Foundation
import AgentRuntimeCore
import ProcessSupervision

/// URL identifiers are opaque and unique within a live transport.
final class ACPElicitationCompletions: @unchecked Sendable {
    enum Reservation { case reserved, duplicate, full }

    private struct Entry {
        let broker: UUID
        let request: String
        var complete: (@Sendable () -> Void)?
    }

    private let lock = NSLock()
    private var entries: [Data: Entry] = [:]

    func reserve(_ id: String, broker: UUID, request: String) -> Reservation {
        lock.withLock {
            let key = Data(id.utf8)
            guard entries[key] == nil else { return .duplicate }
            guard entries.count < 4_096 else { return .full }
            entries[key] = Entry(broker: broker, request: request)
            return .reserved
        }
    }

    func accept(_ id: String, broker: UUID, request: String, complete: @escaping @Sendable () -> Void) {
        lock.withLock {
            let key = Data(id.utf8)
            guard entries[key]?.broker == broker, entries[key]?.request == request else { return }
            entries[key]?.complete = complete
        }
    }

    func remove(_ id: String, broker: UUID, request: String) {
        lock.withLock {
            let key = Data(id.utf8)
            guard entries[key]?.broker == broker, entries[key]?.request == request else { return }
            entries.removeValue(forKey: key)
        }
    }

    func removeAll(for broker: UUID) {
        lock.withLock { entries = entries.filter { $0.value.broker != broker } }
    }

    func complete(_ notification: JSONRPCNotification, broker: UUID? = nil) {
        guard let id = notification.params["elicitationId"] as? String else { return }
        let callback = lock.withLock { () -> (@Sendable () -> Void)? in
            let key = Data(id.utf8)
            guard let entry = entries[key], broker == nil || entry.broker == broker,
                  let callback = entry.complete else { return nil }
            entries.removeValue(forKey: key)
            return callback
        }
        callback?()
    }
}

struct ACPElicitation {
    enum PresentationError: Error {
        case unsupportedRequiredField
    }

    let display: RuntimeElicitation
    let externalID: String?

    init?(_ params: Record) throws {
        guard let payload = ACPElicitationPayload(params, maximumFormFields: 32) else { return nil }
        switch payload {
        case .url(let id, let address):
            guard let url = URL(string: address), url.scheme?.lowercased() == "https",
                  let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
                  id.utf8.count <= ACPInteractionBroker.maximumIDBytes else { return nil }
            externalID = id
            display = .url(url)
        case .form(let fields, let required):
            var definitions: [RuntimeElicitationField] = []
            let orderedFields = fields.sorted {
                if $0.name == $1.name { return $0.id.lexicographicallyPrecedes($1.id) }
                return $0.name < $1.name
            }
            for field in orderedFields {
                let property = field.normalizedRecord
                guard let rawKind = property["type"] as? String,
                      let kind = RuntimeElicitationField.Kind(rawValue: rawKind) else { return nil }
                let title = property["title"] as? String ?? field.name
                let format = property["format"] as? String
                guard !Self.isCredentialField([field.name, title, format ?? ""]) else { return nil }
                let choiceSchema = kind == .array ? (property["items"] as? Record ?? [:]) : property
                if kind == .array, let itemType = choiceSchema["type"] as? String, itemType != "string" {
                    if required.contains(field.id) { throw PresentationError.unsupportedRequiredField }
                    continue
                }
                let choices = Self.choices(choiceSchema)
                let initial = property["default"].flatMap { RuntimeElicitationValue(jsonValue: $0, kind: kind) }
                let definition = RuntimeElicitationField(
                    name: field.name, title: title, description: property["description"] as? String, kind: kind,
                    required: required.contains(field.id), choices: choices, defaultValue: initial,
                    minimum: kind == .number ? Self.number(property["minimum"]) : nil,
                    maximum: kind == .number ? Self.number(property["maximum"]) : nil,
                    minimumInteger: kind == .integer ? Self.integer(property["minimum"]) : nil,
                    maximumInteger: kind == .integer ? Self.integer(property["maximum"]) : nil,
                    minimumCount: field.minimumCount, maximumCount: field.maximumCount,
                    format: format, pattern: property["pattern"] as? String)
                definitions.append(definition)
            }
            externalID = nil
            display = .form(definitions)
        }
    }

    func response(_ answer: InteractionResponse) throws -> Record {
        switch answer {
        case .cancelled: return ["action": "cancel"]
        case .confirmed(false): return ["action": "decline"]
        case .confirmed(true):
            if case .url = display { return ["action": "accept"] }
        case .value(let encoded):
            if case .form(let fields) = display, encoded.utf8.count <= 65_536,
               let content = (try? JSONSerialization.jsonObject(with: Data(encoded.utf8))) as? NSDictionary,
               let keys = content.allKeys as? [String],
               Set(keys.map { Data($0.utf8) }).isSubset(of: Set(fields.map(\.id))),
               fields.allSatisfy({ field in
                   guard let value = content.object(forKey: field.name as NSString) else { return field.accepts(nil) }
                   guard let decoded = RuntimeElicitationValue(jsonValue: value, kind: field.kind) else { return false }
                   return field.accepts(decoded)
               }) {
                return ["action": "accept", "content": content]
            }
        }
        throw RuntimeFailure(.unsupportedInteraction,
                             String(localized: "回复内容不符合 ACP 请求的要求。", bundle: #bundle))
    }

    private static func choices(_ property: Record) -> [RuntimeElicitationField.Choice] {
        if let values = property["enum"] as? [String] {
            return values.map { .init(value: $0, title: $0) }
        }
        let entries = (property["oneOf"] as? [Record]) ?? (property["anyOf"] as? [Record]) ?? []
        return entries.compactMap {
            guard let value = $0["const"] as? String, let title = $0["title"] as? String else { return nil }
            return .init(value: value, title: title)
        }
    }

    private static func number(_ raw: Any?) -> Double? {
        guard let raw, case .number(let value) = RuntimeElicitationValue(jsonValue: raw, kind: .number) else { return nil }
        return value
    }

    private static func integer(_ raw: Any?) -> Int? {
        guard let raw, case .integer(let value) = RuntimeElicitationValue(jsonValue: raw, kind: .integer) else { return nil }
        return value
    }

    private static func isCredentialField(_ labels: [String]) -> Bool {
        let credentialLabels: Set<String> = [
            "password", "passphrase", "apikey", "accesstoken", "refreshtoken", "authtoken",
            "clientsecret", "privatekey", "recoverycode", "paymentcredential", "密码", "验证码",
            "访问令牌", "刷新令牌", "私钥", "恢复码"
        ]
        return labels.contains { credentialLabels.contains($0.lowercased().filter { $0.isLetter || $0.isNumber }) }
    }
}
