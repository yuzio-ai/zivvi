import Darwin
import Foundation
import OrchestrationCore
@testable import WorkspacePersistence

/// Run in separate processes so abrupt exit skips rollback, deinit and actor cleanup.
@main struct TaskCrashProbe {
    static func main() async throws {
        let command = CommandLine.arguments[1]
        let url = URL(fileURLWithPath: CommandLine.arguments[2])
        let store = try SwiftDataWorkspaceStore(url: url)
        let request = WorkTaskFixtures.requests(parallel: false)[0]
        let access = WorkAccess(userIn: request.target.projectID)
        switch command {
        case "prepare":
            var snapshot = WorkspaceSnapshot()
            snapshot.revision = 1
            snapshot.projects = [.init(id: access.projectID, path: url.deletingLastPathComponent().path)]
            try await store.save(snapshot)
        case "before", "after":
            await store.setTaskCheckpoint { boundary in
                if (command == "before" && boundary == .beforeSave) || (command == "after" && boundary == .afterSave) {
                    _exit(73)
                }
            }
            _ = await store.submit(request, access: access)
            throw CocoaError(.coderInvalidValue)
        case "empty", "recover":
            let receipt = try await store.receipt(for: request.operationID, target: request.target, access: access)
            let task = try await store.task(request.target, access: access)
            if command == "empty" {
                guard receipt == nil, task == nil else { throw CocoaError(.coderInvalidValue) }
            } else {
                guard let receipt, task?.revision == 1, task?.changes.count == 1,
                      await store.submit(request, access: access) == .committed(receipt) else {
                    throw CocoaError(.coderInvalidValue)
                }
            }
        default: throw CocoaError(.coderInvalidValue)
        }
    }
}
