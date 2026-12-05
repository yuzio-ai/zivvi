import AgentRuntimeCore
import Foundation
@testable import OrchestrationCore
import WorkspacePersistence
import XCTest

final class CanonicalHistoryStoreTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let url: URL
        let segment: HistorySegment
        let store: SwiftDataWorkspaceStore
        var snapshot: WorkspaceSnapshot

        init() async throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            url = root.appendingPathComponent("workspace.store")
            store = try SwiftDataWorkspaceStore(url: url)
            let project = ProjectRecord(path: root.path)
            let session = SessionReference(projectID: project.id, runtimeID: "acp:test")
            segment = session.historySegments.first!
            snapshot = WorkspaceSnapshot()
            snapshot.projects = [project]
            snapshot.sessions = [session]
            snapshot.revision = 1
            try await store.save(snapshot)
        }

        func write(_ rows: [HistoryWrite], child: String? = nil, replay: Bool = false) async throws {
            try await store.commitHistory(.init(segment: segment, runtimeID: "acp:test", remoteSessionID: "root",
                                                child: child.map { .init(id: $0, parentID: "root", title: nil) },
                                                messages: rows, replay: replay))
        }


    }

    private func row(_ source: String, _ text: String, anonymous: Bool = false) -> HistoryWrite {
        .init(sourceID: source, item: .init(id: source, kind: .assistant, text: text), anonymousReplay: anonymous)
    }

    func testScopedOpaqueIDsAndColdOfflineReferences() async throws {
        let f = try await Fixture()
        addTeardownBlock { [root = f.root] in try FileManager.default.removeItem(at: root) }
        let nfc = "\u{00e9}", nfd = "e\u{0301}"
        try await f.write([row(nfc, "one"), row(nfd, "two")])
        try await f.write([row(nfc, "child one")], child: nfc)
        try await f.write([row(nfc, "child two")], child: nfd)
        let reopened = try SwiftDataWorkspaceStore(url: f.url)
        let children = try await reopened.historyChildren(f.segment)
        XCTAssertEqual(children.count, 2)
        XCTAssertNotEqual(children[0].id, children[1].id)
        let root = try await reopened.historyPage(f.segment, childID: nil, after: nil, limit: 10)
        XCTAssertEqual(root.messages.map(\.item.text), ["one", "two"])
        for child in children {
            let page = try await reopened.historyPage(f.segment, childID: child.id, after: nil, limit: 1)
            let item = try XCTUnwrap(page.messages.first)
            let located = try await reopened.historyMessage(item.reference)
            XCTAssertEqual(located?.reference, item.reference)
            let wrongScope = try await reopened.historyMessage(.init(segment: f.segment, childID: nil, messageID: item.reference.messageID))
            XCTAssertNil(wrongScope)
        }
    }

    @MainActor func testToolDetailsReadFullOutputForExactlyTheSelectedRootOrChild() async throws {
        let f = try await Fixture()
        addTeardownBlock { [root = f.root] in try FileManager.default.removeItem(at: root) }
        func write(_ text: String, upstreamTruncated: Bool) -> HistoryWrite {
            var tool = RuntimeTool(id: "shared", name: "read", output: "preview", state: .completed, truncated: true)
            tool.receivedOutput = .init(text: text, truncated: upstreamTruncated)
            return .init(sourceID: HistoryWrite.toolSourceID(tool.id), item: .init(id: "tool", kind: .tool, tool: tool))
        }
        try await f.write([write("root output", upstreamTruncated: false)])
        try await f.write([write("child output", upstreamTruncated: true)], child: "child")
        let workspace = WorkspaceController(store: f.store) { _, _ in
            XCTFail("Reading a saved tool must not start the runtime")
            return FakeRuntime()
        }
        await workspace.start()
        await workspace.select(f.segment.sessionID)
        let view = try XCTUnwrap(workspace.viewed)
        let row = try XCTUnwrap(view.controller.transcript.first)
        let child = try XCTUnwrap(view.controller.subagents.first)
        let item = try XCTUnwrap(child.history.first)
        XCTAssertNil(row.tool?.receivedOutput)
        XCTAssertNil(item.tool?.receivedOutput)
        let rootLocation = try XCTUnwrap(workspace.toolLocation(for: row, in: view.id))
        let childLocation = try XCTUnwrap(workspace.childToolLocation(for: item, child: child, in: view.id))
        let rootOutput = try await workspace.savedToolOutput(at: rootLocation)
        let childOutput = try await workspace.savedToolOutput(at: childLocation)
        XCTAssertEqual(rootOutput, .init(text: "root output", truncated: false))
        XCTAssertEqual(childOutput, .init(text: "child output", truncated: true))
        let liveSource = RuntimeHistoryTool(segment: f.segment, runtimeID: "acp:test", remoteSessionID: "root",
                                            childID: "child", toolID: "shared")
        let live = try await f.store.historyTool(liveSource)
        XCTAssertEqual(live?.item.tool?.historicalOutput, childOutput)
        let other = RuntimeHistoryTool(segment: f.segment, runtimeID: "acp:test", remoteSessionID: "other",
                                       childID: "child", toolID: "shared")
        let wrong = try await f.store.historyTool(other)
        XCTAssertNil(wrong)
    }

    func testIncrementalAppendPagingAndStaleReplay() async throws {
        let f = try await Fixture()
        addTeardownBlock { [root = f.root] in try FileManager.default.removeItem(at: root) }
        for i in 0..<12 {
            try await f.write((0..<32).map { row("event-\(i*32+$0)", "body-\(i*32+$0)") })
        }
        let tail = try await f.store.historyTail(f.segment, childID: nil, before: nil, limit: 8)
        XCTAssertTrue(tail.hasMore)
        let end = try XCTUnwrap(tail.messages.last)
        for i in 0..<16 { try await f.write([row(end.sourceID, String(repeating: "x", count: i+1))]) }
        try await f.write([row(end.sourceID, "x"), row("position-2", "unknown", anonymous: true)], replay: true)
        let final = try await f.store.historyPage(f.segment, childID: nil, after: end.ordinal - 1, limit: 2)
        XCTAssertEqual(final.messages.map(\.reference), [end.reference])
        XCTAssertEqual(final.messages.first?.item.text, String(repeating: "x", count: 16))
        XCTAssertTrue(final.partial)
        XCTAssertFalse(final.hasMore)
        let completed = String(repeating: "x", count: 16) + " recovered"
        try await f.write([row(end.sourceID, completed)], replay: true)
        let restored = try await f.store.historyMessage(end.reference)
        XCTAssertEqual(restored?.item.text, completed)
        var tool = RuntimeTool(id: "tool", name: "read", output: "preview", truncated: true)
        tool.receivedOutput = .init(text: "preview A", truncated: false)
        func update(_ tool: RuntimeTool) -> HistoryWrite { .init(sourceID: "tool", item: .init(id: "tool", kind: .tool, tool: tool)) }
        try await f.write([update(tool)])
        tool.receivedOutput = .init(text: "preview B", truncated: false)
        try await f.write([update(tool)], replay: true)
        let conflict = try await f.store.historyTail(f.segment, childID: nil, before: nil, limit: 1)
        XCTAssertEqual(conflict.messages.first?.item.tool?.historicalOutput.text, "preview A")
        tool.receivedOutput = .init(text: "preview A — full result", truncated: false)
        try await f.write([update(tool)], replay: true)
        let extended = try await f.store.historyTail(f.segment, childID: nil, before: nil, limit: 1)
        XCTAssertEqual(extended.messages.first?.item.tool?.historicalOutput.text, "preview A — full result")
        let previous = try await f.store.historyTail(f.segment, childID: nil, before: tail.messages.first?.ordinal, limit: 32)
        XCTAssertEqual(previous.messages.last?.ordinal, 375)
    }

    func testLongHistoryTailAndSingleDirtyRowAtTwoScales() async throws {
        let f = try await Fixture()
        addTeardownBlock { [root = f.root] in try FileManager.default.removeItem(at: root) }
        let body = String(repeating: "x", count: 1024)
        let clock = ContinuousClock()
        func milliseconds(since start: ContinuousClock.Instant) -> Double {
            let parts = start.duration(to: clock.now).components
            return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
        }
        var initialAnchor: HistoryMessageReference?
        var inserted = 0
        for scale in [1_000, 10_000] {
            while inserted < scale {
                let end = min(inserted + 100, scale)
                try await f.write((inserted..<end).map { row("message-\($0)", body) })
                inserted = end
            }
            let reopened = try SwiftDataWorkspaceStore(url: f.url)
            let pageStart = clock.now
            let page = try await reopened.historyTail(f.segment, childID: nil, before: nil, limit: 120)
            let pageMS = milliseconds(since: pageStart)
            XCTAssertTrue(page.hasMore)
            XCTAssertEqual(page.messages.count, 120)
            XCTAssertEqual(page.messages.first?.ordinal, Int64(scale - 120))
            XCTAssertEqual(page.messages.last?.ordinal, Int64(scale - 1))
            let head = try await reopened.historyPage(f.segment, childID: nil, after: nil, limit: 1)
            let first = try XCTUnwrap(head.messages.first?.reference)
            if let initialAnchor { XCTAssertEqual(first, initialAnchor) }
            initialAnchor = first
            let last = try XCTUnwrap(page.messages.last)
            let changed = "changed-\(scale)"
            let writeStart = clock.now
            try await f.write([row(last.sourceID, changed)])
            let writeMS = milliseconds(since: writeStart)
            let located = try await reopened.historyMessage(last.reference)
            XCTAssertEqual(located?.item.text, changed)
            XCTAssertEqual(located?.ordinal, last.ordinal)
            let metadata = try await reopened.load()
            XCTAssertEqual(metadata.revision, f.snapshot.revision)
            let locateStart = clock.now
            let anchor = try await reopened.historyMessage(first)
            let locateMS = milliseconds(since: locateStart)
            XCTAssertEqual(anchor?.item.text, body)
            print(String(format: "ZIVVI_HISTORY_SCALE rows=%d tail=120 tail_ms=%.3f dirty=1 update_ms=%.3f exact_ms=%.3f revision=%lld",
                         scale, pageMS, writeMS, locateMS, metadata.revision))
        }
    }

    func testReplayGenerationAndTurnOnlyCheckpoints() async throws {
        let f = try await Fixture()
        addTeardownBlock { [root = f.root] in try FileManager.default.removeItem(at: root) }
        let generation = UUID()
        func anonymous(_ key: String, _ text: String, generation: UUID) -> HistoryWrite {
            .init(sourceID: key, item: .init(id: key, kind: .assistant, text: text),
                  anonymousReplay: true, observationID: generation)
        }
        try await f.write([anonymous("observation1", "a", generation: generation)], replay: true)
        try await f.write([anonymous("observation1", "ab", generation: generation),
                           anonymous("observation2", "next", generation: generation)], replay: true)
        try await f.write([anonymous("unknown-reconnect", "ab", generation: UUID())], replay: true)
        let page = try await f.store.historyPage(f.segment, childID: nil, after: nil, limit: 5)
        XCTAssertEqual(page.messages.map(\.item.text), ["ab", "next"])
        XCTAssertTrue(page.partial)
        var record = RecordedTurnRecord(status: .running)
        try await f.store.commitHistory(.init(segment: f.segment, runtimeID: "acp:test", remoteSessionID: "root", turns: [record]))
        record.status = .completed
        try await f.store.commitHistory(.init(segment: f.segment, runtimeID: "acp:test", remoteSessionID: "root", turns: [record]))
        let turns = try await f.store.historyTurns(f.segment, childID: nil, after: nil, limit: 1)
        XCTAssertEqual(turns.map(\.record), [record])
    }

    func testProjectReferenceAndMissingUpload() async throws {
        let f = try await Fixture()
        addTeardownBlock { [root = f.root] in try FileManager.default.removeItem(at: root) }
        let file = f.root.appending(path: "readme.md")
        let absent = f.root.deletingLastPathComponent().appending(path: UUID().uuidString)
        try Data("project".utf8).write(to: file)
        let item = HistoryItem(id: "user", kind: .user)
        try await f.write([.init(sourceID: "user", item: item, files: [file, absent], projectDirectory: f.root,
                                 submissionID: UUID())])
        try FileManager.default.removeItem(at: file)
        let page = try await f.store.historyPage(f.segment, childID: nil, after: nil, limit: 1)
        let saved = try XCTUnwrap(page.messages.first)
        XCTAssertEqual(saved.files.map(\.path), [file.resolvingSymlinksInPath().path])
        XCTAssertEqual(Set(saved.missingFiles.map(\.lastPathComponent)), [file.lastPathComponent, absent.lastPathComponent])
    }

    func testHandoffSettlementIsAtomicWithMetadataAndSurvivesLateRows() async throws {
        let f = try await Fixture()
        addTeardownBlock { [root = f.root] in try FileManager.default.removeItem(at: root) }
        var metadata = f.snapshot
        let rejected = UUID(), accepted = UUID()
        func uncertain(_ id: UUID) -> HistoryWrite {
            .init(sourceID: id.uuidString, item: .init(id: id.uuidString, kind: .user, text: "sent"),
                  submissionID: id, delivery: .unknown)
        }
        try await f.write([uncertain(rejected)])
        metadata.sessions[0].handoff = .init(id: UUID(), source: UUID(), sourceAgent: "other", targetAgent: "test",
                                             coverage: .partial, context: "")
        metadata.sessions[0].handoff?.lastRejectedSubmissionID = rejected
        metadata.sessions[0].handoff?.firstSubmissionID = accepted
        metadata.sessions[0].handoff?.delivered = true
        do { try await f.store.save(metadata); XCTFail("Stale revision accepted") } catch {}
        let before = try await f.store.historyPage(f.segment, childID: nil, after: nil, limit: 2)
        XCTAssertEqual(before.messages.first?.delivery, .unknown)
        metadata.revision += 1
        try await f.store.save(metadata)
        try await f.write([uncertain(accepted)])
        let reopened = try SwiftDataWorkspaceStore(url: f.url)
        let page = try await reopened.historyPage(f.segment, childID: nil, after: nil, limit: 2)
        XCTAssertEqual(page.messages.compactMap(\.delivery), [.rejected, .accepted])
        let anchored = try await reopened.historyMessage(before.messages[0].reference)
        XCTAssertEqual(anchored?.delivery, .rejected)
    }

    func testInterruptedTurnMakesColdReadPartial() async throws {
        let f = try await Fixture()
        addTeardownBlock { [root = f.root] in try FileManager.default.removeItem(at: root) }
        var turn = RecordedTurnRecord(status: .running)
        try await f.write([row("partial", "received so far")])
        try await f.store.commitHistory(.init(segment: f.segment, runtimeID: "acp:test", remoteSessionID: "root", turns: [turn]))
        let reopened = try SwiftDataWorkspaceStore(url: f.url)
        let interrupted = try await reopened.historyTail(f.segment, childID: nil, before: nil, limit: 10)
        XCTAssertTrue(interrupted.partial)
        turn.status = .completed
        try await f.store.commitHistory(.init(segment: f.segment, runtimeID: "acp:test", remoteSessionID: "root", turns: [turn]))
        let settled = try await reopened.historyTail(f.segment, childID: nil, before: nil, limit: 10)
        XCTAssertFalse(settled.partial)
        let located = try await reopened.historyTurn(.init(segment: f.segment, turnID: turn.id))
        XCTAssertEqual(located?.record.status, .completed)
        let other = try await reopened.historyTurn(.init(segment: f.segment, childID: UUID(), turnID: turn.id))
        XCTAssertNil(other)
    }

    func testArchiveAndRemoteDeletionRevokeWritesAndRetainLocalHistory() async throws {
        let f = try await Fixture()
        addTeardownBlock { [root = f.root] in try FileManager.default.removeItem(at: root) }
        try await f.write([row("one", "kept")])
        var metadata = f.snapshot
        metadata.revision += 1
        metadata.sessions[0].archivedAt = .now
        try await f.store.save(metadata)
        let stale = try SwiftDataWorkspaceStore(url: f.url)
        do {
            try await stale.commitHistory(.init(segment: f.segment, runtimeID: "acp:test", remoteSessionID: "root",
                                                messages: [row("two", "archived")]))
            XCTFail("Archived segment accepted a write")
        } catch {}
        metadata.revision += 1
        metadata.sessions[0].archivedAt = nil
        metadata.sessions[0].remoteHistoryDeleted = true
        try await f.store.save(metadata)
        do { try await f.write([row("three", "deleted remote")]); XCTFail("Deleted remote accepted a write") }
        catch {}
        let visible = try await stale.historyPage(f.segment, childID: nil, after: nil, limit: 3)
        XCTAssertEqual(visible.messages.map(\.item.text), ["kept"])
    }

    func testFailedBatchRollsBackAndOrphanCopiesAreReclaimed() async throws {
        let f = try await Fixture()
        addTeardownBlock { [root = f.root] in try FileManager.default.removeItem(at: root) }
        let upload = f.root.appending(path: "upload.txt")
        try Data("owned".utf8).write(to: upload)
        let request = HistoryWrite(sourceID: "user1", item: .init(id: "user1", kind: .user, text: "hi"),
                                   files: [upload], submissionID: UUID())
        let untrusted = HistoryWrite(sourceID: "tool", item: .init(id: "tool", kind: .tool), files: [upload])
        do { try await f.write([request, untrusted]); XCTFail("Expected rejected attachment source") }
        catch {}
        let page = try await f.store.historyPage(f.segment, childID: nil, after: nil, limit: 3)
        XCTAssertTrue(page.messages.isEmpty)
        try await f.write([request])
        try await f.store.collectUnreferencedHistoryAssets()
        let saved = try await f.store.historyPage(f.segment, childID: nil, after: nil, limit: 4)
        let owned = try XCTUnwrap(saved.messages.first?.files.first)
        XCTAssertNotEqual(owned, upload)
        try Data("changed".utf8).write(to: upload)
        XCTAssertEqual(try Data(contentsOf: owned), Data("owned".utf8))
        let second = try SwiftDataWorkspaceStore(url: f.url)
        _ = try await second.load()
        var deleted = f.snapshot
        deleted.revision += 1
        deleted.sessions = []
        try await f.store.save(deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: upload.path))
        do { try await f.write([request]); XCTFail("Late update after deletion") }
        catch {}
        do {
            try await second.commitHistory(.init(segment: f.segment, runtimeID: "acp:test", remoteSessionID: "root", messages: [request]))
            XCTFail("Another store may not resurrect a deleted segment")
        } catch {}
        let located = try await f.store.historyMessage(saved.messages[0].reference)
        XCTAssertNil(located)
    }
}
