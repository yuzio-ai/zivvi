import Foundation
import XCTest

extension XCTestCase {
    /// SwiftData can keep SQLite/WAL handles alive past the lexical lifetime of a test.
    /// In an isolated run the parent process owns cleanup after the test host exits.
    func makeStoreFixtureDirectory() throws -> URL {
        let files = FileManager.default
        var parent = files.temporaryDirectory
        var parentOwnsCleanup = false
        if let url = Bundle.main.url(forResource: "DiagnosticsConfiguration", withExtension: "json") {
            let config = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
            if let path = config["test-store-root"] {
                parent = URL(fileURLWithPath: path, isDirectory: true)
                parentOwnsCleanup = true
            }
        }
        let directory = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !parentOwnsCleanup {
            addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        }
        return directory.resolvingSymlinksInPath()
    }
}
