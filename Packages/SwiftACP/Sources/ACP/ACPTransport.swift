import Darwin
import Foundation

/// Runs the first nonblocking write attempt inside the caller's admission check.
public typealias ACPWriteGate = (() throws -> Void) throws -> Void

/// Runs the nonblocking attempt through the supplied wrapper and reports if
/// the attempt accepted bytes. The wrapper is bypassed for admission probes.
public typealias ACPFirstByteWrite = (_ performAttempt: (() throws -> Bool) throws -> Bool) throws -> Bool
public typealias ACPFirstByteGate = (_ write: ACPFirstByteWrite) throws -> Void

/// A bidirectional message transport. Frames contain one JSON object without a delimiter.
/// The connection supplies one dedicated reader. Delivery is synchronous so a full
/// inbound queue backpressures the reader. Return at EOF and throw on failure.
/// Implementations must serialize complete frame writes and make close idempotent.
/// The nonblocking write attempt may call the supplied `isEnding` closure.
public protocol ACPTransport: Sendable {
    func readFrames(deliver: ([Data]) throws -> Void) throws
    func write(_ frame: Data, admitting gate: ACPWriteGate?, isEnding: () -> Bool) throws
    /// Override if the legacy write gate can run on a probe or a short write that accepts zero bytes.
    func write(_ frame: Data, observingFirstByte gate: @escaping ACPFirstByteGate, isEnding: () -> Bool) throws
    func close()
    func checkHealth() throws
}

extension ACPTransport {
    public func checkHealth() throws {}

    public func write(_ frame: Data, observingFirstByte gate: @escaping ACPFirstByteGate, isEnding: () -> Bool) throws {
        try write(
            frame,
            admitting: { write in
                try withoutActuallyEscaping(write) { send in
                    try gate { perform in
                        try perform {
                            try send()
                            return true
                        }
                    }
                }
            },
            isEnding: isEnding)
    }
}

/// A fatal link failure. Errors thrown by a write's admission hook retain their own type.
public enum ACPTransportFailure: Error, CustomStringConvertible {
    case readFailed, writeFailed, writeTimedOut
    case linkFailed(any Error)

    public var description: String {
        switch self {
        case .readFailed: "Protocol pipe read failed"
        case .writeFailed: "Protocol write failed"
        case .writeTimedOut: "Protocol write timed out"
        case .linkFailed(let error): String(describing: error)
        }
    }
}

/// Incremental LF framing shared by stdio ACP and other JSONL consumers.
public struct JSONLFramer {
    public struct Batch {
        public let frames: [Data]
        public let failure: JSONRPCConnectionError?
    }

    public private(set) var pending = Data()
    private var scanned = 0
    private var exceededLimit = false
    private let maximumRecordBytes: Int?

    public init(maximumRecordBytes: Int? = nil) {
        self.maximumRecordBytes = maximumRecordBytes
    }

    /// A terminal failure follows any complete, valid-size frames in the batch.
    public mutating func feed(_ bytes: Data) -> Batch {
        if exceededLimit { return oversizedBatch(frames: []) }
        pending.append(bytes)
        var frames: [Data] = []
        while let end = pending.dropFirst(scanned).firstIndex(of: 10) {
            if let maximumRecordBytes, end - pending.startIndex > maximumRecordBytes {
                return oversizedBatch(frames: frames)
            }
            var frame = Data(pending[..<end])
            pending.removeSubrange(...end)
            scanned = 0
            if frame.last == 13 { frame.removeLast() }
            if !frame.isEmpty { frames.append(frame) }
        }
        if let maximumRecordBytes, pending.count > maximumRecordBytes {
            return oversizedBatch(frames: frames)
        }
        scanned = pending.count
        return Batch(frames: frames, failure: nil)
    }

    private mutating func oversizedBatch(frames: [Data]) -> Batch {
        exceededLimit = true
        pending = Data()
        scanned = 0
        return Batch(frames: frames, failure: .failure("Protocol record exceeds size limit"))
    }
}

/// Connects existing macOS stdio handles. The caller owns process launch, stderr
/// and process cleanup. Closing stdin lets the peer finish and close stdout.
public final class ACPStdioTransport: ACPTransport, @unchecked Sendable {
    public static let defaultMaximumRecordBytes = 16 * 1_024 * 1_024

    private let input: FileHandle
    private let output: FileHandle
    private let maximumRecordBytes: Int
    private let writeLock = NSLock()
    private var writeClosed = false
    private var writeFailure: ACPTransportFailure?

    public init(
        input: FileHandle, output: FileHandle, maximumRecordBytes: Int = ACPStdioTransport.defaultMaximumRecordBytes
    ) throws {
        self.input = input
        self.output = output
        self.maximumRecordBytes = maximumRecordBytes
        let descriptor = input.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0,
            fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
        else {
            throw JSONRPCConnectionError.failure("Cannot establish safe protocol writes")
        }
    }

    public func readFrames(deliver: ([Data]) throws -> Void) throws {
        var framer = JSONLFramer(maximumRecordBytes: maximumRecordBytes)
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            var size: Int
            repeat {
                size = buffer.withUnsafeMutableBytes {
                    Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count)
                }
            } while size < 0 && errno == EINTR
            guard size >= 0 else { throw ACPTransportFailure.readFailed }
            if size == 0 { break }
            let batch = framer.feed(Data(buffer.prefix(size)))
            if !batch.frames.isEmpty { try deliver(batch.frames) }
            if let failure = batch.failure { throw failure }
        }
        if !framer.pending.isEmpty {
            throw JSONRPCConnectionError.failure("Incomplete protocol record at EOF")
        }
    }

    public func write(_ frame: Data, admitting gate: ACPWriteGate?, isEnding: () -> Bool) throws {
        try write(frame, admitting: gate, isEnding: isEnding, validate: {})
    }

    /// Runs transport-specific liveness checks under the same lock as the write.
    public func write(
        _ frame: Data, admitting gate: ACPWriteGate?, isEnding: () -> Bool,
        validate: () throws -> Void
    ) throws {
        let firstByteGate: ACPFirstByteGate? = gate.map { gate in
            { write in try gate { _ = try write { try $0() } } }
        }
        try write(frame, observingFirstByte: firstByteGate, isEnding: isEnding, validate: validate)
    }

    public func write(_ frame: Data, observingFirstByte gate: @escaping ACPFirstByteGate, isEnding: () -> Bool) throws {
        try write(frame, observingFirstByte: gate, isEnding: isEnding, validate: {})
    }

    public func write(
        _ frame: Data, observingFirstByte gate: ACPFirstByteGate?, isEnding: () -> Bool,
        validate: () throws -> Void
    ) throws {
        try writeLock.withLock {
            if writeClosed || isEnding() {
                try gate?({ _ in false })
                throw JSONRPCConnectionError.failure("Connection is closing")
            }
            if let writeFailure { throw writeFailure }
            try validate()
            var bytes = frame
            bytes.append(10)
            let descriptor = input.fileDescriptor
            let deadline = ContinuousClock.now + .seconds(5)
            try bytes.withUnsafeBytes { buffer in
                guard let address = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    guard !isEnding() else {
                        if offset == 0 { try gate?({ _ in false }) }
                        throw JSONRPCConnectionError.failure("Connection is closing")
                    }
                    var count = 0
                    var writeError: Int32 = 0
                    let write = {
                        count = Darwin.write(descriptor, address.advanced(by: offset), buffer.count - offset)
                        if count < 0 { writeError = errno }
                        return count > 0
                    }
                    if offset == 0, let gate {
                        try gate { try $0(write) }
                    } else {
                        _ = write()
                    }
                    if count > 0 { offset += count; continue }
                    if ContinuousClock.now >= deadline {
                        writeFailure = .writeTimedOut
                        throw ACPTransportFailure.writeTimedOut
                    }
                    if writeError == EINTR { continue }
                    guard writeError == EAGAIN || writeError == EWOULDBLOCK else {
                        writeFailure = .writeFailed
                        throw ACPTransportFailure.writeFailed
                    }
                    var writable = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&writable, 1, 50)
                }
            }
        }
    }

    public func close() {
        writeLock.withLock {
            guard !writeClosed else { return }
            writeClosed = true
            try? input.close()
        }
    }
}
