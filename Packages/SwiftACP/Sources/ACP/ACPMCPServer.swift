import Foundation

/// An MCP server to connect to during ACP session setup.
public enum ACPMCPServer: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let name: String
        public let value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }

        fileprivate var record: JSONRecord { ["name": name, "value": value] }
    }

    case stdio(name: String, command: String, args: [String] = [], env: [Entry] = [])
    case http(name: String, url: String, headers: [Entry] = [])
    case sse(name: String, url: String, headers: [Entry] = [])

    var record: JSONRecord {
        switch self {
        case .stdio(let name, let command, let args, let env):
            ["name": name, "command": command, "args": args, "env": env.map(\.record)]
        case .http(let name, let url, let headers):
            ["type": "http", "name": name, "url": url, "headers": headers.map(\.record)]
        case .sse(let name, let url, let headers):
            ["type": "sse", "name": name, "url": url, "headers": headers.map(\.record)]
        }
    }

    static func validate(_ raw: Any?, capabilities: ACPMCPCapabilities) throws {
        guard let descriptors = raw as? [Any] else { throw ACPClientError.invalidParameters("mcpServers") }
        for (index, descriptor) in descriptors.enumerated() {
            let field = "mcpServers[\(index)]"
            guard let record = descriptor as? JSONRecord else { throw ACPClientError.invalidParameters(field) }
            guard record["name"] is String else { throw ACPClientError.invalidParameters(field + ".name") }
            if record["type"] == nil {
                guard let command = record["command"] as? String, ACPSessionSetupOptions.isAbsoluteWirePath(command)
                else { throw ACPClientError.invalidParameters(field + ".command") }
                guard record["args"] is [String] else { throw ACPClientError.invalidParameters(field + ".args") }
                try validateEntries(record["env"], field: field + ".env")
                continue
            }
            guard let type = record["type"] as? String, type == "http" || type == "sse" else {
                throw ACPClientError.invalidParameters(field + ".type")
            }
            let supported = type == "http" ? capabilities.http : capabilities.sse
            guard supported else { throw ACPClientError.capabilityUnavailable("mcpCapabilities." + type) }
            guard let url = record["url"] as? String,
                let components = parseWireURL(url),
                let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
                let host = components.host, !host.isEmpty
            else { throw ACPClientError.invalidParameters(field + ".url") }
            try validateEntries(record["headers"], field: field + ".headers")
        }
    }

    private static func parseWireURL(_ value: String) -> URLComponents? {
        if #available(macOS 14, *) {
            return URLComponents(string: value, encodingInvalidCharacters: false)
        }
        // The descriptor is forwarded verbatim, so only accept a lossless parse.
        guard let components = URLComponents(string: value),
            components.string?.utf8.elementsEqual(value.utf8) == true
        else { return nil }
        return components
    }

    private static func validateEntries(_ raw: Any?, field: String) throws {
        guard let entries = raw as? [JSONRecord],
            entries.allSatisfy({ $0["name"] is String && $0["value"] is String })
        else { throw ACPClientError.invalidParameters(field) }
    }
}
