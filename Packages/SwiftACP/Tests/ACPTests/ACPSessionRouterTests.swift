import ACP
import Foundation
import XCTest

final class ACPSessionRouterTests: XCTestCase {
    func testRoutesByExactSessionAndRequestIDsAndPreservesOtherSessionOnDetach() throws {
        var router = ACPSessionRouter<Int>()
        let a = "caf\u{e9}"
        let b = "cafe\u{301}"
        _ = try router.bind(1, sessionID: a, newlyCreated: true)
        _ = try router.bind(2, sessionID: b, newlyCreated: true)
        router.link(.int(1), owner: 1)
        router.link(.string("1"), owner: 2)
        try assertOwner(router.route(update(a)), 1)
        try assertOwner(router.route(update(b)), 2)
        try assertOwner(router.route(request(["requestId": 1])), 1)
        try assertOwner(router.route(request(["requestId": "1"])), 2)
        XCTAssertEqual(router.detach(1), [.int(1)])
        try assertOwner(router.route(update(b)), 2)
        try assertOwner(router.route(request(["requestId": "1"])), 2)
        guard case .unknownRequest(.string("agent")) = router.route(try request(["sessionId": a, "requestId": "1"]))
        else {
            return XCTFail("A detached session cannot fall through to a linked request")
        }
        XCTAssertThrowsError(try router.bind(3, sessionID: a, newlyCreated: true))
    }

    func testBuffersOnlyMatchingEarlyUpdatesWithinLimits() throws {
        var router = ACPSessionRouter<Int>()
        router.beginNewSession(for: 1)
        _ = router.route(try update("A", text: String(repeating: "x", count: 256 * 1024)))
        _ = router.route(try update("B"))
        for _ in 0..<65 {
            _ = router.route(try update("A"))
        }
        let delivered = try router.bind(1, sessionID: "A", newlyCreated: true)
        XCTAssertEqual(delivered.count, 63)
        XCTAssertTrue(delivered.allSatisfy { $0.params["sessionId"] as? String == "A" })
        XCTAssertFalse(router.isOpeningNewSession(for: 1))
        XCTAssertTrue(try router.bind(2, sessionID: "B", newlyCreated: true).isEmpty)
    }

    func testRoutesExplicitNullRequestIDWithoutTreatingMissingIDAsNull() throws {
        var router = ACPSessionRouter<Int>()
        router.link(.null, owner: 1)
        _ = try router.bind(2, sessionID: "", newlyCreated: true)
        try assertOwner(router.route(request(["requestId": NSNull()])), 1)
        try assertOwner(router.route(request(["sessionId": "", "requestId": NSNull()])), 2)
        guard case .unknownRequest(.string("agent")) = router.route(try request([:])) else {
            return XCTFail("Missing parent ID cannot be routed as null")
        }
    }

    func testDetachingAnOpeningOwnerClearsItsBufferedUpdates() throws {
        var router = ACPSessionRouter<Int>()
        router.beginNewSession(for: 1)
        _ = try router.route(update("same", text: "abandoned"))
        _ = router.detach(1)
        XCTAssertFalse(router.isOpeningNewSession(for: 1))

        router.beginNewSession(for: 2)
        let delivered = try router.bind(2, sessionID: "same", newlyCreated: true)
        XCTAssertTrue(delivered.isEmpty)
    }

    func testRestartingAnOpeningAttemptKeepsOnlyItsOwnUpdates() throws {
        var router = ACPSessionRouter<Int>()
        router.beginNewSession(for: 1)
        _ = try router.route(update("same", text: "previous"))
        router.beginNewSession(for: 1)
        _ = try router.route(update("same", text: "current"))

        let delivered = try router.bind(1, sessionID: "same", newlyCreated: true)
        XCTAssertEqual(delivered.compactMap { ($0.params["update"] as? JSONRecord)?["text"] as? String }, ["current"])
    }

    private func update(_ id: String, text: String = "") throws -> JSONRPCInboundMessage {
        let frame = try JSONRPCWireFrame.classify([
            "jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": id, "update": ["text": text]],
        ])
        guard case .notification(let notification) = frame else { throw TestFailure.badFrame }
        return .notification(notification)
    }

    private func request(_ params: JSONRecord) throws -> JSONRPCInboundMessage {
        let frame = try JSONRPCWireFrame.classify([
            "jsonrpc": "2.0", "id": "agent", "method": "elicitation/create", "params": params,
        ])
        guard case .request(let request) = frame else { throw TestFailure.badFrame }
        return .request(request)
    }

    private func assertOwner(
        _ route: ACPSessionRouter<Int>.Destination, _ owner: Int,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case .owner(let actual) = route else {
            return XCTFail("Expected a routed owner", file: file, line: line)
        }
        XCTAssertEqual(actual, owner, file: file, line: line)
    }

    private enum TestFailure: Error { case badFrame }
}
