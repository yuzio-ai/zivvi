import CoreFoundation
import Foundation

public struct ACPSessionMode: Sendable, Equatable {
    public let id: String
    public let name: String
    public let description: String?
    public let metadata: ACPWireObject?

    public init?(_ record: JSONRecord) {
        guard let id = record["id"] as? String,
            let name = record["name"] as? String
        else { return nil }
        self.id = id
        self.name = name
        description = record["description"] as? String
        metadata = record["_meta"].flatMap(ACPWireObject.object)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id.utf8.elementsEqual(rhs.id.utf8) && lhs.name == rhs.name
            && lhs.description == rhs.description && lhs.metadata == rhs.metadata
    }
}

public struct ACPSessionModeState: Sendable, Equatable {
    public let currentModeID: String
    public let availableModes: [ACPSessionMode]
    public let metadata: ACPWireObject?

    public init?(_ record: JSONRecord) {
        guard let id = record["currentModeId"] as? String,
            let list = record["availableModes"] as? [Any]
        else { return nil }
        currentModeID = id
        var ids: Set<Data> = []
        availableModes = list.compactMap { raw in
            guard let item = raw as? JSONRecord, let mode = ACPSessionMode(item),
                ids.insert(Data(mode.id.utf8)).inserted
            else { return nil }
            return mode
        }
        metadata = record["_meta"].flatMap(ACPWireObject.object)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.currentModeID.utf8.elementsEqual(rhs.currentModeID.utf8)
            && lhs.availableModes == rhs.availableModes && lhs.metadata == rhs.metadata
    }

    /// Initial mode state in a session/new, session/load, or session/resume result.
    public static func parseSetupResult(_ result: JSONRecord) -> Self? {
        (result["modes"] as? JSONRecord).flatMap(Self.init)
    }
}

public struct ACPCurrentModeUpdate: Sendable, Equatable {
    public let currentModeID: String
    public let metadata: ACPWireObject?

    public init?(_ update: JSONRecord) {
        guard update["sessionUpdate"] as? String == "current_mode_update",
            let id = update["currentModeId"] as? String
        else { return nil }
        currentModeID = id
        metadata = update["_meta"].flatMap(ACPWireObject.object)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.currentModeID.utf8.elementsEqual(rhs.currentModeID.utf8) && lhs.metadata == rhs.metadata
    }
}

public struct ACPAvailableCommand: Sendable, Equatable {
    public let name: String
    public let description: String
    public let inputHint: String?
    public let inputMetadata: ACPWireObject?
    public let metadata: ACPWireObject?

    public init?(_ record: JSONRecord) {
        guard let name = record["name"] as? String, let description = record["description"] as? String
        else { return nil }
        if let input = record["input"] as? JSONRecord, let hint = input["hint"] as? String {
            inputHint = hint
            inputMetadata = input["_meta"].flatMap(ACPWireObject.object)
        } else {
            inputHint = nil
            inputMetadata = nil
        }
        self.name = name
        self.description = description
        metadata = record["_meta"].flatMap(ACPWireObject.object)
    }
}

public struct ACPAvailableCommandsUpdate: Sendable, Equatable {
    public let availableCommands: [ACPAvailableCommand]
    public let metadata: ACPWireObject?

    public init?(_ update: JSONRecord) {
        guard update["sessionUpdate"] as? String == "available_commands_update",
            let list = update["availableCommands"] as? [Any]
        else { return nil }
        var names: Set<Data> = []
        availableCommands = list.compactMap { raw in
            guard let item = raw as? JSONRecord, let command = ACPAvailableCommand(item),
                names.insert(Data(command.name.utf8)).inserted
            else { return nil }
            return command
        }
        metadata = update["_meta"].flatMap(ACPWireObject.object)
    }
}

/// Session choices in reader order. JSONRPCConnection protects access with its lock.
struct ACPSessionControlTimeline {
    enum Value: Sendable {
        case select(String)
        case boolean
    }

    enum Operation: Sendable {
        case new
        case restore(Data)
        case prompt(Data)
        case setMode(Data, Data)
        case setConfig(Data, Data, Value)
        case close(Data)

        static func decode(method: String, params: JSONRecord?) throws -> Self? {
            if method == ACPProtocol.Method.sessionNew { return .new }
            guard
                [
                    ACPProtocol.Method.sessionLoad, ACPProtocol.Method.sessionResume, ACPProtocol.Method.sessionSetMode,
                    ACPProtocol.Method.sessionSetConfigOption, ACPProtocol.Method.sessionClose,
                    ACPProtocol.Method.sessionDelete, ACPProtocol.Method.sessionPrompt,
                ].contains(method)
            else { return nil }
            guard let session = params?["sessionId"] as? String else {
                throw ACPClientError.invalidParameters("sessionId")
            }
            let key = Data(session.utf8)
            switch method {
            case ACPProtocol.Method.sessionLoad, ACPProtocol.Method.sessionResume: return .restore(key)
            case ACPProtocol.Method.sessionClose: return .close(key)
            case ACPProtocol.Method.sessionDelete: return nil
            case ACPProtocol.Method.sessionPrompt: return .prompt(key)
            case ACPProtocol.Method.sessionSetMode:
                guard let mode = params?["modeId"] as? String else {
                    throw ACPClientError.invalidParameters("modeId")
                }
                return .setMode(key, Data(mode.utf8))
            default:
                guard let id = params?["configId"] as? String else {
                    throw ACPClientError.invalidParameters("configId")
                }
                let type = params?["type"]
                if type == nil || type is NSNull || (type as? String).map({ $0 != "boolean" }) == true,
                    let value = params?["value"] as? String
                {
                    return .setConfig(key, Data(id.utf8), .select(value))
                }
                if type as? String == "boolean", let value = params?["value"] as? NSNumber,
                    CFGetTypeID(value) == CFBooleanGetTypeID()
                {
                    return .setConfig(key, Data(id.utf8), .boolean)
                }
                throw ACPClientError.invalidParameters("value")
            }
        }
    }

    private struct Choices {
        var modes: Set<Data> = []
        var config: [Data: ACPSessionConfigOption] = [:]

        mutating func apply(_ record: JSONRecord) {
            if let modes = ACPSessionModeState.parseSetupResult(record) {
                self.modes = Set(modes.availableModes.map { Data($0.id.utf8) })
            }
            if let options = ACPSessionConfigOption.parseList(record["configOptions"]) { apply(options) }
        }

        mutating func apply(_ options: [ACPSessionConfigOption]) {
            config = Dictionary(uniqueKeysWithValues: options.map { (Data($0.id.utf8), $0) })
        }
    }

    private struct EarlyOptions {
        let options: [ACPSessionConfigOption]
        let bytes: Int
    }

    private struct Recovery {
        let startOrder: Int
        var choices = Choices()
    }

    private struct SetterReceipt {
        let session: Data
        let startOrder: Int
    }

    private let maximumPendingReceipts: Int
    private var sessions: [Data: Choices] = [:]
    private var pending: [JSONRPCID: Operation] = [:]
    private var creationReceipts: [JSONRPCID: Int] = [:]
    private var restorationReceipts: [JSONRPCID: (session: Data, startOrder: Int)] = [:]
    private var setterReceipts: [JSONRPCID: SetterReceipt] = [:]
    private var restoring: [Data: Recovery] = [:]
    private var earlyOptions: [Data: EarlyOptions] = [:]

    init(maximumPendingReceipts: Int) {
        self.maximumPendingReceipts = maximumPendingReceipts
    }

    func validate(_ operation: Operation) throws {
        switch operation {
        case .new:
            guard creationReceipts.count < maximumPendingReceipts else {
                throw JSONRPCConnectionError.failure("Too many unconfirmed session creations")
            }
        case .prompt(let session):
            guard restoring[session] == nil, sessions[session] != nil else {
                throw ACPClientError.invalidParameters("sessionId: session setup is incomplete")
            }
        case .setMode(let session, let mode):
            guard restoring[session] == nil, sessions[session]?.modes.contains(mode) == true else {
                throw ACPClientError.invalidParameters("modeId")
            }
        case .setConfig(let session, let id, let value):
            guard restoring[session] == nil, let option = sessions[session]?.config[id] else {
                throw ACPClientError.invalidParameters("configId")
            }
            switch (option, value) {
            case (.select(let option), .select(let expected)):
                guard option.options.contains(where: { $0.value.utf8.elementsEqual(expected.utf8) }) else {
                    throw ACPClientError.invalidParameters("value")
                }
            case (.boolean, .boolean): break
            default: throw ACPClientError.invalidParameters("value")
            }
            guard setterReceipts.count < maximumPendingReceipts else {
                throw JSONRPCConnectionError.failure("Too many unsettled session configuration setters")
            }
        case .restore(let session):
            guard restorationReceipts.count < maximumPendingReceipts else {
                throw JSONRPCConnectionError.failure("Too many unconfirmed session recoveries")
            }
            guard restoring[session] == nil else {
                throw ACPClientError.invalidParameters("sessionId: recovery already pending")
            }
        default: break
        }
    }

    mutating func sent(_ operation: Operation, id: JSONRPCID, startOrder: Int) {
        switch operation {
        case .new:
            creationReceipts[id] = startOrder
        case .prompt, .close: return
        case .setConfig(let session, _, _):
            setterReceipts[id] = SetterReceipt(session: session, startOrder: startOrder)
            return
        case .restore(let session):
            restoring[session] = Recovery(startOrder: startOrder)
            restorationReceipts[id] = (session, startOrder)
        default: break
        }
        pending[id] = operation
    }

    // A local timeout cannot make an ID assigned by a later wire response reusable.
    mutating func takeCreationReceipt(
        _ response: JSONRPCResponse, order: Int, knownSessions: Set<Data>
    ) -> Result<String, ACPClientError>? {
        guard let startOrder = creationReceipts.removeValue(forKey: response.id), !response.isError else {
            return nil
        }
        guard order > startOrder, let id = response.resultRecord?["sessionId"] as? String
        else { return .failure(.invalidSessionCreationResult) }
        guard !knownSessions.contains(Data(id.utf8)) else { return .failure(.reusedSessionID) }
        return .success(id)
    }

    mutating func takeRestorationIdentity(_ response: JSONRPCResponse) -> Data? {
        guard let receipt = restorationReceipts.removeValue(forKey: response.id),
            response.receiveOrder > receipt.startOrder, response.resultRecord != nil
        else { return nil }
        return receipt.session
    }

    mutating func abandon(_ id: JSONRPCID) {
        guard let operation = pending.removeValue(forKey: id) else { return }
        if case .restore(let session) = operation { detach(session) }
        clearEarlyOptionsIfIdle()
    }

    mutating func discardSetterReceipt(_ id: JSONRPCID) {
        setterReceipts.removeValue(forKey: id)
    }

    // The caller's wait can end while the Agent still owns the request.
    mutating func observeSetterReceipt(_ response: JSONRPCResponse) {
        guard let receipt = setterReceipts[response.id], response.receiveOrder > receipt.startOrder else { return }
        setterReceipts.removeValue(forKey: response.id)
        if !response.isError, let options = ACPSessionConfigOption.parseList(response.resultRecord?["configOptions"]) {
            sessions[receipt.session]?.apply(options)
        }
    }

    private mutating func clearEarlyOptionsIfIdle() {
        if !pending.values.contains(where: { if case .new = $0 { true } else { false } }) {
            earlyOptions.removeAll()
        }
    }

    mutating func observe(_ response: JSONRPCResponse) {
        guard let operation = pending.removeValue(forKey: response.id) else { return }
        defer { clearEarlyOptionsIfIdle() }
        let result = response.isError ? nil : response.resultRecord
        switch operation {
        case .new:
            guard let result, let id = result["sessionId"] as? String else { return }
            let session = Data(id.utf8)
            var choices = Choices()
            if let early = earlyOptions.removeValue(forKey: session) { choices.apply(early.options) }
            choices.apply(result)
            sessions[session] = choices
        case .restore(let session):
            guard var recovery = restoring.removeValue(forKey: session),
                response.receiveOrder > recovery.startOrder, !response.isError
            else { return }
            // Success or an invalid result makes pre-recovery setter replies stale.
            detach(session)
            guard let result else { return }
            recovery.choices.apply(result)
            sessions[session] = recovery.choices
        case .close, .prompt, .setMode, .setConfig: break
        }
    }

    mutating func observe(_ notification: JSONRPCNotification, bytes: Int) {
        guard notification.method == ACPProtocol.Method.sessionUpdate,
            let id = notification.params["sessionId"] as? String,
            let update = notification.params["update"] as? JSONRecord,
            update["sessionUpdate"] as? String == "config_option_update",
            let options = ACPSessionConfigOption.parseList(update["configOptions"])
        else { return }
        let session = Data(id.utf8)
        if let recovery = restoring[session] {
            if notification.receiveOrder > recovery.startOrder {
                restoring[session]?.choices.apply(options)
            } else {
                sessions[session]?.apply(options)
            }
        } else if sessions[session] != nil {
            sessions[session]?.apply(options)
        } else if pending.values.contains(where: { if case .new = $0 { true } else { false } }),
            earlyOptions.count < 64, earlyOptions.values.reduce(bytes, { $0 + $1.bytes }) <= 256 * 1_024
        {
            earlyOptions[session] = .init(options: options, bytes: bytes)
        }
    }

    mutating func detach(_ session: Data) {
        sessions.removeValue(forKey: session)
        restoring.removeValue(forKey: session)
        earlyOptions.removeValue(forKey: session)
        setterReceipts = setterReceipts.filter { $0.value.session != session }
        pending = pending.filter { _, operation in
            switch operation {
            case .restore(let target): target != session
            default: true
            }
        }
    }
}
