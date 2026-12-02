import Foundation
import XCTest
import AgentRuntimeCore
import OrchestrationCore
@testable import Zivvi

final class ACPComposerControlsTests: XCTestCase {
    func testCompletionReplacesOnlyLeadingCommandAndFiltersByCaretPrefix() throws {
        let draft = "/stale arguments\n第二行"
        let context = try XCTUnwrap(ComposerSlashContext(text: draft, selection: NSRange(location: 3, length: 0)))
        let commands = [
            RuntimeSlashCommand(name: "status", description: "Status"),
            RuntimeSlashCommand(name: "test", description: "Run tests"),
        ]
        XCTAssertEqual(context.matches(commands).map(\.name), ["status"])
        let replacement = try XCTUnwrap(context.replacement(for: "status", in: draft))
        XCTAssertEqual((draft as NSString).replacingCharacters(in: replacement.range, with: replacement.text),
                       "/status arguments\n第二行")
        XCTAssertNil(context.replacement(for: "status", in: "/stale-old arguments"))
        XCTAssertNil(ComposerSlashContext(text: draft, selection: NSRange(location: 9, length: 0)))
        XCTAssertNil(ComposerSlashContext(text: "text /status", selection: NSRange(location: 8, length: 0)))
        XCTAssertNil(ComposerSlashContext(text: "/status", selection: NSRange(location: 1, length: 2)))
    }

    func testBrowserOpeningFailureAllowsRetryAndLateCallbacksAreIgnored() {
        var attempt = ACPElicitationURLAttempt()
        let first = attempt.begin()
        XCTAssertTrue(attempt.locked)
        XCTAssertFalse(attempt.finish(first, opened: false))
        XCTAssertTrue(attempt.failed)
        XCTAssertFalse(attempt.locked)

        let retry = attempt.begin()
        XCTAssertFalse(attempt.failed)
        XCTAssertFalse(attempt.finish(first, opened: true))
        XCTAssertTrue(attempt.finish(retry, opened: true))
        XCTAssertFalse(attempt.finish(retry, opened: true))
        XCTAssertTrue(attempt.locked)

        let dismissed = attempt.begin()
        attempt.invalidate()
        XCTAssertFalse(attempt.finish(dismissed, opened: true))
    }

    func testPatternValidationHasBudgetAndCanBeDeferredByTheEditor() {
        let field = RuntimeElicitationField(name: "value", title: "Value", kind: .string, required: true,
                                           pattern: "^(a+)+$")
        XCTAssertTrue(field.accepts(.string("aaaa")))
        let value = RuntimeElicitationValue.string(String(repeating: "a", count: 256) + "!")
        XCTAssertTrue(field.accepts(value, includingPattern: false))
        XCTAssertFalse(field.accepts(value))
    }

    @MainActor
    func testLateChildUpdatesCannotRestoreActivityAfterDisconnect() async throws {
        let runtime = FakeRuntime()
        let controller = SessionController()
        await controller.connect(runtime)
        let root = try XCTUnwrap(controller.session?.id)
        func snapshot(_ state: String, stopReason: String? = nil) -> RuntimeSubagent {
            .init(sessionID: "child", parentID: root, title: nil, detail: nil, state: state,
                  stopReason: stopReason, error: nil, canCancel: true, history: [],
                  legacyPlan: [], plans: [], booleanOptions: [], selectOptions: [], usage: nil,
                  workingDirectory: nil)
        }
        controller.receive(.init(instanceID: runtime.instanceID, event: .subagentUpdated(snapshot("running"))))
        XCTAssertEqual(controller.subagents.first?.canCancel, true)
        controller.receive(.init(instanceID: runtime.instanceID, event: .disconnected(cleanupConfirmed: true)))
        controller.receive(.init(instanceID: runtime.instanceID, event: .subagentUpdated(snapshot("running"))))
        XCTAssertNil(controller.subagents.first?.state)
        XCTAssertEqual(controller.subagents.first?.canCancel, false)
        controller.receive(.init(instanceID: runtime.instanceID,
                                 event: .subagentUpdated(snapshot("idle", stopReason: "completed"))))
        XCTAssertEqual(controller.subagents.first?.stopReason, "completed")
        XCTAssertEqual(controller.subagents.first?.canCancel, false)
        _ = await controller.disconnect(force: true)
    }
}
