import CoreFoundation
import Foundation
import OrchestrationCore

enum TaskToolEvent: Hashable, Sendable {
    case discovered, skillRead, invoked, committed
}

/// Only these business operations cross the Agent boundary. The same field descriptions
/// advertise the wire format and reject extra keys (including purported authority).
enum TaskMCPTool: String, CaseIterable {
    case skill = "task_management_skill", context = "task_context", get = "task_get", history = "task_history"
    case outcome = "task_outcome", create = "task_create", start = "task_start"
    case pause = "task_pause", resume = "task_resume", complete = "task_complete"
    case link = "task_link", report = "task_report_execution", observe = "task_observe_execution"
    case decision = "task_decide", block = "task_block", resolve = "task_resolve"

    case sources = "task_plan_sources", propose = "task_suggest_creation", approved = "task_creation_intent"

    static let semantic: [Self] = [.skill, .sources, .propose, .approved, .create, .outcome]
    static var workspace: [Self] { allCases.filter { ![.sources, .propose, .approved].contains($0) } }

    private var summary: String {
        switch self {
        case .sources: "List recent committed root assistant message IDs, excerpts and fingerprints for identifying a concrete plan."
        case .propose: "Offer to create a task from one exact published plan. No task is created by a suggestion."
        case .approved: "Read the exact source and authorized task-create arguments for this user-confirmed turn."
        case .skill: "Read the built-in task-management skill when the user intends to manage tracked work."
        case .context: "Read the host-authorized target, source and committed revision before choosing an action."
        case .get: "Read the bounded, committed task snapshot or phase context with scoped reference tokens and revision."
        case .history: "Read one linked message or turn excerpt using the token and revision returned by task_get."
        case .outcome: "Recover the original outcome after an unknown or lost response."
        case .create: "Create the authorized task. Optional phases contain stable IDs and plans. Supply linkPurpose to link the invoking history."
        case .start: "Start the explicitly targeted task or phase."
        case .pause: "Pause task tracking. Existing Agent activity may continue."
        case .resume: "Resume a paused task."
        case .complete: "Confirm completion of the targeted task or phase with provenance. Required acceptance is checked by the domain."
        case .link: "Link the invoking history with a purpose. Optionally identify a local turn or message within it."
        case .report: "Record Agent-reported execution activity using a stable execution ID."
        case .observe: "Record execution state from an existing local turn in the authorized history."
        case .decision: "Record a decision, its reason and provenance."
        case .block: "Record an unresolved blocker."
        case .resolve: "Resolve a blocker recorded by this principal."
        }
    }

    private var input: TaskMCPField {
        let target = TaskMCPField.object(["projectID": .uuid, "taskID": .uuid], ["phaseID": .uuid])
        let plan = TaskMCPField.object(["title": .text, "goal": .text],
                                       ["requirement": .text, "candidate": .text, "nextStep": .text])
        var required: [String: TaskMCPField] = ["target": target, "operationID": .uuid,
                                                "expectedRevision": .revision, "reason": .text]
        var optional: [String: TaskMCPField] = [:]
        switch self {
        case .skill, .context, .sources, .approved: return .object([:], [:])
        case .propose: return .object(["messageID": .uuid, "fingerprint": .text], [:])
        case .get: return .object(["target": target], [:])
        case .history: return .object(["target": target, "expectedRevision": .revision, "reference": .text], [:])
        case .outcome: return .object(["target": target, "operationID": .uuid], [:])
        case .create:
            required["plan"] = plan
            optional = ["phases": .array(.object(["id": .uuid, "plan": plan], [:])), "linkPurpose": .text]
        case .link:
            required["purpose"] = .text
            optional = ["turnID": .uuid, "messageID": .uuid]
        case .report, .observe:
            required["executionID"] = .uuid
            required["activity"] = .text
            if self == .observe { required["turnID"] = .uuid }
            else { required["state"] = .choice(["queued", "running", "succeeded", "failed", "interrupted", "unknown"]) }
        case .decision: required["decision"] = .text
        case .block: required["blockerID"] = .uuid; required["issue"] = .text
        case .resolve: required["blockerID"] = .uuid
        case .start, .pause, .resume, .complete: break
        }
        return .object(required, optional)
    }

    var descriptor: [String: Any] {
        ["name": rawValue, "description": summary, "inputSchema": input.schema]
    }

    func call(_ args: [String: Any], domain: any TaskWorkspace, access: WorkAccess,
              active: Bool, guidance: SemanticGuidanceChannel?, directory: String?, event: @Sendable (TaskToolEvent) -> Void) async throws -> [String: Any] {
        guard input.accepts(args) else { throw WorkRefusal.invalidInput }
        if self == .skill {
            guard let url = Bundle.main.url(forResource: "SKILL", withExtension: "md",
                                            subdirectory: "ProductSkills/task-management") else { throw CocoaError(.fileNoSuchFile) }
            let skill = try String(contentsOf: url, encoding: .utf8)
            return ["content": [["type": "text", "text": skill]]]
        }
        guard active, let binding = access.binding, case let .agent(_, segment, childID) = access.author else {
            throw WorkRefusal.forbidden
        }
        event(.invoked)
        let args = TaskMCPArguments(values: args)
        if let guidance {
            switch self {
            case .sources:
                return try Self.result(["sources": try Self.json(await guidance.sources())])
            case .propose:
                let state = try await guidance.propose(messageID: args.decode("messageID"), fingerprint: args.decode("fingerprint"))
                return try Self.result(["status": state])
            case .approved:
                return try Self.result(try Self.json(await guidance.intent()) as? [String: Any] ?? [:])
            case .create, .outcome: break
            default: throw WorkRefusal.forbidden
            }
        }
        let target: WorkContext = self == .context ? binding : try args.decode("target")
        if self == .get || self == .history {
            guard let snapshot = try await domain.continuitySnapshot(target, directory: directory, access: access) else {
                throw WorkRefusal.missing
            }
            if self == .get {
                let references = snapshot.references.map { ["token": $0.token, "label": $0.label, "unavailable": $0.unavailable] as [String: Any] }
                var body: [String: Any] = ["title": snapshot.title, "text": snapshot.text, "references": references, "truncated": snapshot.truncated]
                body["registeredCandidate"] = snapshot.candidate
                return try Self.result(["target": Self.json(target), "revision": snapshot.revision,
                                        target.phaseID == nil ? "task" : "phase": body])
            }
            let revision: Int = try args.decode("expectedRevision")
            guard revision == snapshot.revision else { throw WorkContinuityError.stale(current: snapshot.revision) }
            let token: String = try args.decode("reference")
            guard let reference = snapshot.references.first(where: { $0.token == token }) else { throw WorkRefusal.forbidden }
            guard let reader = domain as? any WorkContinuityReading else { throw WorkRefusal.historyUnavailable }
            guard let excerpt = try await reader.continuityHistory(reference.anchor, target: target,
                                                                   expectedRevision: revision, access: access) else {
                throw WorkRefusal.historyUnavailable
            }
            return try Self.result(["target": Self.json(target), "revision": revision, "reference": token,
                                    "excerpt": Self.json(excerpt)])
        }
        if self == .context {
            let revision: Int
            if target.phaseID != nil {
                guard let phase = try await domain.phase(target, access: access) else { throw WorkRefusal.missing }
                revision = phase.revision
            } else { revision = try await domain.task(target, access: access)?.revision ?? 0 }
            var source = ["sessionID": segment.sessionID.uuidString, "segmentID": segment.segmentID.uuidString]
            source["childID"] = childID?.uuidString
            return try Self.result(["target": Self.json(target), "revision": revision, "source": source])
        }
        let operationID: UUID = try args.decode("operationID")
        let outcome: WorkOutcome?
        if self == .outcome, let guidance { outcome = try await guidance.outcome(operationID, target: target) }
        else if self == .outcome { outcome = try await domain.outcome(for: operationID, target: target, access: access) }
        else {
            let command = try command(args, segment: segment, childID: childID)
            let request = WorkRequest(command, target: target, expectedRevision: try args.decode("expectedRevision"),
                                      operationID: operationID, reason: try args.decode("reason"))
            if let guidance { outcome = try await guidance.submit(request) }
            else { outcome = await domain.submit(request, access: access) }
        }
        switch outcome {
        case .committed(let receipt):
            if self != .outcome { event(.committed) }
            return try Self.result(["status": "committed", "receipt": try Self.json(receipt)])
        case .rejected(let error): return try Self.refusal(error)
        case .conflict(let revision): return try Self.result(["status": "conflict", "current": revision], error: true)
        case .unknown: return try Self.result(["status": "unknown"], error: true)
        case nil: return try Self.result(["status": "notFound"])
        }
    }

    private func command(_ args: TaskMCPArguments, segment: HistorySegment, childID: UUID?) throws -> WorkCommand {
        let source: WorkAnchor = childID.map { .child(segment, $0) } ?? .segment(segment)
        switch self {
        case .create:
            let purpose: String? = try args.optional("linkPurpose")
            return try .create(args.decode("plan"), phases: args.optional("phases") ?? [],
                               links: purpose.map { [WorkLink(source, purpose: $0)] } ?? [])
        case .start: return .start
        case .pause: return .pause
        case .resume: return .resume
        case .complete: return .complete
        case .link:
            let turn: UUID? = try args.optional("turnID")
            let message: UUID? = try args.optional("messageID")
            let anchor: WorkAnchor
            switch (turn, message) {
            case (let id?, nil): anchor = .turn(.init(segment: segment, childID: childID, turnID: id))
            case (nil, let id?): anchor = .message(.init(segment: segment, childID: childID, messageID: id))
            case (nil, nil): anchor = source
            default: throw WorkRefusal.invalidInput
            }
            return try .link(.init(anchor, purpose: args.decode("purpose")))
        case .report: return try .reportExecution(id: args.decode("executionID"), activity: args.decode("activity"), state: args.decode("state"))
        case .observe:
            return try .observeExecution(id: args.decode("executionID"), activity: args.decode("activity"),
                                         turn: .init(segment: segment, childID: childID, turnID: args.decode("turnID")))
        case .decision: return try .decide(args.decode("decision"))
        case .block: return try .block(id: args.decode("blockerID"), issue: args.decode("issue"))
        case .resolve: return try .resolve(args.decode("blockerID"))
        case .skill, .context, .get, .history, .outcome, .sources, .propose, .approved: throw WorkRefusal.invalidInput
        }
    }

    static func refusal(_ error: WorkRefusal) throws -> [String: Any] {
        try result(["status": "rejected", "reason": String(describing: error)], error: true)
    }

    static func result(_ value: [String: Any], error: Bool = false) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return ["structuredContent": value, "isError": error,
                "content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]]]
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try JSONSerialization.jsonObject(with: encoder.encode(value), options: [.fragmentsAllowed])
    }
}

private struct TaskMCPArguments {
    let values: [String: Any]

    func decode<T: Decodable>(_ key: String) throws -> T {
        guard let value = values[key] else { throw WorkRefusal.invalidInput }
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw WorkRefusal.invalidInput }
    }

    func optional<T: Decodable>(_ key: String) throws -> T? {
        guard values[key] != nil else { return nil }
        return try decode(key)
    }
}

private indirect enum TaskMCPField {
    case text, uuid, revision, choice([String]), object([String: Self], [String: Self]), array(Self)

    var schema: [String: Any] {
        switch self {
        case .text: ["type": "string"]
        case .uuid: ["type": "string", "format": "uuid"]
        case .revision: ["type": "integer", "minimum": 0]
        case .choice(let values): ["type": "string", "enum": values]
        case .array(let element): ["type": "array", "items": element.schema]
        case .object(let required, let optional):
            ["type": "object", "properties": required.merging(optional) { first, _ in first }.mapValues(\.schema),
             "required": required.keys.sorted(), "additionalProperties": false]
        }
    }

    func accepts(_ value: Any) -> Bool {
        switch self {
        case .text: return value is String
        case .uuid: return (value as? String).flatMap(UUID.init(uuidString:)) != nil
        case .revision:
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let integer = value as? Int else { return false }
            return integer >= 0
        case .choice(let values): return (value as? String).map(values.contains) ?? false
        case .array(let element): return (value as? [Any])?.allSatisfy(element.accepts) == true
        case .object(let required, let optional):
            guard let fields = value as? [String: Any], required.keys.allSatisfy({ fields[$0] != nil }) else { return false }
            return fields.allSatisfy { key, item in (required[key] ?? optional[key])?.accepts(item) == true }
        }
    }
}
