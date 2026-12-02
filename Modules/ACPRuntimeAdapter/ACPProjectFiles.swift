import Darwin
import Foundation

/// Descriptor-relative operations keep the project boundary intact even when a
/// path component is changed to a symbolic link during an operation.
struct ACPProjectFiles: Sendable, Equatable {
    static let maximumBytes = 4 * 1_024 * 1_024
    let root: String
    let declaredRoot: String

    init(workspace: URL) {
        declaredRoot = workspace.standardizedFileURL.path
        if let resolved = realpath(declaredRoot, nil) {
            root = String(cString: resolved)
            free(resolved)
        } else {
            root = declaredRoot
        }
    }

    init(approvedRoot: String) {
        root = approvedRoot
        declaredRoot = approvedRoot
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.root.utf8.elementsEqual(rhs.root.utf8) && lhs.declaredRoot.utf8.elementsEqual(rhs.declaredRoot.utf8)
    }

    func matchingPrefixLength(_ path: String, directory: Bool = false) -> Int? {
        if directory {
            if path.utf8.elementsEqual(declaredRoot.utf8) || path.utf8.elementsEqual(root.utf8) {
                return path.utf8.count
            }
        }
        guard (try? relativeComponents(path)) != nil else { return nil }
        return matchingPrefix(path)?.utf8.count
    }

    func authorizesResolvedDirectory(_ path: String) -> Bool {
        rootIsCurrent() && containsResolvedDirectory(path)
    }

    struct TargetIdentity: Equatable {
        let path: Data
        let parentDevice: dev_t
        let parentInode: ino_t
        let fileDevice: dev_t?
        let fileInode: ino_t?
        let mode: mode_t?
    }

    struct WriteApproval {
        let identity: TargetIdentity
        let contents: Data?
    }

    enum WriteExpectation {
        case identity(TargetIdentity)
        case approval(WriteApproval)

        var identity: TargetIdentity {
            switch self {
            case .identity(let identity): identity
            case .approval(let approval): approval.identity
            }
        }
    }

    /// The descriptor is valid only within withTarget. All checks and I/O use that same directory.
    struct Target {
        fileprivate let directory: Int32
        fileprivate let name: String
        fileprivate let origin: ACPProjectFiles

        func identity() throws -> TargetIdentity {
            let path = try resolvedPath()
            var parent = stat()
            guard fstat(directory, &parent) == 0 else { throw Failure.fileUnavailable }
            let existing = try fileStatus()
            return .init(path: Data(path.utf8), parentDevice: parent.st_dev, parentInode: parent.st_ino,
                         fileDevice: existing?.st_dev, fileInode: existing?.st_ino, mode: existing?.st_mode)
        }

        func resolvedPath() throws -> String {
            guard origin.rootIsCurrent(), let path = ACPProjectFiles.directoryPath(directory),
                  origin.containsResolvedDirectory(path) else { throw Failure.outsideWorkspace }
            return (path == "/" ? "/" : path + "/") + name
        }

        private func fileStatus() throws -> stat? {
            var info = stat()
            if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.fileUnavailable }
                return info
            }
            guard errno == ENOENT else { throw Failure.fileUnavailable }
            return nil
        }

        private func readBytes(expected: TargetIdentity? = nil) throws -> Data {
            let file = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { throw Failure.fileUnavailable }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size <= ACPProjectFiles.maximumBytes else { throw Failure.fileUnavailable }
            if let expected {
                guard info.st_dev == expected.fileDevice, info.st_ino == expected.fileInode,
                      info.st_mode == expected.mode else { throw Failure.approvalStale }
            }
            let contents = try handle.read(upToCount: ACPProjectFiles.maximumBytes + 1)
            let data = contents ?? Data()
            guard data.count <= ACPProjectFiles.maximumBytes, contents != nil || info.st_size == 0 else {
                throw Failure.fileUnavailable
            }
            if expected != nil {
                var afterRead = stat()
                guard fstat(file, &afterRead) == 0, data.count == info.st_size, info.st_size == afterRead.st_size,
                      info.st_mtimespec.tv_sec == afterRead.st_mtimespec.tv_sec,
                      info.st_mtimespec.tv_nsec == afterRead.st_mtimespec.tv_nsec,
                      info.st_ctimespec.tv_sec == afterRead.st_ctimespec.tv_sec,
                      info.st_ctimespec.tv_nsec == afterRead.st_ctimespec.tv_nsec else { throw Failure.approvalStale }
            }
            return data
        }

        func read(line: Int?, limit: Int?) throws -> String {
            let data = try readBytes()
            guard let content = String(data: data, encoding: .utf8) else { throw Failure.fileUnavailable }
            if limit == 0 { return "" }
            guard line != nil || limit != nil else { return content }
            // Splitting bytes preserves CRLF, the original final newline and blank lines.
            var result = Data()
            var number = 1
            let first = line ?? 1
            var remaining = limit ?? Int.max
            var start = data.startIndex
            for index in data.indices where data[index] == 10 {
                if number >= first && remaining > 0 {
                    result.append(data[start...index])
                    remaining -= 1
                }
                if remaining == 0 { break }
                number += 1
                start = index + 1
            }
            if remaining > 0 && number >= first && start < data.endIndex {
                result.append(data[start...])
            }
            return String(decoding: result, as: UTF8.self)
        }

        func writeApproval(expected identity: TargetIdentity) throws -> WriteApproval {
            guard try self.identity() == identity else { throw Failure.approvalStale }
            let contents = try identity.fileInode.map { _ in try readBytes(expected: identity) }
            guard try self.identity() == identity else { throw Failure.approvalStale }
            return .init(identity: identity, contents: contents)
        }

        private func checkWriteExpectation(_ expected: WriteExpectation) throws {
            switch expected {
            case .identity(let identity):
                guard try self.identity() == identity else { throw Failure.fileUnavailable }
            case .approval(let approval):
                do {
                    let current = try writeApproval(expected: approval.identity)
                    guard current.contents == approval.contents else { throw Failure.approvalStale }
                } catch {
                    throw Failure.approvalStale
                }
            }
        }

        func requiresConfirmation(roots: [ACPProjectFiles]) throws -> Bool {
            let path = try resolvedPath()
            let base = name.lowercased()
            let executableNames: Set<String> = ["agents.md", "claude.md", "gemini.md", "makefile",
                "dockerfile", "package.json", "deno.json", "pyproject.toml", "cargo.toml", "package.swift",
                "justfile", "rakefile", "gemfile", "build.gradle", "settings.gradle", "pom.xml", "cmakelists.txt"]
            let executableExtensions: Set<String> = ["sh", "bash", "zsh", "fish", "command", "bat", "ps1",
                "xcconfig", "pbxproj", "xcscheme", "entitlements"]
            let info = try fileStatus()
            return roots.contains { root in
                guard let components = root.resolvedComponents(path) else { return false }
                return components.map { $0.lowercased() }.contains {
                    $0.hasPrefix(".") || ["scripts", "hooks", "skills"].contains($0)
                }
            } || executableNames.contains(base) || executableExtensions.contains(URL(fileURLWithPath: base).pathExtension)
                || (info.map { $0.st_mode & 0o111 != 0 } ?? false)
        }

        func write(_ content: String, expected: WriteExpectation, validate: () throws -> Void) throws {
            guard content.utf8.count <= ACPProjectFiles.maximumBytes else { throw Failure.fileUnavailable }
            try checkWriteExpectation(expected)
            let temp = ".zivvi-acp-\(UUID().uuidString)"
            let fd = openat(directory, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure.fileUnavailable }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer {
                try? handle.close()
                _ = unlinkat(directory, temp, 0)
            }
            try handle.write(contentsOf: Data(content.utf8))
            if let mode = expected.identity.mode, fchmod(fd, mode & 0o777) != 0 { throw Failure.fileUnavailable }
            try handle.close()
            try validate()
            // Recheck the approved bytes immediately before replacing the destination.
            try checkWriteExpectation(expected)
            guard renameat(directory, temp, directory, name) == 0 else { throw Failure.fileUnavailable }
        }
    }

    func read(_ path: String, line: Int?, limit: Int?) throws -> String {
        try withTarget(path) { try $0.read(line: line, limit: limit) }
    }

    func containsResolvedFile(_ path: String) -> Bool {
        rootIsCurrent() && resolvedComponents(path) != nil
    }

    func containsResolvedDirectory(_ path: String) -> Bool {
        path.utf8.elementsEqual(root.utf8) || resolvedComponents(path) != nil
    }

    private func resolvedComponents(_ path: String) -> [String]? {
        let prefix = root == "/" ? "/" : root + "/"
        guard path.utf8.starts(with: prefix.utf8) else { return nil }
        return String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self).split(separator: "/").map(String.init)
    }

    func workingDirectory(_ path: String?) throws -> URL {
        try withWorkingDirectory(path) { _, resolved in
            URL(fileURLWithPath: resolved, isDirectory: true)
        }
    }

    func withWorkingDirectory<T>(_ path: String?, _ operation: (Int32, String) throws -> T) throws -> T {
        let path = path ?? declaredRoot
        let components = path.utf8.elementsEqual(root.utf8) || path.utf8.elementsEqual(declaredRoot.utf8)
            ? [] : try relativeComponents(path)
        return try withDirectory(components) { descriptor, resolved in
            let expected = components.isEmpty ? root : (root == "/" ? "/" : root + "/") + components.joined(separator: "/")
            guard resolved.utf8.elementsEqual(expected.utf8) else { throw Failure.outsideWorkspace }
            return try operation(descriptor, resolved)
        }
    }

    private func relativeComponents(_ path: String) throws -> [String] {
        guard !path.utf8.contains(0), let prefix = matchingPrefix(path) else {
            throw Failure.outsideWorkspace
        }
        let components = String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self).split(separator: "/").map(String.init)
        guard !components.isEmpty, !components.contains("."), !components.contains("..") else {
            throw Failure.outsideWorkspace
        }
        return components
    }

    private func matchingPrefix(_ path: String) -> String? {
        [root, declaredRoot].map { $0 == "/" ? "/" : $0 + "/" }
            .filter { path.utf8.starts(with: $0.utf8) }
            .max { $0.utf8.count < $1.utf8.count }
    }

    private func rootIsCurrent() -> Bool {
        guard let resolved = realpath(declaredRoot, nil) else { return false }
        defer { free(resolved) }
        return String(cString: resolved).utf8.elementsEqual(root.utf8)
    }

    func withTarget<T>(_ path: String, _ operation: (Target) throws -> T) throws -> T {
        let components = try relativeComponents(path)
        guard let name = components.last else { throw Failure.outsideWorkspace }
        return try withDirectory(Array(components.dropLast())) { directory, _ in
            try operation(Target(directory: directory, name: name, origin: self))
        }
    }

    private func withDirectory<T>(_ components: [String], _ operation: (Int32, String) throws -> T) throws -> T {
        guard rootIsCurrent() else { throw Failure.outsideWorkspace }
        var current = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else { throw Failure.outsideWorkspace }
        defer { close(current) }
        for component in components {
            let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw Failure.outsideWorkspace }
            close(current)
            current = next
        }
        guard let resolved = Self.directoryPath(current), authorizesResolvedDirectory(resolved) else {
            throw Failure.outsideWorkspace
        }
        return try operation(current, resolved)
    }

    static func directoryPath(_ descriptor: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let status = buffer.withUnsafeMutableBufferPointer { fcntl(descriptor, F_GETPATH, UnsafeMutableRawPointer($0.baseAddress!)) }
        guard status == 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(validatingCString: $0.baseAddress!) }
    }

    enum Failure: Error {
        case outsideWorkspace, fileUnavailable, confirmationRequired, approvalStale
    }
}
