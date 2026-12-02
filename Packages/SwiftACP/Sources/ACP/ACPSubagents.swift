import Foundation

public struct ACPSubagentUpdate: Sendable, Equatable {
    public let id: String
    public let title: ACPPatch<String>
    public let description: ACPPatch<String>
    public let state: ACPPatch<ACPWireObject>
    public let canCancel: ACPPatch<Bool>
    public let cwd: ACPPatch<String>
    public let additionalDirectories: ACPPatch<[String]>
    public let metadata: ACPPatch<ACPWireObject>

    public init?(_ update: JSONRecord) {
        guard let id = update["sessionId"] as? String,
            let cwd = try? ACPPatch<String>.parse(
                update, "cwd",
                decode: {
                    guard let path = $0 as? String, ACPSessionSetupOptions.isAbsoluteWirePath(path) else { return nil }
                    return path
                }),
            let directories = try? ACPPatch<[String]>.parse(
                update, "additionalDirectories",
                decode: {
                    guard let paths = $0 as? [String], paths.allSatisfy(ACPSessionSetupOptions.isAbsoluteWirePath)
                    else {
                        return nil
                    }
                    return paths
                })
        else { return nil }
        self.id = id
        self.title = (try? ACPPatch<String>.parse(update, "title")) ?? .unchanged
        self.description = (try? ACPPatch<String>.parse(update, "description")) ?? .unchanged
        self.state =
            (try? ACPPatch<ACPWireObject>.parse(update, "state") { raw in
                guard let record = raw as? JSONRecord, record["state"] is String else { return nil }
                return ACPWireObject(record)
            }) ?? .unchanged
        self.canCancel =
            (try? ACPPatch<Bool>.parse(update, "capabilities") { raw in
                guard let record = raw as? JSONRecord else { return nil }
                return record["cancel"] is JSONRecord
            }) ?? .unchanged
        self.cwd = cwd
        self.additionalDirectories = directories
        self.metadata =
            (try? ACPPatch<ACPWireObject>.parse(update, "_meta", decode: ACPWireObject.object)) ?? .unchanged
    }

    var reportsIdle: Bool? {
        switch state {
        case .unchanged: nil
        case .clear: false
        case .replace(let value): value.record["state"] as? String == "idle"
        }
    }

    var reportsCancellation: Bool {
        guard case .replace(let value) = state else { return false }
        return reportsIdle == true && value.record["stopReason"] as? String == "cancelled"
    }
}

public enum ACPSessionMessageUpdate: Sendable, Equatable {
    case message(
        id: String, sender: ACPPatch<String>, recipient: ACPPatch<String>,
        senderMessageID: ACPPatch<String>, recipientMessageID: ACPPatch<String>,
        content: ACPPatch<[ACPWireObject]>, metadata: ACPPatch<ACPWireObject>)
    case chunk(id: String, content: ACPWireObject, metadata: ACPWireObject?)

    public init?(_ update: JSONRecord) {
        guard let id = update["messageId"] as? String else { return nil }
        let metadata = (try? ACPPatch<ACPWireObject>.parse(update, "_meta", decode: ACPWireObject.object)) ?? .unchanged
        switch update["sessionUpdate"] as? String {
        case "session_message_chunk":
            guard let raw = update["content"], let content = ACPWireObject.content(raw) else { return nil }
            self = .chunk(id: id, content: content, metadata: metadata.applying(to: nil))
        case "session_message":
            let sender = (try? ACPPatch<String>.parse(update, "senderSessionId")) ?? .unchanged
            let recipient = (try? ACPPatch<String>.parse(update, "recipientSessionId")) ?? .unchanged
            let senderMessageID = (try? ACPPatch<String>.parse(update, "senderMessageId")) ?? .unchanged
            let recipientMessageID = (try? ACPPatch<String>.parse(update, "recipientMessageId")) ?? .unchanged
            let content =
                (try? ACPPatch<[ACPWireObject]>.parse(update, "content", decode: ACPWireObject.contentList))
                ?? .unchanged
            self = .message(
                id: id, sender: sender, recipient: recipient, senderMessageID: senderMessageID,
                recipientMessageID: recipientMessageID, content: content, metadata: metadata)
        default:
            return nil
        }
    }

    public var id: String {
        switch self {
        case .message(let id, _, _, _, _, _, _), .chunk(let id, _, _): id
        }
    }
}

public struct ACPSessionMessage: Sendable, Equatable {
    public private(set) var sender: String?
    public private(set) var recipient: String?
    public private(set) var senderMessageID: String?
    public private(set) var recipientMessageID: String?
    public private(set) var content: [ACPWireObject]?
    public private(set) var metadata: ACPWireObject?

    public init() {}

    public mutating func apply(_ update: ACPSessionMessageUpdate) {
        switch update {
        case .message(
            _, let sender, let recipient, let senderMessageID, let recipientMessageID, let content, let metadata):
            self.sender = sender.applying(to: self.sender)
            self.recipient = recipient.applying(to: self.recipient)
            self.senderMessageID = senderMessageID.applying(to: self.senderMessageID)
            self.recipientMessageID = recipientMessageID.applying(to: self.recipientMessageID)
            self.content = content.applying(to: self.content)
            self.metadata = metadata.applying(to: self.metadata)
        case .chunk(_, let block, _):
            if content == nil { content = [] }
            content?.append(block)
        }
    }
}

public struct ACPSubagent: Sendable, Equatable {
    public let id: String
    public let parentID: String
    public internal(set) var title: String?
    public internal(set) var description: String?
    public internal(set) var state: ACPWireObject?
    public internal(set) var canCancel = false
    public internal(set) var cwd: String?
    public internal(set) var additionalDirectories: [String]?
    public internal(set) var metadata: ACPWireObject?
}

/// Connection-scoped identity and control state. ACPClient serializes access.
struct ACPSubagentRegistry {
    private var roots: Set<Data> = []
    private var recovering: [Data: Bool] = [:]
    private var closing: Set<Data> = []
    private var childRoots: [Data: Data] = [:]
    private var children: [Data: ACPSubagent] = [:]
    private var knownParents: [Data: Data] = [:]
    private var knownRoots: Set<Data> = []

    func canBindRoot(_ id: String) -> Bool {
        knownParents[Data(id.utf8)] == nil
    }

    mutating func bindRoot(_ id: String) -> Bool {
        guard canBindRoot(id) else { return false }
        let key = Data(id.utf8)
        roots.insert(key)
        knownRoots.insert(key)
        return true
    }

    mutating func beginRecovery(_ id: String) -> Bool {
        let key = Data(id.utf8)
        if recovering[key] != nil { return true }
        let wasBound = roots.contains(key)
        guard bindRoot(id) else { return false }
        discardChildren(of: key)
        recovering[key] = wasBound
        return true
    }

    mutating func suspendRootForClose(_ id: String) {
        let key = Data(id.utf8)
        if roots.contains(key) { closing.insert(key) }
    }

    mutating func rejectClose(_ id: String) {
        closing.remove(Data(id.utf8))
    }

    mutating func finishRecovery(_ id: String, succeeded: Bool) {
        let key = Data(id.utf8)
        guard let wasBound = recovering.removeValue(forKey: key), !succeeded else { return }
        if wasBound {
            discardChildren(of: key)
        } else {
            detachRoot(id)
        }
    }

    mutating func detachRoot(_ id: String) {
        let key = Data(id.utf8)
        roots.remove(key)
        recovering.removeValue(forKey: key)
        closing.remove(key)
        discardChildren(of: key)
    }

    private mutating func discardChildren(of root: Data) {
        for (key, owner) in childRoots where owner == root {
            childRoots.removeValue(forKey: key)
            children.removeValue(forKey: key)
        }
    }

    func sessionIDs(belongingTo rootID: String) -> Set<Data> {
        let root = Data(rootID.utf8)
        return Set(childRoots.filter { $0.value == root }.keys).union([root])
    }

    @discardableResult
    mutating func reserveChildIdentity(_ id: String, parentID: String) -> Bool {
        let parent = Data(parentID.utf8)
        let key = Data(id.utf8)
        guard key != parent, !knownRoots.contains(key),
            knownParents[key].map({ $0 == parent }) ?? true,
            let root = childRoots[parent] ?? (roots.contains(parent) ? parent : nil)
        else { return false }
        childRoots[key] = root
        knownParents[key] = parent
        return true
    }

    mutating func observe(parentID: String, update: ACPSubagentUpdate, historical: Bool) -> ACPSubagent? {
        guard reserveChildIdentity(update.id, parentID: parentID) else { return nil }
        let key = Data(update.id.utf8)
        var child = children[key] ?? ACPSubagent(id: update.id, parentID: parentID)
        child.title = update.title.applying(to: child.title)
        child.description = update.description.applying(to: child.description)
        child.metadata = update.metadata.applying(to: child.metadata)
        if !historical {
            child.cwd = update.cwd.applying(to: child.cwd)
            child.additionalDirectories = update.additionalDirectories.applying(to: child.additionalDirectories)
            child.state = update.state.applying(to: child.state)
            child.canCancel = update.canCancel.applying(to: child.canCancel) ?? false
        }
        children[key] = child
        return self.child(update.id)
    }

    func containsSession(_ id: String) -> Bool {
        let key = Data(id.utf8)
        return roots.contains(key) || childRoots[key] != nil
    }

    func isKnownChild(_ id: String) -> Bool { knownParents[Data(id.utf8)] != nil }

    func child(_ id: String) -> ACPSubagent? {
        let key = Data(id.utf8)
        guard let root = childRoots[key], var result = children[key] else { return nil }
        if recovering[root] != nil || closing.contains(root) { result.canCancel = false }
        return result
    }

    func root(ofChild id: String) -> Data? { childRoots[Data(id.utf8)] }
}
