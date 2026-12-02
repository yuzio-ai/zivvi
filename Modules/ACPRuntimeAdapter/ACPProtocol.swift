import Foundation
import AgentRuntimeCore
import ProcessSupervision
import ACP

struct ACPSessionMetadata: Sendable {
    var configOptions: [ACPSessionConfigOption]?
    var legacyModeID: String?
    var legacyModes: [ACPSessionMode] = []

    static func parse(_ record: JSONRecord) -> Self {
        let legacy = ACPSessionModeState.parseSetupResult(record)
        return .init(configOptions: ACPSessionConfigOption.parseList(record["configOptions"]),
                     legacyModeID: legacy?.currentModeID, legacyModes: legacy?.availableModes ?? [])
    }

    func configOption(category: String) -> ACPConfigOption? {
        for case .select(let option) in configOptions ?? [] where option.category == category { return option }
        return nil
    }

    var booleanOptions: [RuntimeBooleanOption] {
        (configOptions ?? []).compactMap {
            guard case .boolean(let option) = $0 else { return nil }
            return .init(id: option.id, name: option.name, description: option.description, value: option.currentValue)
        }
    }

    private var dedicatedSelectIDs: Set<Data> {
        let model = configOption(category: "model")
        let mode = configOption(category: "mode")
        let thinking = configOption(category: "thought_level")
        let canChooseThinking = model?.options.contains { ACPJSON.sameID($0.value, model?.currentValue) } == true
        return Set([model, mode, canChooseThinking ? thinking : nil].compactMap { option in
            guard let option, !option.options.isEmpty else { return nil }
            return Data(option.id.utf8)
        })
    }

    func additionalSelectOption(id: String) -> ACPConfigOption? {
        guard !dedicatedSelectIDs.contains(Data(id.utf8)) else { return nil }
        for case .select(let option) in configOptions ?? [] where ACPJSON.sameID(option.id, id) { return option }
        return nil
    }

    var additionalConfigurationOptions: [RuntimeSessionConfigurationOption] {
        let dedicated = dedicatedSelectIDs
        func choice(_ option: ACPConfigSelectOption) -> RuntimeSelectOption.Choice {
            .init(value: option.value, name: option.name, description: option.description)
        }
        return (configOptions ?? []).compactMap {
            switch $0 {
            case .boolean(let option):
                return .boolean(.init(id: option.id, name: option.name, description: option.description, value: option.currentValue))
            case .select(let option):
                guard !dedicated.contains(Data(option.id.utf8)) else { return nil }
                return .select(.init(
                    id: option.id, name: option.name, description: option.description, category: option.category,
                    value: option.currentValue, choices: option.options.map(choice),
                    groups: option.optionGroups?.map { .init(id: $0.id, name: $0.name, choices: $0.options.map(choice)) }
                ))
            }
        }
    }

    func availableRuntimeModels(defaultProvider: String) -> [RuntimeModel] {
        (configOption(category: "model")?.options ?? []).map {
            RuntimeModel(provider: defaultProvider, modelID: $0.value, name: $0.name)
        }
    }

    func availableThinkingLevels() -> [String] {
        (configOption(category: "thought_level")?.options ?? []).map(\.value)
    }

    func currentModelID() -> String? {
        currentValue(category: "model")
    }

    func currentModelDisplayName(fallback: String) -> String {
        guard let option = configOption(category: "model") else { return fallback }
        return option.options.first { $0.value.utf8.elementsEqual(option.currentValue.utf8) }?.name ?? option.currentValue
    }

    func currentThinkingLevel() -> String? {
        currentValue(category: "thought_level")
    }

    func currentModeID() -> String? {
        configOptions == nil ? legacyModeID : currentValue(category: "mode")
    }

    func availableModesList() -> [RuntimeModeOption] {
        if configOptions == nil {
            return legacyModes.map { RuntimeModeOption(id: $0.id, name: $0.name, description: $0.description) }
        }
        return (configOption(category: "mode")?.options ?? []).map {
            RuntimeModeOption(id: $0.value, name: $0.name, description: $0.description)
        }
    }

    private func currentValue(category: String) -> String? {
        configOption(category: category)?.currentValue
    }
}

enum ACPJSON {
    static let maximumImageBytes = RuntimeACPInlineImage.maximumBytes

    static func sessionActivityDate(_ raw: String) -> Date? {
        guard raw.utf8.count <= 64 else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    static func sessionInfoUpdate(_ update: ACPSessionInfoUpdate) -> RuntimeSessionInfoUpdate {
        let title: RuntimeSessionInfoField<String> = switch update.title {
        case .unchanged: .unchanged
        case .clear: .changed(nil)
        case .replace(let raw):
            .changed(sessionTitle(raw))
        }
        let updatedAt: RuntimeSessionInfoField<Date> = switch update.updatedAt {
        case .unchanged: .unchanged
        case .clear: .changed(nil)
        case .replace(let raw):
            sessionActivityDate(raw).map { .changed($0) } ?? .unchanged
        }
        return .init(sessionID: update.sessionID, title: title, updatedAt: updatedAt)
    }

    static func sessionTitle(_ raw: String) -> String? {
        let title = String(raw.unicodeScalars.prefix(256))
            .split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    static func sameID(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }

    static func textFromContentBlock(_ raw: Any?) -> String {
        guard let block = raw as? Record else { return "" }
        switch block["type"] as? String {
        case "text":
            return block["text"] as? String ?? ""
        case "resource_link":
            let name = block["name"] as? String ?? block["uri"] as? String ?? ""
            return name.isEmpty ? "" : "[resource: \(name)]"
        case "resource":
            if let resource = block["resource"] as? Record {
                if let text = resource["text"] as? String { return text }
                if let uri = resource["uri"] as? String { return "[resource: \(uri)]" }
            }
            return ""
        default:
            return block["text"] as? String ?? ""
        }
    }

    static func imageDataFromContentBlock(_ raw: Any?) -> Data? {
        guard let block = raw as? Record, block["type"] as? String == "image",
              let mime = block["mimeType"] as? String, mime.hasPrefix("image/"),
              let encoded = block["data"] as? String, encoded.utf8.count <= (maximumImageBytes + 2) / 3 * 4,
              let data = Data(base64Encoded: encoded), !data.isEmpty, data.count <= maximumImageBytes else { return nil }
        return data
    }

    static func textFromContentBlock(_ block: ACPContentBlock) -> String {
        switch block.value {
        case .text(let text), .resource(.text(_, _, let text)): text
        case .resourceLink(_, let name): "[resource: \(name)]"
        case .resource(.blob(let uri, _, _)): "[resource: \(uri)]"
        default: ""
        }
    }

    static func imageDataFromContentBlock(_ block: ACPContentBlock) -> Data? {
        guard case .image(let mime, let encoded, _) = block.value, mime.hasPrefix("image/"),
              encoded.utf8.count <= (maximumImageBytes + 2) / 3 * 4,
              let data = Data(base64Encoded: encoded), !data.isEmpty, data.count <= maximumImageBytes else { return nil }
        return data
    }

    static func extractToolContent(
        _ items: [ACPToolContent], ownsTerminal: (String) -> Bool
    ) -> (text: String, diffs: [ACPDiffBlock]) {
        var texts: [String] = []
        var diffs: [ACPDiffBlock] = []
        for item in items {
            switch item.value {
            case .content(let content):
                let text = textFromContentBlock(content)
                if !text.isEmpty { texts.append(text) }
            case .diff(let diff):
                diffs.append(diff)
            case .terminal(let id) where ownsTerminal(id):
                texts.append("[terminal: \(id)]")
            case .unknown("text"):
                if let text = item.wire.record["text"] as? String, !text.isEmpty { texts.append(text) }
            default:
                break
            }
        }
        return (texts.joined(separator: "\n"), diffs)
    }

    static func audioClip(mime: String, encoded: String) -> RuntimeAudioClip? {
        let limit = RuntimeAudioContent.maximumBytes
        guard !mime.isEmpty, mime.utf8.count <= 256, encoded.utf8.count <= (limit + 2) / 3 * 4,
              let data = Data(base64Encoded: encoded), !data.isEmpty, data.count <= limit else { return nil }
        return .init(mimeType: mime, data: data)
    }

    static func audioContent(of blocks: [ACPWireObject]) -> RuntimeAudioContent? {
        var audio: RuntimeAudioContent?
        for block in blocks {
            let record = block.record
            guard record["type"] as? String == "audio",
                  let mime = record["mimeType"] as? String, let encoded = record["data"] as? String else { continue }
            if audio == nil { audio = .init() }
            audio?.append(audioClip(mime: mime, encoded: encoded))
        }
        return audio
    }

    static func extractToolMedia(
        _ items: [ACPToolContent]
    ) -> (images: [Data], omittedImages: Int?, audio: RuntimeAudioContent?) {
        var images: [Data] = []
        var imageBytes = 0
        var omittedImages = 0
        var audio: RuntimeAudioContent?
        for item in items {
            guard case .content(let content) = item.value else { continue }
            switch content.value {
            case .image:
                if images.count < 8, let image = imageDataFromContentBlock(content),
                   image.count <= 2 * maximumImageBytes - imageBytes {
                    images.append(image)
                    imageBytes += image.count
                } else {
                    omittedImages += 1
                }
            case .audio(let mime, let encoded):
                if audio == nil { audio = .init() }
                audio?.append(audioClip(mime: mime, encoded: encoded))
            default:
                break
            }
        }
        return (images, omittedImages == 0 ? nil : omittedImages, audio)
    }
}
