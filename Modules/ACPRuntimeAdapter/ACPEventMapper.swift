import ACP
import Foundation
import AgentRuntimeCore
import ProcessSupervision

/// Confined to the connection's event processing loop or tests.
/// Translates ACP v1 `session/update` notifications and turn settlement into domain `AgentEvent`s
/// or read-only `HistoryItem`s during `session/load` replay.
struct ACPEventMapper {
    struct MetadataUpdate: Sendable, Equatable {
        var configOptions: [ACPSessionConfigOption]?
        var usage: ACPUsageSnapshot?
    }

    private struct EmbeddedTerminal {
        let id: String
        var source: ACPClientTerminal?
        var revision: UInt64?
        var preview = (text: "", truncated: false)
        var previewLimit: Int?
        var receivedOutput: RuntimeTool.ReceivedOutput?

        mutating func refresh(limit: Int) -> Bool {
            if let source {
                let output = source.embeddedOutput()
                if output.finished { self.source = nil }
                guard revision != output.revision || previewLimit != limit else { return false }
                revision = output.revision
                previewLimit = limit
                let text = output.text.isEmpty ? "[terminal: \(id)]" : output.text
                receivedOutput = .init(text: text, truncated: output.truncated)
                preview = ACPEventMapper.boundedToolOutput(text, limit: limit, keepsTail: true)
                preview.truncated = preview.truncated || output.truncated
                return true
            }
            guard preview.text.utf8.count > limit else { return false }
            preview = ACPEventMapper.boundedToolOutput(preview.text, limit: limit, keepsTail: true)
            return true
        }
    }

    private struct ToolProjection {
        var tool: RuntimeTool
        var hasRawInput = false
        var reportedKind: String?
        var reportedTitle: String?
        var locations: [ACPToolLocation]?
        var contentEdits: RuntimeTool.EditPreview?
        var titleSummary: String?
        var terminals: [EmbeddedTerminal] = []
        var terminalOutput: (text: String, truncated: Bool)?

        var hasLiveTerminal: Bool { terminals.contains { $0.source != nil } }

        mutating func replaceTerminals(_ content: [ACPToolContent], resolving source: (String) -> ACPClientTerminal?) {
            let previous = Dictionary(uniqueKeysWithValues: terminals.map { (Data($0.id.utf8), $0) })
            var seen = Set<Data>()
            terminals.removeAll()
            for item in content {
                guard case .terminal(let id) = item.value else { continue }
                let key = Data(id.utf8)
                guard seen.insert(key).inserted else { continue }
                if var existing = previous[key] {
                    if existing.source == nil { existing.source = source(id) }
                    terminals.append(existing)
                } else if let terminal = source(id) {
                    terminals.append(.init(id: id, source: terminal))
                }
                if terminals.count == 16 { break }
            }
            terminalOutput = nil
            _ = refreshTerminalOutput(rebuild: true)
        }

        mutating func refreshTerminalOutput(rebuild: Bool = false) -> Bool {
            guard !terminals.isEmpty else { return false }
            let limit = (ACPEventMapper.maximumOutputLength - terminals.count + 1) / terminals.count
            var changed = rebuild
            for index in terminals.indices {
                if terminals[index].refresh(limit: limit) { changed = true }
            }
            guard changed else { return false }
            let text = terminals.map { $0.preview.text }.joined(separator: "\n")
            let truncated = terminals.contains { $0.preview.truncated }
            terminalOutput = (text, truncated)
            // A terminal revision may change the stored output while its bounded preview stays identical.
            return true
        }

        mutating func stopFollowingTerminals() {
            for index in terminals.indices { terminals[index].source = nil }
        }
    }

    static let maximumArgumentsLength = 16_384
    static let maximumOutputLength = 65_536
    static let maximumThoughtLength = 4_000
    static let maximumPlanLength = 4_000

    var replayingHistory = false
    private struct AssistantMessage {
        let id = UUID()
        var text = ""
        var audio: RuntimeAudioContent?
        var resourceCount = 0
    }

    private struct ReplayMessageKey: Hashable {
        let kind: HistoryItemKind
        let id: Data
    }

    private var anonymousAssistant: AssistantMessage?
    private var identifiedAssistants: [Data: AssistantMessage] = [:]
    private var assistantOrder: [Data] = []
    private var thought = ACPThoughtPreview()
    private var tools: [String: ToolProjection] = [:]
    private var embeddedToolIDs: [String] = []
    private var finishedTurnTerminalIDs = Set<String>()
    var latestUsage: ACPUsageSnapshot?
    private var replayedItems: [HistoryItem] = []
    var visibleReplayedItems: [HistoryItem] {
        replayedItems.filter {
            switch $0.kind {
            case .user, .assistant:
                return !$0.text.isEmpty || $0.images?.isEmpty == false || $0.audio != nil || $0.resources?.isEmpty == false
            default: return true
            }
        }
    }
    private var replayedMessagesByID: [ReplayMessageKey: Int] = [:]
    private var replayedMessage: (id: Data?, index: Int)?
    private var replayedToolIndices: [String: Int] = [:]
    private var changedReplayIndices = IndexSet()

    mutating func takeChangedReplayItems() -> [HistoryItem] {
        defer { changedReplayIndices.removeAll() }
        return changedReplayIndices.map { replayedItems[$0] }
    }

    private var replayCounter = 0
    private(set) var legacyPlan: [RuntimePlanEntry]?
    private var identifiedPlans = ACPIdentifiedPlans()
    var plans: [RuntimePlan] { identifiedPlans.plans.compactMap(Self.runtimePlan) }
    private var compactions: [Data: ACPCompaction] = [:]
    private var replayedCompactionIndices: [Data: Int] = [:]
    private var sessionMessages: [Data: ACPSessionMessage] = [:]
    private var replayedSessionMessageIndices: [Data: Int] = [:]

    mutating func beginHistoryReplay() {
        replayingHistory = true
        changedReplayIndices.removeAll()
        replayedItems = []
        legacyPlan = nil
        identifiedPlans = .init()
        replayedMessagesByID = [:]
        compactions = [:]
        sessionMessages = [:]
        replayedSessionMessageIndices = [:]
        replayedCompactionIndices = [:]
        replayedToolIndices = [:]
        replayCounter = 0
        replayedMessage = nil
        anonymousAssistant = nil
        identifiedAssistants.removeAll()
        assistantOrder.removeAll()
        thought = .init()
        tools = [:]
        embeddedToolIDs = []
        finishedTurnTerminalIDs = []
    }

    mutating func finishHistoryReplay() -> [HistoryItem] {
        replayingHistory = false
        let items = visibleReplayedItems
        changedReplayIndices.removeAll()
        replayedItems = []
        replayedMessage = nil
        replayedToolIndices = [:]
        tools = [:]
        embeddedToolIDs = []
        finishedTurnTerminalIDs = []
        return items
    }

    mutating func mapSessionUpdate(
        _ update: Record, ownsTerminal: (String) -> Bool = { _ in false }, knowsSession: (String) -> Bool = { _ in false },
        embeddedTerminal: (String) -> ACPClientTerminal? = { _ in nil }
    ) -> (events: [AgentEvent], metadata: MetadataUpdate) {
        var metadata = MetadataUpdate()
        guard let kind = update["sessionUpdate"] as? String else { return ([], metadata) }

        switch kind {
        case "user_message_chunk", "agent_message_chunk", "agent_thought_chunk":
            guard let chunk = ACPMessageChunk(update) else { return ([], metadata) }
            let link: RuntimeResourceLink?
            if chunk.kind == .agent, case .resourceLink(let uri, let name) = chunk.content.value {
                link = .init(uri: uri, name: name)
            } else {
                link = nil
            }
            let text = link == nil ? ACPJSON.textFromContentBlock(chunk.content) : ""
            if chunk.kind == .thought {
                guard !replayingHistory, let preview = thought.append(chunk, text: text) else { return ([], metadata) }
                return ([.thought(preview)], metadata)
            }
            let isUser = chunk.kind == .user
            // Live prompts already have a local user row with the original attachments.
            guard replayingHistory || !isUser else { return ([], metadata) }
            let messageID = chunk.messageID.map { Data($0.utf8) }
            let image = ACPJSON.imageDataFromContentBlock(chunk.content)
            let isAudio = if case .audio = chunk.content.value { true } else { false }
            if replayingHistory {
                appendReplayedMessage(kind: isUser ? .user : .assistant, messageID: messageID, text: text,
                                      image: image, content: chunk.content, isAudio: isAudio, link: link)
                return ([], metadata)
            }

            var events: [AgentEvent] = []
            if messageID != nil, let completed = completeAnonymousAssistant() {
                events.append(completed)
            }
            guard messageID != nil || !text.isEmpty || image != nil || isAudio || link != nil else { return (events, metadata) }
            let previous: AssistantMessage?
            if let messageID { previous = identifiedAssistants[messageID] } else { previous = anonymousAssistant }
            var message = previous ?? AssistantMessage()
            if previous == nil {
                events.append(.assistantStarted(message.id))
                if let messageID {
                    assistantOrder.append(messageID)
                    events.append(.assistantMessageIdentity(message.id, messageID))
                }
            }
            if !text.isEmpty {
                message.text += text
                events.append(.textDelta(message.id, 0, text))
            }
            if let image { events.append(.assistantImage(message.id, image)) }
            if let link, message.resourceCount < RuntimeResourceLink.maximumPerMessage {
                message.resourceCount += 1
                events.append(.assistantResource(message.id, link))
            }
            if let audio = Self.appendingAudio(chunk.content, to: message.audio), isAudio {
                message.audio = audio
                events.append(.assistantAudio(message.id, audio))
            }
            if let messageID { identifiedAssistants[messageID] = message } else { anonymousAssistant = message }
            return (events, metadata)

        case "tool_call", "tool_call_update":
            let announcement = kind == "tool_call" ? ACPToolCall(update) : nil
            // Older transcripts can contain an announcement without a title.
            let patch = announcement?.fields ?? ACPToolCallUpdate(update)
            guard let patch else { return ([], metadata) }
            var events: [AgentEvent] = []
            if let completed = completeAnonymousAssistant() { events.append(completed) }
            let tool = mergeTool(update: patch, isCreation: kind == "tool_call",
                                 ownsTerminal: ownsTerminal, knowsSession: knowsSession, embeddedTerminal: embeddedTerminal)
            if replayingHistory {
                replayedMessage = nil
                upsertReplayedTool(tool)
                return ([], metadata)
            }
            events.append(.tool(tool))
            return (events, metadata)

        case "plan":
            guard let parsed = ACPPlanEntry.parseList(update["entries"]) else { return ([], metadata) }
            let entries = Self.planEntries(from: parsed)
            legacyPlan = entries
            return (replayingHistory ? [] : [.plan(entries)], metadata)

        case "plan_update", "plan_removed":
            guard let plan = ACPPlanUpdate(update) else { return ([], metadata) }
            identifiedPlans.apply(plan)
            guard !replayingHistory else { return ([], metadata) }
            if let value = Self.runtimePlan(plan) { return ([.identifiedPlan(value)], metadata) }
            return ([.identifiedPlanRemoved(Data(plan.id.utf8))], metadata)

        case "notice":
            guard let notice = ACPNotice(update), !replayingHistory else { return ([], metadata) }
            return ([.liveNotice(.init(severity: notice.severity, title: notice.title, detail: notice.description))], metadata)

        case "session_message", "session_message_chunk":
            guard let update = ACPSessionMessageUpdate(update) else { return ([], metadata) }
            let key = Data(update.id.utf8)
            sessionMessages[key, default: .init()].apply(update)
            guard let message = sessionMessages[key] else { return ([], metadata) }
            let blocks = message.content ?? []
            let value = RuntimeSessionMessage(
                id: "session-message:" + key.base64EncodedString(), sender: message.sender, recipient: message.recipient,
                senderMessageID: message.senderMessageID, recipientMessageID: message.recipientMessageID,
                text: blocks.map { ACPJSON.textFromContentBlock($0.record) }.joined(),
                images: blocks.compactMap { ACPJSON.imageDataFromContentBlock($0.record) },
                audio: ACPJSON.audioContent(of: blocks))
            if replayingHistory {
                if let index = replayedSessionMessageIndices[key] {
                    changedReplayIndices.insert(index)
                    replayedItems[index].sessionMessage = value
                } else {
                    replayedSessionMessageIndices[key] = replayedItems.count
                    changedReplayIndices.insert(replayedItems.count)
                    replayedItems.append(.init(id: value.id, kind: .notice, sessionMessage: value))
                }
                return ([], metadata)
            }
            return ([.sessionMessage(value)], metadata)

        case "compaction_update", "compaction_summary_chunk":
            guard let update = ACPCompactionUpdate(update) else { return ([], metadata) }
            let key = Data(update.id.utf8)
            let isFirst = compactions[key] == nil
            compactions[key, default: .init()].apply(update)
            guard let compaction = compactions[key] else { return ([], metadata) }
            let blocks = compaction.summary ?? []
            let id = "compaction:" + key.base64EncodedString()
            let value = RuntimeCompaction(
                id: id, status: compaction.status,
                summary: blocks.map { ACPJSON.textFromContentBlock($0.record) }.joined(),
                error: compaction.error,
                images: blocks.compactMap { ACPJSON.imageDataFromContentBlock($0.record) },
                audio: ACPJSON.audioContent(of: blocks))
            if replayingHistory {
                if let index = replayedCompactionIndices[key] {
                    changedReplayIndices.insert(index)
                    replayedItems[index].compaction = value
                } else {
                    replayedCompactionIndices[key] = replayedItems.count
                    changedReplayIndices.insert(replayedItems.count)
                    replayedItems.append(.init(id: id, kind: .notice, compaction: value))
                }
                return ([], metadata)
            }
            var events: [AgentEvent] = []
            if isFirst, let completed = completeAnonymousAssistant() { events.append(completed) }
            events.append(.contextCompaction(value))
            return (events, metadata)

        case "usage_update":
            guard let snapshot = ACPUsageSnapshot.parse(update) else { return ([], metadata) }
            latestUsage = snapshot
            metadata.usage = snapshot
            return ([], metadata)

        case "config_option_update":
            metadata.configOptions = ACPSessionConfigOption.parseList(update["configOptions"])
            return ([], metadata)

        default:
            return ([], metadata)
        }
    }

    mutating func interruptRunningTools() -> [AgentEvent] {
        tools.keys.sorted().compactMap { id in
            guard !finishedTurnTerminalIDs.contains(id), var projection = tools[id],
                  projection.tool.state == .running else { return nil }
            projection.tool.state = .interrupted
            tools[id] = projection
            return .tool(projectTool(projection))
        }
    }

    mutating func cancelUnfinishedChildTools() {
        _ = interruptRunningTools()
        for index in replayedItems.indices {
            guard var tool = replayedItems[index].tool, tool.state == .running else { continue }
            tool.state = .interrupted
            changedReplayIndices.insert(index)
            replayedItems[index].tool = tool
        }
    }

    mutating func finishTurn(stopReason: ACPStopReason) -> [AgentEvent] {
        var events = completeAssistants()
        if thought.hasContent { events.append(.thought(nil)) }
        thought = .init()
        if stopReason == .cancelled { events += interruptRunningTools() }
        events += refreshEmbeddedTerminals()
        retainTerminalTools()
        switch stopReason {
        case .endTurn:
            events.append(.settled(aborted: false))
        case .cancelled:
            events.append(.settled(aborted: true))
        case .maxTokens:
            events.append(.notice(String(localized: "模型达到输出长度上限，回复已提前结束。", bundle: #bundle)))
            events.append(.settled(aborted: false))
        case .maxTurnRequests:
            events.append(.notice(String(localized: "本轮工具调用次数达到上限，任务已暂停。", bundle: #bundle)))
            events.append(.settled(aborted: false))
        case .refusal:
            events.append(.failure(.init(.model, String(localized: "模型拒绝了该请求。", bundle: #bundle))))
            events.append(.settled(aborted: false))
        }
        return events
    }

    mutating func finishTurnWithError(_ failure: RuntimeFailure) -> [AgentEvent] {
        var events = completeAssistants()
        if thought.hasContent { events.append(.thought(nil)) }
        thought = .init()
        events += refreshEmbeddedTerminals()
        retainTerminalTools()
        events.append(.failure(failure))
        if !failure.kind.leavesTurnOutcomeUnknown { events.append(.settled(aborted: false)) }
        return events
    }

    mutating func finishBackgroundOutput() -> [AgentEvent] {
        thought = .init()
        return completeAssistants()
    }

    mutating func finishReplayedTurn() {
        replayedMessage = nil
    }

    private mutating func completeAnonymousAssistant() -> AgentEvent? {
        guard let message = anonymousAssistant else { return nil }
        anonymousAssistant = nil
        return .assistantCompleted(message.id, message.text)
    }

    private mutating func completeAssistants() -> [AgentEvent] {
        var events = assistantOrder.compactMap { key -> AgentEvent? in
            guard let message = identifiedAssistants[key] else { return nil }
            return .assistantCompleted(message.id, message.text)
        }
        identifiedAssistants.removeAll()
        assistantOrder.removeAll()
        if let completed = completeAnonymousAssistant() { events.append(completed) }
        return events
    }

    private static func appendingAudio(_ block: ACPContentBlock, to audio: RuntimeAudioContent?) -> RuntimeAudioContent? {
        guard case .audio(let mime, let encoded) = block.value else { return audio }
        var updated = audio ?? .init()
        updated.append(ACPJSON.audioClip(mime: mime, encoded: encoded))
        return updated
    }

    private mutating func appendReplayedMessage(kind: HistoryItemKind, messageID: Data?, text: String, image: Data?,
                                                content: ACPContentBlock, isAudio: Bool, link: RuntimeResourceLink?) {
        func appendMedia(to row: inout HistoryItem) {
            if let image { row.appendImage(image) }
            if isAudio { row.audio = Self.appendingAudio(content, to: row.audio) }
            if let link, (row.resources?.count ?? 0) < RuntimeResourceLink.maximumPerMessage {
                if row.resources == nil { row.resources = [] }
                row.resources?.append(link)
            }
        }
        if let messageID, let index = replayedMessagesByID[.init(kind: kind, id: messageID)] {
            changedReplayIndices.insert(index)
            replayedItems[index].text += text
            appendMedia(to: &replayedItems[index])
            return
        }
        if let message = replayedMessage, message.id == messageID, replayedItems[message.index].kind == kind,
           messageID != nil || message.index == replayedItems.indices.last {
            changedReplayIndices.insert(message.index)
            replayedItems[message.index].text += text
            appendMedia(to: &replayedItems[message.index])
            return
        }
        replayedMessage = nil
        guard messageID != nil || !text.isEmpty || image != nil || isAudio || link != nil else { return }
        replayCounter += 1
        if let messageID { replayedMessagesByID[.init(kind: kind, id: messageID)] = replayedItems.count }
        replayedMessage = (messageID, replayedItems.count)
        var item = HistoryItem(id: "acp-replay-\(replayCounter)", kind: kind, text: text)
        item.sourceMessageID = messageID
        appendMedia(to: &item)
        changedReplayIndices.insert(replayedItems.count)
        replayedItems.append(item)
    }

    private mutating func upsertReplayedTool(_ tool: RuntimeTool) {
        if let index = replayedToolIndices[tool.id], replayedItems.indices.contains(index) {
            changedReplayIndices.insert(index)
            replayedItems[index].tool = tool
        } else {
            replayCounter += 1
            let index = replayedItems.count
            changedReplayIndices.insert(replayedItems.count)
            replayedItems.append(HistoryItem(id: "acp-replay-tool-\(tool.id)", kind: .tool, tool: tool))
            replayedToolIndices[tool.id] = index
        }
    }

    private mutating func mergeTool(
        update: ACPToolCallUpdate, isCreation: Bool, ownsTerminal: (String) -> Bool, knowsSession: (String) -> Bool,
        embeddedTerminal: (String) -> ACPClientTerminal?
    ) -> RuntimeTool {
        let id = Self.toolPresentationID(update.id)
        var projection = tools[id] ?? ToolProjection(tool: RuntimeTool(id: id, name: "tool"))
        if let kind = update.kind { projection.reportedKind = kind }
        if let title = update.title { projection.reportedTitle = title }
        if let locations = update.locations { projection.locations = locations }
        let rawKind = projection.reportedKind
        let title = projection.reportedTitle
        var tool = projection.tool
        if let name = update.name { tool.programName = .init(name) }
        if isCreation || update.kind != nil || (tool.name == "tool" && update.title != nil) {
            tool.name = Self.resolvedToolName(kind: rawKind, title: title)
        }

        if let rawInput = update.rawInput {
            projection.hasRawInput = true
            let arguments = rawInput as? Record
            let inputSummary = (arguments?["toolSummary"] as? String)
                ?? (arguments?["summary"] as? String)
                ?? (arguments?["description"] as? String)
            let trimmed = inputSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
            tool.summary = trimmed == "" ? nil : trimmed
            tool.editArguments = Self.applyArguments(rawInput, on: &tool)
        } else if !projection.hasRawInput, update.title != nil || update.kind != nil || update.locations != nil {
            var fallback: Record = [:]
            if let title, !title.isEmpty { fallback[tool.name == "bash" ? "command" : "title"] = title }
            if tool.name != "bash", let path = projection.locations?.first?.path { fallback["path"] = path }
            tool.editArguments = Self.applyArguments(fallback, on: &tool)
        }
        if let title, update.title != nil || update.kind != nil {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let distinct = !trimmed.isEmpty && trimmed.lowercased() != tool.name.lowercased()
                && trimmed.lowercased() != rawKind?.lowercased()
            projection.titleSummary = distinct ? trimmed : nil
        }

        if let content = update.content {
            tool.sessionReferences = content.compactMap { item in
                guard case .session(let id) = item.value, knowsSession(id) else { return nil }
                return id
            }
            projection.replaceTerminals(content, resolving: embeddedTerminal)
            let extracted = ACPJSON.extractToolContent(content, ownsTerminal: ownsTerminal)
            Self.applyReceivedOutput(extracted.text, to: &tool)
            let media = ACPJSON.extractToolMedia(content)
            tool.outputImages = media.images
            tool.omittedOutputImageCount = media.omittedImages
            tool.outputAudio = media.audio
            projection.contentEdits = extracted.diffs.isEmpty ? nil : RuntimeTool.EditPreview(grouping: extracted.diffs.map {
                (path: $0.path, replacement: .init(oldText: $0.oldText ?? "", newText: $0.newText))
            })
        } else if let rawOutput = update.rawOutput {
            Self.applyReceivedOutput(Self.serializeJSON(rawOutput), to: &tool)
        }

        if let status = update.status {
            switch status {
            case .completed: tool.state = .completed
            case .failed: tool.state = .failed
            case .pending, .inProgress: tool.state = .running
            case .unknown: break
            }
        }

        projection.tool = tool
        tools[id] = projection
        updateTerminalTracking(id, projection: projection)
        return projectTool(projection)
    }

    mutating func refreshEmbeddedTerminals() -> [AgentEvent] {
        var events: [AgentEvent] = []
        for id in embeddedToolIDs {
            guard var projection = tools[id], projection.hasLiveTerminal else { continue }
            let changed = projection.refreshTerminalOutput()
            tools[id] = projection
            if !projection.hasLiveTerminal { updateTerminalTracking(id, projection: projection) }
            guard changed else { continue }
            let tool = projectTool(projection)
            if replayingHistory { upsertReplayedTool(tool) }
            events.append(.tool(tool))
        }
        return events
    }

    private mutating func retainTerminalTools() {
        finishedTurnTerminalIDs = Set(embeddedToolIDs)
        tools = tools.filter { finishedTurnTerminalIDs.contains($0.key) }
        // SessionController interrupts unfinished rows at settlement. A later output-only
        // poll must keep that presentation until the agent sends a new tool status.
        for id in finishedTurnTerminalIDs where tools[id]?.tool.state == .running {
            tools[id]?.tool.state = .interrupted
        }
    }

    private mutating func updateTerminalTracking(_ id: String, projection: ToolProjection) {
        if projection.terminalOutput == nil {
            embeddedToolIDs.removeAll { $0 == id }
            finishedTurnTerminalIDs.remove(id)
            return
        }
        embeddedToolIDs.removeAll { $0 == id }
        embeddedToolIDs.append(id)
        let live = projection.hasLiveTerminal
        let matching = embeddedToolIDs.filter { tools[$0]?.hasLiveTerminal == live }
        guard matching.count > 32, let oldest = matching.first else { return }
        // Keep the polling budget independent of retained completed previews.
        embeddedToolIDs.removeAll { $0 == oldest }
        if finishedTurnTerminalIDs.remove(oldest) != nil {
            tools.removeValue(forKey: oldest)
        } else {
            tools[oldest]?.stopFollowingTerminals()
        }
    }

    private func projectTool(_ projection: ToolProjection) -> RuntimeTool {
        var tool = projection.tool
        if let embedded = projection.terminalOutput {
            let separator = tool.output.isEmpty ? "" : "\n"
            let remaining = Self.maximumOutputLength - separator.utf8.count
            let terminalBudget = min(embedded.text.utf8.count, max(remaining / 2, remaining - tool.output.utf8.count))
            let text = Self.boundedToolOutput(tool.output, limit: remaining - terminalBudget, keepsTail: false)
            let terminal = Self.boundedToolOutput(embedded.text, limit: terminalBudget, keepsTail: true)
            let received = tool.historicalOutput
            let terminals = projection.terminals.compactMap(\.receivedOutput)
            let receivedText = ([received.text] + terminals.map(\.text)).filter { !$0.isEmpty }.joined(separator: "\n")
            let receivedTruncated = received.truncated || terminals.contains(where: \.truncated)
            tool.output = text.text + separator + terminal.text
            if receivedText != tool.output || receivedTruncated || terminals.count != projection.terminals.count {
                tool.receivedOutput = .init(text: receivedText, truncated: receivedTruncated || terminals.count != projection.terminals.count)
            }
            tool.truncated = tool.truncated || embedded.truncated || text.truncated || terminal.truncated
        }
        tool.summary = tool.summary ?? projection.titleSummary
        if let edits = projection.contentEdits {
            tool.name = "edit"
            tool.editArguments = edits.fileCount == 1 ? edits.files.first : nil
            tool.editArgumentsFromContent = tool.editArguments == nil ? nil : true
            tool.editPreview = tool.editArguments == nil ? edits : nil
        }
        return tool
    }

    static func resolvedToolName(kind: String?, title: String?) -> String {
        switch kind {
        case "edit": return "edit"
        case "execute": return "bash"
        case "read": return "read"
        case "search": return "grep"
        default:
            if let title, !title.isEmpty { return title }
            if let kind, !kind.isEmpty { return kind }
            return "tool"
        }
    }

    // Runtime rows use Swift String equality. Encode opaque IDs that could otherwise compare canonically equal.
    private static func toolPresentationID(_ id: String) -> String {
        let prefix = "acp-id:"
        if !id.hasPrefix(prefix), id.utf8.allSatisfy({ $0 < 128 }) { return id }
        return prefix + Data(id.utf8).base64EncodedString()
    }

    static func applyArguments(_ raw: Any, on tool: inout RuntimeTool) -> RuntimeTool.EditArguments? {
        let text = serializeJSON(raw)
        let preview = text.prefix(maximumArgumentsLength)
        tool.arguments = String(preview)
        tool.argumentsTruncated = preview.endIndex < text.endIndex ? true : nil
        tool.writePath = tool.name == "write" ? (raw as? Record)?["path"] as? String : nil
        if tool.name == "edit" {
            return try? RuntimeTool.EditArguments.decodeToolArguments(from: Data(text.utf8))
        }
        return nil
    }

    private static func applyReceivedOutput(_ text: String, to tool: inout RuntimeTool) {
        let preview = clippedOutput(text)
        tool.output = preview.text
        tool.truncated = preview.truncated
        tool.receivedOutput = preview.truncated ? .init(text: text, truncated: false) : nil
    }

    static func clippedOutput(_ text: String) -> (text: String, truncated: Bool) {
        let retained = text.prefix(maximumOutputLength)
        return (String(retained), retained.endIndex < text.endIndex)
    }

    private static func boundedToolOutput(
        _ text: String, limit: Int, keepsTail: Bool
    ) -> (text: String, truncated: Bool) {
        let bytes = text.utf8
        guard bytes.count > limit else { return (text, false) }
        if keepsTail {
            var start = bytes.index(bytes.endIndex, offsetBy: -limit)
            while start != bytes.endIndex, bytes[start] & 0xC0 == 0x80 { bytes.formIndex(after: &start) }
            return (String(decoding: bytes[start...], as: UTF8.self), true)
        }
        var end = bytes.index(bytes.startIndex, offsetBy: limit)
        while bytes[end] & 0xC0 == 0x80 { bytes.formIndex(before: &end) }
        return (String(decoding: bytes[..<end], as: UTF8.self), true)
    }

    // Tool payloads can embed authentication data even though auth protocol events
    // are never history. Strip named credentials before creating either projection.
    private static let credentialFields: Set<String> = [
        "authorization", "proxyauthorization", "password", "passwd", "apikey", "xapikey",
        "token", "accesstoken", "refreshtoken", "idtoken", "clientsecret", "privatekey",
        "cookie", "setcookie", "sessiontoken", "approvaltoken"
    ]

    private static func retainedToolJSON(_ value: Any) -> Any {
        if let fields = value as? Record {
            return fields.reduce(into: Record()) { result, field in
                let name = field.key.lowercased().filter { $0 != "_" && $0 != "-" }
                if !credentialFields.contains(name) { result[field.key] = retainedToolJSON(field.value) }
            }
        }
        if let items = value as? [Any] { return items.map(retainedToolJSON) }
        return value
    }

    static func serializeJSON(_ value: Any) -> String {
        if let string = value as? String { return string }
        guard let data = try? JSONSerialization.data(withJSONObject: retainedToolJSON(value),
                                                     options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]) else {
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func runtimePlan(_ plan: ACPPlanUpdate) -> RuntimePlan? {
        switch plan {
        case .items(let id, let entries): .init(protocolID: id, content: .items(planEntries(from: entries)))
        case .markdown(let id, let text, let path):
            .init(protocolID: id, content: .markdown(text, path: path.flatMap {
                ACPSessionSetupOptions.isAbsolutePath($0) ? $0 : nil
            }))
        case .removed: nil
        }
    }

    static func planEntries(from entries: [ACPPlanEntry]) -> [RuntimePlanEntry] {
        var remainingBudget = maximumPlanLength
        var mapped: [RuntimePlanEntry] = []
        for (index, entry) in entries.enumerated() where remainingBudget > 0 {
            let clipped = String(entry.content.prefix(remainingBudget))
            remainingBudget -= max(1, clipped.count)
            let status: RuntimePlanEntry.Status = switch entry.status {
            case "completed": .completed
            case "in_progress": .inProgress
            default: .pending
            }
            mapped.append(RuntimePlanEntry(
                id: "\(index):\(clipped)",
                content: clipped,
                priority: entry.priority,
                status: status
            ))
        }
        return mapped
    }

    static func runtimeUsage(sessionID: String, snapshot: ACPUsageSnapshot?, promptUsage: ACPPromptUsage?) -> RuntimeUsage {
        let tokens = TokenUsage(
            input: promptUsage?.inputTokens,
            output: promptUsage?.outputTokens,
            cacheRead: promptUsage?.cachedReadTokens,
            cacheWrite: promptUsage?.cachedWriteTokens,
            total: promptUsage?.totalTokens
        )
        let context = snapshot.map { snapshot in
            let percent = snapshot.size > 0 ? (Double(snapshot.used) / Double(snapshot.size)) * 100.0 : nil
            return ContextUsage(tokens: snapshot.used, window: snapshot.size, percent: percent)
        }
        let estimatedCostUSD: Double?
        if let cost = snapshot?.cost, cost.currency.uppercased() == "USD" {
            estimatedCostUSD = cost.amount
        } else {
            estimatedCostUSD = nil
        }
        let note: String? = estimatedCostUSD != nil
            ? String(localized: "费用为 Agent 上报的估算值，缺失数据未计作零。", bundle: #bundle)
            : nil
        return RuntimeUsage(
            sessionID: sessionID,
            tokens: tokens,
            estimatedCostUSD: estimatedCostUSD,
            context: context,
            note: note
        )
    }

    static func failure(from rpcError: JSONRPCError) -> RuntimeFailure {
        if rpcError.code == ACPProtocol.ErrorCode.authRequired {
            return RuntimeFailure(.authentication, String(localized: "ACP Agent 认证失败，请先完成登录后重试。", bundle: #bundle), rawDetail: rpcError.message)
        }
        if rpcError.code == ACPProtocol.ErrorCode.parseError || rpcError.code == ACPProtocol.ErrorCode.invalidRequest {
            return RuntimeFailure(.protocolError, String(localized: "ACP 协议格式异常，执行状态待核实。", bundle: #bundle), rawDetail: rpcError.message)
        }
        return failure(rpcError.message)
    }

    static func failure(_ error: String) -> RuntimeFailure {
        let lower = error.lowercased()
        if lower.contains("quota reached") || lower.contains("individual quota")
            || lower.contains("insufficient_quota") || lower.contains("usage limit") {
            return .init(.model, String(localized: "当前模型额度已耗尽，请查看额度或切换其他模型。", bundle: #bundle), rawDetail: error)
        }
        if lower.contains("429") || lower.contains("rate limit") {
            return .init(.model, String(localized: "模型服务限流，请稍后手动重试。", bundle: #bundle), rawDetail: error)
        }
        if lower.contains("deadline") || lower.contains("timeout") || lower.contains("timed out") {
            return .init(.outcomeUnknown, String(localized: "请求超时，执行结果尚未确认；不会自动重发。", bundle: #bundle), rawDetail: error)
        }
        if lower.contains("protocol") || lower.contains("malformed") {
            return .init(.protocolError, String(localized: "ACP 运行时协议异常，执行状态待核实。", bundle: #bundle), rawDetail: error)
        }
        if lower.contains("supervis") || lower.contains("cleanup") {
            return .init(.supervision, String(localized: "进程清理尚未确认，已阻止继续执行。", bundle: #bundle), rawDetail: error)
        }
        return .init(.connection, String(localized: "ACP 运行时请求失败。请结束受管进程并检查 Agent 配置后手动重连。", bundle: #bundle), rawDetail: error)
    }
}

enum ACPChildDirectory<Value> {
    case unconfirmed, inherit, confirmed(Value)

    mutating func apply<Wire: Sendable>(_ patch: ACPPatch<Wire>, transform: (Wire) -> Value) {
        switch patch {
        case .unchanged: break
        case .clear: self = .inherit
        case .replace(let value): self = .confirmed(transform(value))
        }
    }
}

/// Child transcripts use their own projection and never enter the parent's turn state machine.
final class ACPSubagentEndpoint: @unchecked Sendable {
    let services: ACPClientServices
    let broker: ACPInteractionBroker
    private(set) var cwd: ACPChildDirectory<ACPProjectFiles>
    private(set) var additionalDirectories: ACPChildDirectory<[ACPProjectFiles]>
    private(set) var directoryScope: ACPDirectoryScope?
    private let id: String
    private var mapper = ACPEventMapper()
    private var metadata = ACPSessionMetadata()
    private var recordedDirectory: String?
    private var lastUpdateHistorical = false
    // session/load may receive post-response live updates before it publishes its verified children.
    private var precedingReplayChanges: [HistoryItem] = []
    private var conversationTitle: String?
    private var thought = ACPThoughtPreview()
    private var usage: RuntimeUsage?
    private var reportedCost: RuntimeReportedCost?

    init(id: String, instanceID: UUID, client: ACPClient, configuration: ACPConfiguration,
         permissions: RuntimeACPClientPermissions, sink: RuntimeEventChannel, restoring: Bool,
         elicitationCompletions: ACPElicitationCompletions) {
        let services = ACPClientServices(client: client, configuration: configuration,
                                         advertisedPermissions: permissions, isSubagent: true)
        cwd = restoring ? .unconfirmed : .inherit
        additionalDirectories = restoring ? .unconfirmed : .inherit
        self.id = id
        self.services = services
        broker = ACPInteractionBroker(instanceID: instanceID, subagentID: id, completions: elicitationCompletions,
                                      emit: { event in sink.send(.init(instanceID: instanceID, event: event)) })
        mapper.beginHistoryReplay()
    }

    func updateDirectories(_ update: ACPSubagentUpdate, historical: Bool) {
        recordedDirectory = update.cwd.applying(to: recordedDirectory)
        guard !historical else { return }
        func root(_ path: String) -> ACPProjectFiles {
            ACPProjectFiles(workspace: URL(fileURLWithPath: path, isDirectory: true))
        }
        if case .replace(let path) = update.cwd, !ACPSessionSetupOptions.isAbsolutePath(path) {
            cwd = .unconfirmed
        } else {
            cwd.apply(update.cwd, transform: root)
        }
        if case .replace(let paths) = update.additionalDirectories,
           !paths.allSatisfy(ACPSessionSetupOptions.isAbsolutePath) {
            additionalDirectories = .unconfirmed
        } else {
            additionalDirectories.apply(update.additionalDirectories) { $0.map(root) }
        }
    }

    func applyDirectoryScope(_ scope: ACPDirectoryScope?) {
        guard scope != directoryScope else { return }
        directoryScope = scope
        services.setSubagentScope(scope)
        broker.cancelPendingPermissions()
    }

    func update(_ update: Record, historical: Bool, sessionInfo: ACPSessionInfoUpdate?,
                knowsSession: (String) -> Bool) {
        if lastUpdateHistorical && !historical {
            precedingReplayChanges.append(contentsOf: mapper.takeChangedReplayItems())
            mapper.finishReplayedTurn()
        }
        lastUpdateHistorical = historical
        let result = mapper.mapSessionUpdate(update, knowsSession: knowsSession, embeddedTerminal: services.embeddedTerminal)
        if !historical, let options = result.metadata.configOptions { metadata.configOptions = options }
        if let snapshot = result.metadata.usage {
            usage = ACPEventMapper.runtimeUsage(sessionID: id, snapshot: snapshot, promptUsage: nil)
            reportedCost = snapshot.cost.map { .init(amount: $0.amount, currency: $0.currency) }
        }
        if let sessionInfo { conversationTitle = sessionInfo.title.applying(to: conversationTitle) }
        if !historical, let chunk = ACPMessageChunk(update) {
            if chunk.kind == .thought {
                _ = thought.append(chunk, text: ACPJSON.textFromContentBlock(chunk.content))
            } else if chunk.kind == .agent {
                thought.hide()
            }
        }
    }

    func refreshEmbeddedTerminals() -> Bool {
        !mapper.refreshEmbeddedTerminals().isEmpty
    }

    func finishThought() {
        thought = .init()
        mapper.finishReplayedTurn()
    }

    func confirmCancellationFromAgent() {
        broker.cancelAll()
        mapper.cancelUnfinishedChildTools()
    }

    func snapshot(_ child: ACPSubagent, workingDirectory: String?) -> RuntimeSubagent {
        let state = child.state?.record
        let selectOptions: [RuntimeSubagentSelection] = (metadata.configOptions ?? []).compactMap {
            guard case .select(let option) = $0 else { return nil }
            let label = option.options.first { ACPJSON.sameID($0.value, option.currentValue) }?.name ?? option.currentValue
            return .init(id: option.id, name: option.name, value: label)
        }
        defer { precedingReplayChanges.removeAll(keepingCapacity: false) }
        return RuntimeSubagent(
            sessionID: child.id, parentID: child.parentID, title: child.title ?? conversationTitle,
            detail: child.description, state: state?["state"] as? String, stopReason: state?["stopReason"] as? String,
            error: (state?["error"] as? Record)?["message"] as? String, canCancel: child.canCancel,
            history: mapper.visibleReplayedItems, legacyPlan: mapper.legacyPlan ?? [], plans: mapper.plans,
            booleanOptions: metadata.booleanOptions, selectOptions: selectOptions, usage: usage,
            workingDirectory: recordedDirectory ?? workingDirectory, reportedCost: reportedCost,
            thought: thought.current, historyChanges: mapper.takeChangedReplayItems(), historyIsReplay: lastUpdateHistorical,
            precedingReplayChanges: precedingReplayChanges)
    }
}


/// Keeps the existing single thought preview while respecting interleaved explicit IDs.
private struct ACPThoughtPreview {
    private var identified: [Data: String] = [:]
    private var order: [Data] = []
    private(set) var current: String?
    private var previousWasAnonymous = false

    var hasContent: Bool { current != nil }

    mutating func hide() {
        current = nil
        previousWasAnonymous = false
    }

    mutating func append(_ chunk: ACPMessageChunk, text: String) -> String? {
        guard !text.isEmpty else { return nil }
        let id = chunk.messageID.map { Data($0.utf8) }
        var preview: String
        if let id {
            if let existing = identified[id] {
                preview = existing
            } else {
                if order.count == 64 { identified.removeValue(forKey: order.removeFirst()) }
                order.append(id)
                preview = ""
            }
        } else {
            preview = previousWasAnonymous ? current ?? "" : ""
        }
        let remaining = max(0, ACPEventMapper.maximumThoughtLength - preview.count)
        preview += String(text.prefix(remaining))
        if let id { identified[id] = preview }
        current = preview
        previousWasAnonymous = id == nil
        return preview
    }
}
