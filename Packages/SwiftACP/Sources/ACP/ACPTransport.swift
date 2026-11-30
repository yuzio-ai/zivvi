import Darwin
import Foundation

/// Runs the first nonblocking write attempt inside the caller's admission check.
public typealias ACPWriteGate = (() throws -> Void) throws -> Void

/// A bidirectional message transport. Frames contain one JSON object without a delimiter.
/// The connection supplies one dedicated reader. Delivery is synchronous so a full
/// inbound queue backpressures the reader. Return at EOF and throw on failure.
/// Implementations must serialize writes and make close idempotent.
public protocol ACPTransport: Sendable {
    func readFrames(deliver: ([Data]) throws -> Void) throws
    func write(_ frame: Data, admitting gate: ACPWriteGate?, isEnding: () -> Bool) throws
    func close()
    func checkHealth() throws
}

extension ACPTransport {
    public func checkHealth() throws {}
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
    public private(set) var pending = Data()
    private var scanned = 0
    private let maximumRecordBytes: Int?

    public init(maximumRecordBytes: Int? = nil) {
        self.maximumRecordBytes = maximumRecordBytes
    }

    public mutating func feed(_ bytes: Data) throws -> [Data] {
        pending.append(bytes)
        var frames: [Data] = []
        while let end = pending.dropFirst(scanned).firstIndex(of: 10) {
            try checkSize(pending.distance(from: pending.startIndex, to: end))
            var frame = Data(pending[..<end])
            pending.removeSubrange(...end)
            scanned = 0
            if frame.last == 13 { frame.removeLast() }
            if !frame.isEmpty { frames.append(frame) }
        }
        try checkSize(pending.count)
        scanned = pending.count
        return frames
    }

    private func checkSize(_ size: Int) throws {
        if let maximumRecordBytes, size > maximumRecordBytes {
            throw JSONRPCConnectionError.failure("Protocol record exceeds size limit")
        }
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

    public init(input: FileHandle, output: FileHandle, maximumRecordBytes: Int = ACPStdioTransport.defaultMaximumRecordBytes) throws {
        self.input = input
        self.output = output
        self.maximumRecordBytes = maximumRecordBytes
        let descriptor = input.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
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
            let frames = try framer.feed(Data(buffer.prefix(size)))
            if !frames.isEmpty { try deliver(frames) }
        }
        if !framer.pending.isEmpty {
            throw JSONRPCConnectionError.failure("Incomplete protocol record at EOF")
        }
    }

    public func write(_ frame: Data, admitting gate: ACPWriteGate?, isEnding: () -> Bool) throws {
        try write(frame, admitting: gate, isEnding: isEnding, validate: {})
    }

    /// Runs transport-specific liveness checks under the same lock as the write.
    public func write(_ frame: Data, admitting gate: ACPWriteGate?, isEnding: () -> Bool,
                      validate: () throws -> Void) throws {
        try writeLock.withLock {
            if writeClosed || isEnding() {
                try gate?({})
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
                        if offset == 0 { try gate?({}) }
                        throw JSONRPCConnectionError.failure("Connection is closing")
                    }
                    var count = 0
                    var writeError: Int32 = 0
                    let write = {
                        count = Darwin.write(descriptor, address.advanced(by: offset), buffer.count - offset)
                        if count < 0 { writeError = errno }
                    }
                    if offset == 0, let gate { try gate(write) }
                    else { write() }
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
