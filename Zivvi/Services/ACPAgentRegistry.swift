import Foundation
import AgentRuntimeCore
import ACPRuntimeAdapter

struct ACPAgentRegistry: Sendable {
    static let endpoint = URL(string: "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json")!
    let agents: [ACPRegistryAgent]

    private struct Manifest: Decodable {
        let agents: [ACPRegistryAgent]
    }

    static func load(using fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
        try await URLSession.shared.data(for: $0)
    }) async throws -> Self {
        let (data, response) = try await fetch(URLRequest(url: endpoint, timeoutInterval: 10))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try Self(data: data)
    }

    init(data: Data) throws {
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        var ids = Set<String>()
        agents = manifest.agents.filter { ids.insert($0.id).inserted }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    func matching(_ query: String) -> [ACPRegistryAgent] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return agents }
        return agents.filter { $0.name.localizedStandardContains(query) || $0.id.localizedStandardContains(query) }
    }
}

struct ACPRegistryAgent: Decodable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String
    private let website: String?
    private let repository: String?

    var documentationURL: URL? {
        for value in [website, repository].compactMap({ $0 }) {
            guard let components = URLComponents(string: value),
                  ["https", "http"].contains(components.scheme?.lowercased() ?? ""),
                  let host = components.host, !host.isEmpty,
                  components.user == nil, components.password == nil else { continue }
            return components.url
        }
        return nil
    }

    func isUnsupported(target: String = Self.macOSTarget) -> Bool {
        !isAntigravity && distribution.binary?.isEmpty == false && distribution.binary?[target] == nil
            && distribution.npx == nil && distribution.uvx == nil
    }
    private let distribution: Distribution

    var isAntigravity: Bool { id == "antigravity-acp" }

    private struct Distribution: Decodable, Sendable {
        struct Binary: Decodable, Sendable {
            let cmd: String
            let args: [String]?
        }

        struct Package: Decodable, Sendable {
            let package: String
            let args: [String]?

            var name: String {
                let start = package.hasPrefix("@") ? package.index(after: package.startIndex) : package.startIndex
                let end = package[start...].firstIndex { $0 == "@" || $0 == "=" } ?? package.endIndex
                return String(package[..<end])
            }
        }

        let binary: [String: Binary]?
        let npx: Package?
        let uvx: Package?
    }

    struct LaunchDefaults: Equatable, Sendable {
        let executable: String
        let arguments: [String]
    }

    static let macOSTarget: String = {
        #if arch(arm64)
        "darwin-aarch64"
        #else
        "darwin-x86_64"
        #endif
    }()

    func launchDefaults(
        target: String = Self.macOSTarget,
        lookup: ACPExecutableLookup = ACPExecutableLookup(),
        toolDirectories: [String] = []
    ) -> LaunchDefaults {
        let candidates = directCommands(target: target)
        if let installed = installedConfigurations(target: target, lookup: lookup, toolDirectories: toolDirectories).first {
            return installed
        }
        if id != "kimi", id != "kimi-code", let fallback = candidates.first { return fallback }
        let arguments = candidates.first?.arguments ?? distribution.npx?.args ?? distribution.uvx?.args
            ?? distribution.binary?[target]?.args ?? []
        return LaunchDefaults(executable: "", arguments: arguments)
    }

    func installedConfigurations(
        target: String = Self.macOSTarget,
        lookup: ACPExecutableLookup = ACPExecutableLookup(),
        toolDirectories: [String] = []
    ) -> [LaunchDefaults] {
        var seen = Set<String>()
        return directCommands(target: target).flatMap { candidate in
            lookup.installedPaths(candidate.executable, toolDirectories: toolDirectories, matching: {
                acceptsExecutable($0, for: candidate.executable)
            }).compactMap { url in
                let identity = url.resolvingSymlinksInPath().path
                guard seen.insert(identity).inserted else { return nil }
                return LaunchDefaults(executable: url.path, arguments: candidate.arguments)
            }
        }
    }

    private func directCommands(target: String) -> [LaunchDefaults] {
        if isAntigravity { return [LaunchDefaults(executable: "agy", arguments: ["acp"])] }

        let binary = distribution.binary?[target]
        let binaryCommand = binary.map { ($0.cmd as NSString).lastPathComponent }
        let packages = [distribution.npx, distribution.uvx].compactMap { $0 }
        var binaryCommands = [binaryCommand].compactMap { $0 }
        if id == "poolside", binary != nil { binaryCommands.insert("pool", at: 0) }
        return binaryCommands.filter(Self.isDirectCommand).map {
            LaunchDefaults(executable: $0, arguments: binary?.args ?? [])
        } + packages.flatMap { package in
            (Self.packageExecutables[package.name] ?? []).map {
                LaunchDefaults(executable: $0, arguments: package.args ?? [])
            }
        }
    }

    private func acceptsExecutable(_ file: URL, for command: String) -> Bool {
        guard !ACPExecutableLookup.isRegistryLauncher(file.resolvingSymlinksInPath().path) else { return false }
        guard command == "kimi" else { return true }
        switch id {
        case "kimi", "kimi-code":
            let isKimiCode = ACPExecutableLookup.npmPackageName(owning: file) == "@moonshot-ai/kimi-code"
            return id == "kimi-code" ? isKimiCode : !isKimiCode
        default:
            return true
        }
    }

    private static func isDirectCommand(_ command: String) -> Bool {
        !command.isEmpty && ![".", "..", "/"].contains(command) && !ACPExecutableLookup.isRegistryLauncher(command)
    }

    // Registry package specs name distributions, not their console scripts.
    // npm entries below come from the published package `bin` manifests.
    private static let packageExecutables: [String: [String]] = [
        "@agentclientprotocol/claude-agent-acp": ["claude-agent-acp"],
        "@agentclientprotocol/codex-acp": ["codex-acp"],
        "@augmentcode/auggie": ["auggie"],
        "@compass-ai/nova": ["nova", "compass"],
        "@github/copilot": ["copilot"],
        "@google/gemini-cli": ["gemini"],
        "@ibm/bob": ["bob"],
        "@kilocode/cli": ["kilo", "kilocode"],
        "@minimax-ai/code-acp": ["code-acp"],
        "@moonshot-ai/kimi-code": ["kimi"],
        "@qoder-ai/qodercli": ["qodercli"],
        "@qwen-code/qwen-code": ["qwen"],
        "@smbcloud/sigit": ["sigit"],
        "@tencent-ai/codebuddy-code": ["codebuddy-code", "codebuddy", "cbc"],
        "@xai-official/grok": ["grok"],
        "agoragentic-mcp": ["agoragentic-mcp"],
        "cline": ["cline"],
        "deepagents-acp": ["deepagents-acp"],
        "dimcode": ["dimcode", "dim"],
        "dirac-cli": ["dirac"],
        "droid": ["droid"],
        "fast-agent-acp": ["fast-agent-acp"],
        "glm-acp-agent": ["glm-acp-agent"],
        "minion-code": ["mcode"],
        "pi-acp": ["pi-acp"],
    ]
}

struct ACPExecutableLookup: Sendable {
    var environment = ProcessInfo.processInfo.environment
    var homeDirectory = FileManager.default.homeDirectoryForCurrentUser

    static func isRegistryLauncher(_ input: String) -> Bool {
        let name = (input as NSString).lastPathComponent.lowercased()
        let launchers: Set<String> = [
            "npx", "npm", "pnpm", "yarn", "uvx", "uv", "bunx", "deno", "bun", "env",
            "sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "ssh", "mosh",
            "node", "nodejs", "python", "ruby", "perl", "php", "java", "swift",
            "osascript", "open", "xcrun", "make", "busybox", "xargs", "exec", "nohup", "timeout"
        ]
        if launchers.contains(name) { return true }
        return ["python", "ruby", "perl", "php", "node"].contains { interpreter in
            name.hasPrefix(interpreter) && name.dropFirst(interpreter.count).first?.isNumber == true
        }
    }

    func matchesLaunch(_ proposed: RuntimeAgentProfile, _ current: RuntimeAgentProfile) -> Bool {
        guard proposed.arguments == current.arguments, proposed.toolSearchPaths == current.toolSearchPaths else { return false }
        func target(_ profile: RuntimeAgentProfile) -> String {
            launchURL(for: profile.executablePath, toolDirectories: profile.toolSearchPaths).resolvingSymlinksInPath().path
        }
        return target(proposed) == target(current)
    }

    func installed(
        _ input: String,
        toolDirectories: [String] = [],
        matching accepts: (URL) -> Bool = { _ in true }
    ) -> URL? {
        installedPaths(input, toolDirectories: toolDirectories, matching: accepts, allowRelative: true).first
    }

    func installedPaths(
        _ input: String,
        toolDirectories: [String] = [],
        matching accepts: (URL) -> Bool = { _ in true },
        allowRelative: Bool = false
    ) -> [URL] {
        let executable = expanded(input)
        guard !executable.isEmpty, !executable.utf8.contains(0) else { return [] }
        if executable.contains("/") {
            guard allowRelative || executable.hasPrefix("/") else { return [] }
            let url = URL(fileURLWithPath: executable)
            return Self.isExecutable(url) && accepts(url) ? [url] : []
        }

        var candidates: [URL] = []
        if executable == "agy",
           let detected = ACPConfiguration.detectedAntigravityPath(environment: environment, homeDirectory: homeDirectory) {
            candidates.append(URL(fileURLWithPath: detected))
        }
        let inherited = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let directories = toolDirectories + [
            homeDirectory.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ] + inherited + [homeDirectory.appendingPathComponent("bin").path]
        candidates += directories.filter { allowRelative || $0.hasPrefix("/") }.map {
            URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(executable)
        }
        var seen = Set<String>()
        return candidates.filter {
            Self.isExecutable($0) && accepts($0) && seen.insert($0.resolvingSymlinksInPath().path).inserted
        }
    }

    func launchURL(for input: String, toolDirectories: [String]) -> URL {
        installed(input, toolDirectories: toolDirectories) ?? URL(fileURLWithPath: expanded(input))
    }

    /// Checks only simple shebangs. Other runtime dependencies are confirmed by a handshake.
    func missingInterpreter(for executable: URL, toolDirectories: [String]) -> String? {
        let file = executable.resolvingSymlinksInPath()
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: 256), bytes.starts(with: [35, 33]),
              let line = String(bytes: bytes.prefix { $0 != 10 }, encoding: .utf8) else { return nil }
        let fields = line.dropFirst(2).split(whereSeparator: \.isWhitespace)
        guard let path = fields.first, path.hasPrefix("/") else { return nil }
        if !Self.isExecutable(URL(fileURLWithPath: String(path))) { return String(path) }
        guard path == "/usr/bin/env", fields.count == 2, let command = fields.last,
              !command.hasPrefix("-"), !command.contains("="), !command.contains("/") else { return nil }

        let config = ACPConfiguration(executable: executable, workspace: homeDirectory,
                                      environmentOverrides: [:], toolSearchPaths: toolDirectories)
        guard let pathValue = try? config.launchEnvironment(inheriting: environment)["PATH"] else { return nil }
        let searchPaths = pathValue.split(separator: ":").filter { $0.hasPrefix("/") }
        let hasInterpreter = searchPaths.contains { directory in
            let url = URL(fileURLWithPath: String(directory), isDirectory: true).appendingPathComponent(String(command))
            return Self.isExecutable(url)
        }
        return hasInterpreter ? nil : String(command)
    }

    private func expanded(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("~/") { return homeDirectory.path + String(trimmed.dropFirst()) }
        return (trimmed as NSString).expandingTildeInPath
    }

    private static func isExecutable(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        let fm = FileManager.default
        return fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue && fm.isExecutableFile(atPath: url.path)
    }

    static func npmPackageName(owning executable: URL) -> String? {
        var directory = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        guard directory.pathComponents.contains("node_modules") else { return nil }
        while directory.lastPathComponent != "node_modules" {
            if let data = try? Data(contentsOf: directory.appendingPathComponent("package.json")),
               let package = try? JSONDecoder().decode(NPMPackage.self, from: data) {
                return package.name
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }

    private struct NPMPackage: Decodable {
        let name: String
    }
}
