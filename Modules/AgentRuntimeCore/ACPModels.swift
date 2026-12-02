import CoreFoundation
import Foundation

public enum RuntimeACPInlineImage {
    public static let maximumBytes = 8 * 1_024 * 1_024

    public static func mimeType(for file: URL) -> String? {
        switch file.pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        default: return nil
        }
    }
}

public enum ACPPoolStatus: Sendable, Equatable {
    case starting, ready(UUID), reconnecting, dedicated(ACPDedicatedConnectionReason), needsLogin(UUID?), failed(String)
}

public enum ACPDedicatedConnectionReason: Sendable, Equatable {
    case missingSessionClose, incompatible
}

/// Identifies the protocol family of a configured Coding Agent runtime.
public enum RuntimeAgentKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case acp
}

/// Built-in presets for adding ACP v1 Coding Agents in Settings.
public enum ACPAgentPreset: String, Codable, Sendable, Equatable, Hashable, CaseIterable, Identifiable {
    case antigravity
    case custom

    public var id: String { rawValue }
}

public struct RuntimeACPClientPermissions: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let readFiles = Self(rawValue: 1 << 0)
    public static let writeFiles = Self(rawValue: 1 << 1)
    public static let terminals = Self(rawValue: 1 << 2)
}

/// Records the executable approved when a configuration was added.
public struct RuntimeACPExecutableApproval: Codable, Sendable, Hashable {
    public let resolvedPath: String
    public let canonicalPath: String
    public let fileNumber: UInt64?
    public let fileSize: UInt64?
    public let modifiedAt: Date?
    public let isExecutable: Bool

    public static func capture(_ executable: URL) -> Self {
        let canonical = executable.resolvingSymlinksInPath()
        let files = FileManager.default
        let attributes = try? files.attributesOfItem(atPath: canonical.path)
        var isDirectory: ObjCBool = false
        let runnable = files.fileExists(atPath: canonical.path, isDirectory: &isDirectory) &&
            !isDirectory.boolValue && files.isExecutableFile(atPath: canonical.path)
        return Self(resolvedPath: executable.path, canonicalPath: canonical.path,
                    fileNumber: (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value,
                    fileSize: (attributes?[.size] as? NSNumber)?.uint64Value,
                    modifiedAt: attributes?[.modificationDate] as? Date, isExecutable: runnable)
    }
}

/// Runtime-neutral descriptor for a configured Coding Agent (e.g. Antigravity CLI or a custom ACP v1 agent).
/// Lives in `AgentRuntimeCore` so `Features/` never imports `ACPRuntimeAdapter`.
public struct RuntimeAgentProfile: Identifiable, Codable, Sendable, Equatable, Hashable {
    public static let acpRuntimePrefix = "acp:"
    public static let antigravityRuntimeID = "acp:antigravity"

    public var id: String
    public var name: String
    public var kind: RuntimeAgentKind
    public var preset: ACPAgentPreset?
    public var executablePath: String
    public var arguments: [String]
    public var enabled: Bool
    public enum OnboardingStatus: String, Codable, Sendable {
        case loginRequired, unconfirmed
    }

    /// A deferred onboarding confirmation with no verified use for the current launch settings.
    public var onboardingStatus: OnboardingStatus?
    public var eligibleAsDefault: Bool { enabled && onboardingStatus == nil }
    public var toolSearchPaths: [String]
    public var clientPermissions: RuntimeACPClientPermissions
    public var registryID: String?
    public var executableApproval: RuntimeACPExecutableApproval?

    public init(
        id: String = "acp:\(UUID().uuidString.lowercased())",
        name: String,
        kind: RuntimeAgentKind = .acp,
        preset: ACPAgentPreset? = .custom,
        executablePath: String,
        arguments: [String] = [],
        enabled: Bool = true,
        onboardingStatus: OnboardingStatus? = nil,
        toolSearchPaths: [String] = [],
        clientPermissions: RuntimeACPClientPermissions = [],
        registryID: String? = nil,
        executableApproval: RuntimeACPExecutableApproval? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.preset = preset
        self.executablePath = executablePath
        self.arguments = arguments
        self.enabled = enabled
        self.onboardingStatus = onboardingStatus
        self.toolSearchPaths = toolSearchPaths
        self.clientPermissions = clientPermissions
        self.registryID = registryID
        self.executableApproval = executableApproval
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, preset, executablePath, arguments, enabled, onboardingStatus, toolSearchPaths, clientPermissions, registryID, executableApproval
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        kind = try container.decodeIfPresent(RuntimeAgentKind.self, forKey: .kind) ?? .acp
        preset = try container.decodeIfPresent(ACPAgentPreset.self, forKey: .preset)
        executablePath = try container.decode(String.self, forKey: .executablePath)
        arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        onboardingStatus = try container.decodeIfPresent(OnboardingStatus.self, forKey: .onboardingStatus)
        toolSearchPaths = try container.decodeIfPresent([String].self, forKey: .toolSearchPaths) ?? []
        clientPermissions = try container.decodeIfPresent(RuntimeACPClientPermissions.self, forKey: .clientPermissions) ?? []
        registryID = try container.decodeIfPresent(String.self, forKey: .registryID)
        executableApproval = try container.decodeIfPresent(RuntimeACPExecutableApproval.self, forKey: .executableApproval)
    }

    public var isAntigravityPreset: Bool {
        preset == .antigravity || id == Self.antigravityRuntimeID
    }

    public static func isACPRuntimeID(_ runtimeID: String) -> Bool {
        // Older workspaces also accepted user-supplied ACP configuration IDs.
        !runtimeID.isEmpty && runtimeID != "pi"
    }

    public static func antigravityPreset(executablePath: String = "agy") -> RuntimeAgentProfile {
        RuntimeAgentProfile(
            id: antigravityRuntimeID,
            name: "Antigravity",
            kind: .acp,
            preset: .antigravity,
            executablePath: executablePath,
            arguments: ["acp"],
            enabled: true,
            toolSearchPaths: []
        )
    }

    public static func customACP(
        id: String = "acp:\(UUID().uuidString.lowercased())",
        name: String,
        executablePath: String,
        arguments: [String] = [],
        enabled: Bool = true,
        toolSearchPaths: [String] = [],
        registryID: String? = nil
    ) -> RuntimeAgentProfile {
        RuntimeAgentProfile(
            id: id,
            name: name,
            kind: .acp,
            preset: .custom,
            executablePath: executablePath,
            arguments: arguments,
            enabled: enabled,
            toolSearchPaths: toolSearchPaths,
            registryID: registryID
        )
    }
}

/// Native execution mode option advertised by a runtime (e.g. ACP `default`, `accept-edits`, `plan`, `auto`).
public struct RuntimeModeOption: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let name: String
    public let description: String?
    public var identity: Data { Data(id.utf8) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.name == rhs.name && lhs.description == rhs.description
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(identity)
        hasher.combine(name)
        hasher.combine(description)
    }

    public init(id: String, name: String, description: String? = nil) {
        self.id = id
        self.name = name
        self.description = description
    }
}

/// Runtime-neutral self-check report for ACP v1 and other pluggable runtimes.
public struct RuntimeConnectionCheckResult: Equatable, Sendable {
    public enum Dependency: String, Hashable, Sendable, Codable {
        case executable
        case tools
        case environment
        case supervisor
    }

    public enum ProtocolVersion: Equatable, Sendable {
        case notChecked
        case compatible(Int)
        case unsupported(Int?)
        case timedOut
        case failed
    }

    public struct CapabilitiesSummary: Equatable, Sendable {
        public var loadSession: Bool
        public var imagePrompt: Bool
        public var modesCount: Int
        public var modelsCount: Int
        public var sessionRestoreDeclaration: Bool?
        public var imagePromptDeclaration: Bool?

        public init(
            loadSession: Bool = false,
            imagePrompt: Bool = false,
            modesCount: Int = 0,
            modelsCount: Int = 0,
            sessionRestoreDeclaration: Bool? = nil,
            imagePromptDeclaration: Bool? = nil
        ) {
            self.loadSession = loadSession
            self.imagePrompt = imagePrompt
            self.modesCount = modesCount
            self.modelsCount = modelsCount
            self.sessionRestoreDeclaration = sessionRestoreDeclaration
            self.imagePromptDeclaration = imagePromptDeclaration
        }
    }

    public let runtimeID: String
    public let executablePath: String
    public var dependencyFailure: Dependency?
    public var protocolVersion: ProtocolVersion
    public var agentName: String?
    public var agentVersion: String?
    public var capabilitiesSummary: CapabilitiesSummary
    public var authRequired: Bool
    public var authHint: String?
    public var sessionUseVerified = false
    public var hasLoginMethods = false
    public var canLogout = false
    public var cleanupUnconfirmed: Bool
    public var detail: String?

    public init(
        runtimeID: String,
        executablePath: String,
        dependencyFailure: Dependency? = nil,
        protocolVersion: ProtocolVersion = .notChecked,
        agentName: String? = nil,
        agentVersion: String? = nil,
        capabilitiesSummary: CapabilitiesSummary = .init(),
        authRequired: Bool = false,
        authHint: String? = nil,
        cleanupUnconfirmed: Bool = false,
        detail: String? = nil
    ) {
        self.runtimeID = runtimeID
        self.executablePath = executablePath
        self.dependencyFailure = dependencyFailure
        self.protocolVersion = protocolVersion
        self.agentName = agentName
        self.agentVersion = agentVersion
        self.capabilitiesSummary = capabilitiesSummary
        self.authRequired = authRequired
        self.authHint = authHint
        self.cleanupUnconfirmed = cleanupUnconfirmed
        self.detail = detail
    }

    /// Copies only structured stages. Agent-controlled text and launch inputs are excluded.
    public var managementDiagnosticSummary: String {
        let handshake: String
        switch protocolVersion {
        case .notChecked: handshake = "unchecked"
        case .compatible(let version): handshake = "compatible (\(version))"
        case .unsupported(let version): handshake = version.map { "unsupported (\($0))" } ?? "invalid response"
        case .timedOut: handshake = "timeout"
        case .failed: handshake = "failed"
        }
        return [
            "ACP handshake: \(handshake)",
            "Dependency failure: \(dependencyFailure?.rawValue ?? "none reported")",
            "Authentication: \(authRequired ? "required" : "unknown")",
            "Cleanup: \(cleanupUnconfirmed ? "unconfirmed" : "no problem reported")"
        ].joined(separator: "\n")
    }

    public var isReady: Bool {
        guard dependencyFailure == nil, !authRequired, !cleanupUnconfirmed, detail == nil else { return false }
        if case .compatible = protocolVersion { return true }
        return false
    }
}

/// Permission choice offered by an agent (e.g. ACP `session/request_permission`).
public struct RuntimePermissionOption: Identifiable, Codable, Sendable, Equatable, Hashable {
    public enum Kind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        case allowOnce = "allow_once"
        case allowAlways = "allow_always"
        case rejectOnce = "reject_once"
        case rejectAlways = "reject_always"
        case other
    }

    public let id: String
    public let name: String
    public let kind: Kind

    public init(id: String, name: String, kind: Kind) {
        self.id = id
        self.name = name
        self.kind = kind
    }

    public var idBytes: Data { Data(id.utf8) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id.utf8.elementsEqual(rhs.id.utf8) && lhs.name == rhs.name && lhs.kind == rhs.kind
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(idBytes)
        hasher.combine(name)
        hasher.combine(kind)
    }

    public var isAllow: Bool { kind == .allowOnce || kind == .allowAlways }
    public var isReject: Bool { kind == .rejectOnce || kind == .rejectAlways }
}

/// Optional structured tool details attached to a multi-option permission request.
public struct RuntimePermissionContext: Codable, Sendable, Equatable {
    public struct FileDiff: Codable, Sendable, Equatable {
        public let path: String
        public let oldText: String?
        public let newText: String

        public init(path: String, oldText: String?, newText: String) {
            self.path = path
            self.oldText = oldText
            self.newText = newText
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.path.utf8.elementsEqual(rhs.path.utf8) && lhs.oldText == rhs.oldText && lhs.newText == rhs.newText
        }
    }

    public let toolCallID: String?
    public let toolTitle: String
    public let toolName: String?
    public let toolKind: String?
    public let workingDirectory: String?
    public let sessionDirectory: String?
    public let paths: [String]
    public let summary: String?
    public let toolSummary: String?
    public let rawInputJSON: String?
    public let diff: RuntimeTool.EditArguments?
    public let diffs: [FileDiff]?
    public let awaitingToolDetails: Bool?

    public init(
        toolCallID: String? = nil,
        toolTitle: String,
        toolName: String? = nil,
        toolKind: String? = nil,
        workingDirectory: String? = nil,
        sessionDirectory: String? = nil,
        paths: [String] = [],
        summary: String? = nil,
        toolSummary: String? = nil,
        rawInputJSON: String? = nil,
        diff: RuntimeTool.EditArguments? = nil,
        diffs: [FileDiff]? = nil,
        awaitingToolDetails: Bool? = nil
    ) {
        self.toolCallID = toolCallID
        self.toolTitle = toolTitle
        self.toolName = toolName
        self.toolKind = toolKind
        self.workingDirectory = workingDirectory
        self.sessionDirectory = sessionDirectory
        self.paths = paths
        self.summary = summary
        self.toolSummary = toolSummary
        self.rawInputJSON = rawInputJSON
        self.diff = diff
        self.diffs = diffs
        self.awaitingToolDetails = awaitingToolDetails
    }

    public var fileDiffs: [FileDiff] {
        if let diffs { return diffs }
        guard let diff else { return [] }
        return diff.edits.map { .init(path: diff.path, oldText: $0.oldText, newText: $0.newText) }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        // Path-only updates must differ even when Swift considers their strings canonically equivalent.
        lhs.toolCallID == rhs.toolCallID
            && lhs.toolTitle == rhs.toolTitle
            && lhs.toolName == rhs.toolName
            && lhs.toolKind == rhs.toolKind
            && samePath(lhs.workingDirectory, rhs.workingDirectory)
            && samePath(lhs.sessionDirectory, rhs.sessionDirectory)
            && lhs.paths.elementsEqual(rhs.paths, by: { $0.utf8.elementsEqual($1.utf8) })
            && lhs.summary == rhs.summary
            && lhs.toolSummary == rhs.toolSummary
            && lhs.rawInputJSON == rhs.rawInputJSON
            && lhs.diff == rhs.diff
            && samePath(lhs.diff?.path, rhs.diff?.path)
            && lhs.diffs == rhs.diffs
            && lhs.awaitingToolDetails == rhs.awaitingToolDetails
    }

    private static func samePath(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }
}

public enum RuntimeSessionInfoField<Value: Equatable & Sendable>: Equatable, Sendable {
    case unchanged
    case changed(Value?)

    public func applying(to current: Value?) -> Value? {
        switch self {
        case .unchanged: current
        case .changed(let value): value
        }
    }
}

public struct RuntimeSessionInfoUpdate: Equatable, Sendable {
    public let sessionID: String
    public var title: RuntimeSessionInfoField<String>
    public var updatedAt: RuntimeSessionInfoField<Date>

    public init(sessionID: String, title: RuntimeSessionInfoField<String> = .unchanged,
                updatedAt: RuntimeSessionInfoField<Date> = .unchanged) {
        self.sessionID = sessionID
        self.title = title
        self.updatedAt = updatedAt
    }

    public var hasChanges: Bool { title != .unchanged || updatedAt != .unchanged }

    public mutating func merge(_ newer: Self) {
        guard sessionID.utf8.elementsEqual(newer.sessionID.utf8) else { return }
        if newer.title != .unchanged { title = newer.title }
        if newer.updatedAt != .unchanged { updatedAt = newer.updatedAt }
    }
}

public struct RuntimeRemoteSession: Equatable, Sendable, Identifiable {
    public let id: String
    public var idBytes: Data { Data(id.utf8) }
    public let directory: String
    public let title: String?
    public let updatedAt: Date?
    /// The Agent’s proposed directories require user confirmation before use.
    public let additionalDirectories: [String]

    public init(id: String, directory: String, title: String?, updatedAt: Date? = nil,
                additionalDirectories: [String] = []) {
        self.id = id
        self.directory = directory
        self.title = title
        self.updatedAt = updatedAt
        self.additionalDirectories = additionalDirectories
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.idBytes == rhs.idBytes && lhs.directory == rhs.directory && lhs.title == rhs.title
            && lhs.updatedAt == rhs.updatedAt
            && lhs.additionalDirectories.elementsEqual(rhs.additionalDirectories) { $0.utf8.elementsEqual($1.utf8) }
    }
}

public struct RuntimeRemoteSessionPage: Equatable, Sendable {
    public let sessions: [RuntimeRemoteSession]
    public let nextCursor: String?
    public let canRestore: Bool
    public let canDelete: Bool

    public init(sessions: [RuntimeRemoteSession], nextCursor: String?, canRestore: Bool, canDelete: Bool) {
        self.sessions = sessions
        self.nextCursor = nextCursor
        self.canRestore = canRestore
        self.canDelete = canDelete
    }
}

public struct RuntimeAgentAuthentication: Equatable, Sendable {
    public struct Method: Equatable, Sendable, Identifiable {
        public enum Kind: Sendable, Equatable { case agent, terminal }

        public let id: String
        public let name: String
        public let kind: Kind
        public let description: String?
        public var identity: Data { Data(id.utf8) }

        public init(id: String, name: String, kind: Kind = .agent, description: String? = nil) {
            self.id = id
            self.name = name
            self.kind = kind
            self.description = description
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id.utf8.elementsEqual(rhs.id.utf8) && lhs.name == rhs.name && lhs.kind == rhs.kind && lhs.description == rhs.description
        }
    }

    public let methods: [Method]
    public let canLogout: Bool
    public let connectionID: UUID?

    public init(methods: [Method], canLogout: Bool, connectionID: UUID? = nil) {
        self.methods = methods
        self.canLogout = canLogout
        self.connectionID = connectionID
    }
}

public struct RuntimeTerminalAuthenticationLaunch: Sendable {
    public let name: String
    public let executable: URL
    public let workingDirectory: URL
    public let arguments: [String]
    public let environment: [String: String]
    public let appendedArguments: [String]
    public let environmentOverrides: [String: String]

    public var requiresEnvironmentConsent: Bool { !environmentOverrides.isEmpty }

    public init(name: String, executable: URL, workingDirectory: URL, arguments: [String],
                environment: [String: String], appendedArguments: [String], environmentOverrides: [String: String]) {
        self.name = name
        self.executable = executable
        self.workingDirectory = workingDirectory
        self.arguments = arguments
        self.environment = environment
        self.appendedArguments = appendedArguments
        self.environmentOverrides = environmentOverrides
    }
}

/// An ended login can still own processes. Keep its cleanup check reachable
/// until the supervisor's terminal report is confirmed.
public struct RuntimeTerminalCleanupPending: Error, Sendable {
    public let failure: RuntimeFailure
    public let confirm: @MainActor @Sendable () -> Bool

    public init(failure: RuntimeFailure, confirm: @escaping @MainActor @Sendable () -> Bool) {
        self.failure = failure
        self.confirm = confirm
    }
}

public typealias RuntimeTerminalAuthenticator = @MainActor @Sendable (RuntimeTerminalAuthenticationLaunch) async throws -> Void

public enum RuntimeElicitation: Sendable, Equatable {
    case form([RuntimeElicitationField])
    case url(URL)
}

public enum RuntimeElicitationValue: Sendable, Equatable {
    case string(String)
    case integer(Int)
    case number(Double)
    case boolean(Bool)
    case array([String])

    public init?(jsonValue: Any, kind: RuntimeElicitationField.Kind) {
        switch kind {
        case .string:
            guard let value = jsonValue as? String else { return nil }
            self = .string(value)
        case .array:
            guard let value = jsonValue as? [String] else { return nil }
            self = .array(value)
        case .boolean:
            guard let value = jsonValue as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
            self = .boolean(value.boolValue)
        case .integer, .number:
            guard let value = jsonValue as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite else { return nil }
            if kind == .integer {
                let exact = Int(value.stringValue) ?? Decimal(string: value.stringValue, locale: Locale(identifier: "en_US_POSIX"))
                    .flatMap { Int(NSDecimalNumber(decimal: $0).stringValue) }
                guard let integer = exact else { return nil }
                self = .integer(integer)
            } else {
                self = .number(value.doubleValue)
            }
        }
    }

    public var jsonValue: Any {
        switch self {
        case .string(let value): value
        case .integer(let value): value
        case .number(let value): value
        case .boolean(let value): value
        case .array(let value): value
        }
    }
}

public struct RuntimeElicitationField: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable {
        case string, integer, number, boolean, array
    }

    public struct Choice: Sendable, Equatable, Identifiable {
        public var id: Data { Data(value.utf8) }
        public let value: String
        public let title: String

        public init(value: String, title: String) {
            self.value = value
            self.title = title
        }
    }

    public let id: Data
    public let name: String
    public let title: String
    public let description: String?
    public let kind: Kind
    public let required: Bool
    public let choices: [Choice]
    public let defaultValue: RuntimeElicitationValue?
    public let minimum: Double?
    public let maximum: Double?
    public let minimumInteger: Int?
    public let maximumInteger: Int?
    public let minimumCount: UInt64?
    public let maximumCount: UInt64?
    public let format: String?
    public let pattern: String?

    public init(name: String, title: String, description: String? = nil, kind: Kind, required: Bool,
                choices: [Choice] = [], defaultValue: RuntimeElicitationValue? = nil,
                minimum: Double? = nil, maximum: Double? = nil,
                minimumInteger: Int? = nil, maximumInteger: Int? = nil,
                minimumCount: UInt64? = nil, maximumCount: UInt64? = nil,
                format: String? = nil, pattern: String? = nil) {
        self.id = Data(name.utf8)
        self.name = name
        self.title = title
        self.description = description
        self.kind = kind
        self.required = required
        self.choices = choices
        self.defaultValue = defaultValue
        self.minimum = minimum
        self.maximum = maximum
        self.minimumInteger = minimumInteger
        self.maximumInteger = maximumInteger
        self.minimumCount = minimumCount
        self.maximumCount = maximumCount
        self.format = format
        self.pattern = pattern
    }

    public func accepts(_ value: RuntimeElicitationValue?, includingPattern: Bool = true) -> Bool {
        guard let value else { return !required }
        switch (kind, value) {
        case (.string, .string(let text)):
            guard text.utf8.count <= 65_536, acceptsCount(text.unicodeScalars.count),
                  choices.isEmpty || choices.contains(where: { $0.value.utf8.elementsEqual(text.utf8) }) else { return false }
            if includingPattern, let pattern, !Self.matches(pattern, in: text) { return false }
            switch format {
            case "uri": return URL(string: text)?.scheme != nil
            case "email": return text.range(of: #"^[^\s@]+@[^\s@]+$"#, options: .regularExpression) != nil
            case "date-time":
                let formatter = ISO8601DateFormatter()
                if formatter.date(from: text) != nil { return true }
                formatter.formatOptions.insert(.withFractionalSeconds)
                return formatter.date(from: text) != nil
            case "date":
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = Calendar(identifier: .gregorian)
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "yyyy-MM-dd"
                return formatter.date(from: text).map { formatter.string(from: $0) == text } ?? false
            default: return true
            }
        case (.boolean, .boolean):
            return true
        case (.integer, .integer(let value)):
            return value >= (minimumInteger ?? Int.min) && value <= (maximumInteger ?? Int.max)
        case (.number, .number(let value)):
            return acceptsNumber(value)
        case (.array, .array(let values)):
            let ids = Set(values.map { Data($0.utf8) })
            return acceptsCount(values.count) && ids.count == values.count && ids.isSubset(of: Set(choices.map(\.id)))
        default:
            return false
        }
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        guard pattern.utf8.count <= 4_096, let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let deadline = ContinuousClock.now + .milliseconds(10)
        var found = false
        regex.enumerateMatches(in: text, options: .reportProgress, range: NSRange(text.startIndex..., in: text)) {
            result, _, stop in
            if ContinuousClock.now >= deadline {
                stop.pointee = true
            } else if result != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    private func acceptsCount(_ count: Int) -> Bool {
        let count = UInt64(count)
        return count >= (minimumCount ?? 0) && count <= (maximumCount ?? UInt64.max)
    }

    private func acceptsNumber(_ value: Double) -> Bool {
        value.isFinite && value >= (minimum ?? -.infinity) && value <= (maximum ?? .infinity)
    }
}

public protocol RuntimeAgentControl: Sendable {
    var authentication: RuntimeAgentAuthentication { get async }
    var isConnected: Bool { get async }
    var events: AsyncStream<RuntimeEnvelope> { get }
    var sharedConnectionID: UUID? { get async }
    func authenticate(methodID: String) async throws
    func logout() async throws
    func list(cursor: String?) async throws -> RuntimeRemoteSessionPage
    func delete(sessionID: String) async throws
    func respond(to interaction: RuntimeInteraction, with response: InteractionResponse) async throws
    func close() async throws
}

public extension RuntimeAgentControl {
    var sharedConnectionID: UUID? { get async { nil } }
}
