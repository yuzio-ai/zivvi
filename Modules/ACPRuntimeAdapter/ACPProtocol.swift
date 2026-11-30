import Foundation
import AgentRuntimeCore
import ProcessSupervision
import ACP

extension ACPSessionMetadata {
    func availableRuntimeModels(defaultProvider: String) -> [RuntimeModel] {
        availableModelsList().map {
            RuntimeModel(provider: defaultProvider, modelID: $0.modelID, name: $0.name)
        }
    }

    func currentThinkingLevel() -> String {
        if let option = configOption(category: "thought_level"), !option.currentValue.isEmpty {
            return option.currentValue
        }
        return "—"
    }
}

enum ACPJSON {
    static let maximumImageBytes = RuntimeACPInlineImage.maximumBytes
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

    static func extractToolContent(_ raw: Any?) -> (text: String, diffs: [ACPDiffBlock], imageData: Data?) {
        guard let items = raw as? [Record] else { return ("", [], nil) }
        var texts: [String] = []
        var diffs: [ACPDiffBlock] = []
        var imageData: Data?
        for item in items {
            switch item["type"] as? String {
            case "content":
                if let inner = item["content"] as? Record {
                    let blockText = textFromContentBlock(inner)
                    if !blockText.isEmpty { texts.append(blockText) }
                    if imageData == nil { imageData = imageDataFromContentBlock(inner) }
                }
            case "diff":
                if let path = item["path"] as? String, !path.isEmpty,
                   let newText = item["newText"] as? String {
                    let oldText = item["oldText"] as? String
                    diffs.append(ACPDiffBlock(path: path, oldText: oldText, newText: newText))
                }
            case "terminal":
                if let terminalID = item["terminalId"] as? String {
                    texts.append("[terminal: \(terminalID)]")
                }
            case "text":
                if let text = item["text"] as? String, !text.isEmpty {
                    texts.append(text)
                }
            default:
                break
            }
        }
        return (texts.joined(separator: "\n"), diffs, imageData)
    }
}
