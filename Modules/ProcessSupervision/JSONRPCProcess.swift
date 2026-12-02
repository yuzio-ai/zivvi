import Foundation
import Darwin
import ACP

/// A failed supervised startup that still owns an unconfirmed process cleanup.
public struct JSONRPCStartupCleanupPending: Error, Sendable, CustomStringConvertible {
    public let process: JSONRPCProcess
    public var description: String { "Supervisor startup failed; outcome unknown" }
}

/// Composes the SDK connection with Zivvi's process and supervision ownership.
public final class JSONRPCProcess: Sendable {
    private let child: SupervisedStdioTransport
    public let rpc: JSONRPCConnection

    public var process: Process { child.process }
    public var supervisionStatusURL: URL? { child.supervisionStatusURL }
    public var supervisionStatus: Record { child.supervisionStatus }
    public var isRunning: Bool { child.process.isRunning }
    public var isTransportEnding: Bool { rpc.isTransportEnding }
    public var stderrCount: Int { child.stderrCount }

    public init(
        executable: String,
        arguments: [String],
        cwd: URL,
        environment: [String: String],
        supervised: Bool = false,
        supervisionRoot: URL? = nil,
        supervisionDirectory: URL? = nil,
        maximumRecordBytes: Int = ACPStdioTransport.defaultMaximumRecordBytes,
        maximumQueueCount: Int = 128,
        maximumQueueBytes: Int = 8 * 1_024 * 1_024
    ) throws {
        let child = try SupervisedStdioTransport(executable: executable, arguments: arguments, cwd: cwd,
                                                 environment: environment, supervised: supervised,
                                                 supervisionRoot: supervisionRoot, supervisionDirectory: supervisionDirectory,
                                                 maximumRecordBytes: maximumRecordBytes)
        self.child = child
        rpc = JSONRPCConnection(transport: child, maximumRecordBytes: maximumRecordBytes,
                                maximumQueueCount: maximumQueueCount, maximumQueueBytes: maximumQueueBytes)
        if supervised {
            if !child.confirmStartup() {
                do { try close(timeout: 1) }
                catch { throw JSONRPCStartupCleanupPending(process: self) }
                let diagnosticDeadline = Date().addingTimeInterval(0.1)
                while stderrCount == 0 && Date() < diagnosticDeadline {
                    Thread.sleep(forTimeInterval: 0.005)
                }
                throw ProbeError.failure("Supervisor startup failed; outcome unknown")
            }
        }
    }


    public func close(timeout: Double = 5) throws {
        rpc.close()
        try child.finish(timeout: timeout)
    }

    public func crash() { child.crash() }

}

private final class SupervisedStdioTransport: ACPTransport, @unchecked Sendable {
    let process = Process()
    let supervisionStatusURL: URL?
    private let stdio: ACPStdioTransport
    private let diagnostic = Pipe()
    private let lock = NSLock()
    private var stderrBytes = Data()
    private var runtimeIdentity: ProcessIdentity?

    var supervisionStatus: Record {
        guard let url = supervisionStatusURL, let data = try? Data(contentsOf: url),
              let record = try? JSONSerialization.jsonObject(with: data) as? Record else { return [:] }
        return record
    }


    var stderrCount: Int { lock.withLock { stderrBytes.count } }

    init(executable: String, arguments: [String], cwd: URL, environment: [String: String],
         supervised: Bool, supervisionRoot: URL?, supervisionDirectory: URL?, maximumRecordBytes: Int) throws {
        let input = Pipe()
        let output = Pipe()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: executable, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: executable) else {
            throw CocoaError(.fileNoSuchFile)
        }

        if supervised {
            let helper = URL(fileURLWithPath: CommandLine.arguments[0])
                .resolvingSymlinksInPath()
                .deletingLastPathComponent()
                .appendingPathComponent("zivvi-supervisor")
            guard FileManager.default.isExecutableFile(atPath: helper.path) else {
                throw ProbeError.failure("Supervisor executable missing; build zivvi-supervisor")
            }
            let directory = supervisionDirectory ?? (supervisionRoot ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent("zivvi-supervision-\(UUID().uuidString)")
            if supervisionDirectory != nil {
                try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                guard !FileManager.default.fileExists(atPath: directory.path) else {
                    throw ProbeError.failure("Supervisor receipt directory already exists")
                }
            }
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: supervisionDirectory == nil,
                attributes: [.posixPermissions: 0o700]
            )
            supervisionStatusURL = directory.appendingPathComponent("status.json")
            process.executableURL = helper
            process.arguments = [supervisionStatusURL!.path, UUID().uuidString, String(getpid()), "--", executable] + arguments
        } else {
            supervisionStatusURL = nil
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
        }

        process.currentDirectoryURL = cwd
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostic


        stdio = try ACPStdioTransport(input: input.fileHandleForWriting,
                                      output: output.fileHandleForReading, maximumRecordBytes: maximumRecordBytes)
        try process.run()
        Thread.detachNewThread { [self] in readStderrLoop() }
    }

    func confirmStartup() -> Bool {
        let until = Date().addingTimeInterval(5)
        while Date() < until && supervisionStatus["state"] == nil && process.isRunning {
            Thread.sleep(forTimeInterval: 0.005)
        }
        if let pid = (supervisionStatus["runtimePID"] as? NSNumber)?.int32Value {
            runtimeIdentity = ProcessIdentity.read(pid)
        }
        if runtimeIdentity == nil, process.isRunning { process.terminate() }
        return supervisionStatus["state"] as? String == "running" && runtimeIdentity != nil
    }

    func readFrames(deliver: ([Data]) throws -> Void) throws {
        try stdio.readFrames(deliver: deliver)
    }

    func write(_ frame: Data, admitting gate: ACPWriteGate?, isEnding: () -> Bool) throws {
        try stdio.write(frame, admitting: gate, isEnding: isEnding) {
            if supervisionStatusURL != nil && (!process.isRunning || supervisionStatus["state"] as? String != "running") {
                try gate?({})
                throw ProbeError.failure("Supervision unavailable; new commands blocked")
            }
        }
    }

    func write(_ frame: Data, observingFirstByte gate: @escaping ACPFirstByteGate, isEnding: () -> Bool) throws {
        try stdio.write(frame, observingFirstByte: gate, isEnding: isEnding) {
            if supervisionStatusURL != nil && (!process.isRunning || supervisionStatus["state"] as? String != "running") {
                try gate({ _ in false })
                throw ProbeError.failure("Supervision unavailable; new commands blocked")
            }
        }
    }

    func checkHealth() throws {
        if supervisionStatusURL != nil && !process.isRunning && supervisionStatus["state"] as? String != "clean" {
            throw ProbeError.failure("Supervisor exited without confirmed cleanup")
        }
    }

    func close() { stdio.close() }

    func finish(timeout: Double) throws {
        let until = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < until {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
            if supervisionStatusURL != nil {
                _ = runtimeIdentity?.signal(SIGTERM)
            } else {
                process.terminate()
            }
            let grace = Date().addingTimeInterval(4)
            while process.isRunning && Date() < grace {
                Thread.sleep(forTimeInterval: 0.01)
            }
            if process.isRunning {
                if supervisionStatusURL != nil {
                    _ = runtimeIdentity?.signal(SIGKILL)
                } else {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            throw ProbeError.failure("Orderly shutdown exceeded deadline; escalated")
        }
        if supervisionStatusURL != nil && supervisionStatus["state"] as? String != "clean" {
            throw ProbeError.failure("Descendant cleanup unconfirmed; execution slot must stay blocked")
        }
    }

    func crash() {
        if supervisionStatusURL != nil {
            _ = runtimeIdentity?.signal(SIGKILL)
        } else {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    private func readStderrLoop() {
        while true {
            let data = diagnostic.fileHandleForReading.availableData
            if data.isEmpty { break }
            lock.withLock {
                if stderrBytes.count < 65_536 {
                    stderrBytes.append(data.prefix(65_536 - stderrBytes.count))
                }
            }
        }
    }

}
