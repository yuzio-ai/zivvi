import ACP
import AgentRuntimeCore
import Foundation
import OrchestrationCore
import XCTest
@testable import ACPRuntimeAdapter
@testable import Zivvi

final class ACPMediaProjectionTests: XCTestCase {
    @MainActor func testToolImagesPreserveOrderThroughLiveTranscriptAndReplay() async throws {
        let first = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+cW1sAAAAASUVORK5CYII="))
        let second = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGPQjer5DwAD3gIT+2LWGAAAAABJRU5ErkJggg=="))
        func image(_ data: Data) -> JSONRecord {
            ["type": "content", "content": ["type": "image", "mimeType": "image/png", "data": data.base64EncodedString()]]
        }
        let media = [image(second), image(first)]
        var mapper = ACPEventMapper()
        var replay = ACPEventMapper()
        replay.beginHistoryReplay()
        let runtime = FakeRuntime()
        let controller = SessionController()
        await controller.connect(runtime)
        let firstResult: JSONRecord = [
            "sessionUpdate": "tool_call", "toolCallId": "images", "title": "Render images", "content": media,
        ]
        let replacement: JSONRecord = [
            "sessionUpdate": "tool_call_update", "toolCallId": "images", "content": Array(media.reversed()),
        ]
        for (update, images) in [(firstResult, [second, first]), (replacement, [first, second])] {
            let events = mapper.mapSessionUpdate(update).events
            for event in events { controller.receive(.init(instanceID: runtime.instanceID, event: event)) }
            XCTAssertEqual(controller.transcript.last?.tool?.outputImages, images)
            XCTAssertTrue(replay.mapSessionUpdate(update).events.isEmpty)
        }
        let tool = try XCTUnwrap(replay.finishHistoryReplay().last?.tool)
        XCTAssertEqual(tool.outputImages, [first, second])
        let restored = try JSONDecoder().decode(RuntimeTool.self, from: JSONEncoder().encode(tool))
        XCTAssertEqual(restored.outputImages, [first, second])
        let cache = CachedTranscriptItem(id: "images", kind: .tool, tool: restored)
        XCTAssertEqual(cache.tool?.outputImages, [])
        XCTAssertEqual(cache.tool?.omittedOutputImageCount, 2)
        let clear: JSONRecord = ["sessionUpdate": "tool_call_update", "toolCallId": "images", "content": []]
        for event in mapper.mapSessionUpdate(clear).events {
            controller.receive(.init(instanceID: runtime.instanceID, event: event))
        }
        XCTAssertEqual(controller.transcript.last?.tool?.outputImages, [])
        XCTAssertNil(controller.transcript.last?.tool?.omittedOutputImageCount)
    }

    @MainActor func testAudioOnlyAssistantRowSurvivesCompletionAndOfflineCache() async throws {
        var mapper = ACPEventMapper()
        let runtime = FakeRuntime()
        let controller = SessionController()
        await controller.connect(runtime)
        let update: JSONRecord = ["sessionUpdate": "agent_message_chunk", "content": audio]
        let events = mapper.mapSessionUpdate(update).events + mapper.finishTurn(stopReason: .endTurn)
        for event in events { controller.receive(.init(instanceID: runtime.instanceID, event: event)) }
        let row = try XCTUnwrap(controller.transcript.first { $0.kind == .assistant })
        XCTAssertEqual(row.text, "")
        XCTAssertTrue(row.hasVisibleContent)
        XCTAssertEqual(row.audio?.clips.first?.data, Data([1, 2, 3]))
        XCTAssertEqual(row.audio?.clips.first?.mimeType, "audio/wav")

        var replay = ACPEventMapper()
        replay.beginHistoryReplay()
        XCTAssertTrue(replay.mapSessionUpdate(update).events.isEmpty)
        let history = try XCTUnwrap(replay.finishHistoryReplay().first)
        XCTAssertEqual(history.audio, row.audio)
        let cached = CachedTranscriptItem(id: history.id, kind: .assistant, audio: history.audio)
        let reopened = try JSONDecoder().decode(CachedTranscriptItem.self, from: JSONEncoder().encode(cached))
        XCTAssertEqual(reopened.asHistoryItem.audio?.omittedCount, 1)
        XCTAssertEqual(reopened.asHistoryItem.audio?.clips, [])
    }

    func testAudioInToolsSessionMessagesAndCompactionIsProjectedAndBounded() throws {
        let toolCall: JSONRecord = [
            "sessionUpdate": "tool_call", "toolCallId": "audio", "title": "Audio",
            "content": Array(repeating: ["type": "content", "content": audio],
                             count: RuntimeAudioContent.maximumClips + 1),
        ]
        var mapper = ACPEventMapper()
        let result = mapper.mapSessionUpdate(toolCall).events.last
        guard case .tool(let tool) = try XCTUnwrap(result) else { return XCTFail("Expected a tool") }
        XCTAssertEqual(tool.outputAudio?.clips.count, RuntimeAudioContent.maximumClips)
        XCTAssertEqual(tool.outputAudio?.omittedCount, 1)

        mapper.beginHistoryReplay()
        _ = mapper.mapSessionUpdate(["sessionUpdate": "session_message_chunk", "messageId": "a", "content": audio])
        _ = mapper.mapSessionUpdate(["sessionUpdate": "compaction_summary_chunk", "compactionId": "c", "content": audio])
        let replay = mapper.finishHistoryReplay()
        XCTAssertEqual(replay.first?.sessionMessage?.audio?.clips.first?.data, Data([1, 2, 3]))
        XCTAssertEqual(replay.last?.compaction?.audio?.clips.first?.data, Data([1, 2, 3]))
    }

    @MainActor func testAssistantResourceLinksPreserveWireURIThroughLiveAndReplay() async throws {
        let uri = "https://example.com/%E7%94%BB?label=%2B#ref"
        let link = try XCTUnwrap(RuntimeResourceLink(uri: uri, name: "画册"))
        let update: JSONRecord = [
            "sessionUpdate": "agent_message_chunk",
            "content": ["type": "resource_link", "uri": uri, "name": link.name],
        ]
        var mapper = ACPEventMapper()
        let runtime = FakeRuntime()
        let controller = SessionController()
        await controller.connect(runtime)
        let live = mapper.mapSessionUpdate(update).events + mapper.finishTurn(stopReason: .endTurn)
        for event in live { controller.receive(.init(instanceID: runtime.instanceID, event: event)) }
        XCTAssertEqual(controller.transcript.last?.resources, [link])
        XCTAssertEqual(controller.transcript.last?.text, "")
        XCTAssertEqual(controller.transcript.last?.hasVisibleContent, true)
        mapper.beginHistoryReplay()
        XCTAssertTrue(mapper.mapSessionUpdate(update).events.isEmpty)
        XCTAssertEqual(mapper.finishHistoryReplay().first?.resources, [link])
        XCTAssertEqual(ProtocolResourceLinks.destination(for: link, workspaceDirectory: nil), .browser(try XCTUnwrap(URL(string: uri))))

        let workspace = URL(fileURLWithPath: "/tmp/project", isDirectory: true)
        let local = try XCTUnwrap(RuntimeResourceLink(uri: "file:///tmp/project/Docs/notes.md", name: "Notes"))
        let path = try XCTUnwrap(ProjectFilePath.relativePath(from: URL(fileURLWithPath: "/tmp/project/Docs/notes.md"),
                                                             within: workspace.path))
        XCTAssertEqual(ProtocolResourceLinks.destination(for: local, workspaceDirectory: workspace), .projectFile(path, directory: workspace))
        for uri in ["file:///tmp/other/notes.md", "file://remote/tmp/project/Docs/notes.md",
                    "file:///tmp/project/../other/notes.md", "https://user@example.com/path",
                    "https:/example.com/path", "x-acp-resource://example/item"] {
            let link = try XCTUnwrap(RuntimeResourceLink(uri: uri, name: uri))
            XCTAssertNil(ProtocolResourceLinks.destination(for: link, workspaceDirectory: workspace))
        }
    }

    func testAgentActivityDateAcceptsACPISO8601Timestamps() throws {
        let whole = try XCTUnwrap(ACPJSON.sessionActivityDate("2026-01-02T10:00:00Z"))
        let fractional = try XCTUnwrap(ACPJSON.sessionActivityDate("2026-01-02T10:00:00.500Z"))
        XCTAssertEqual(fractional.timeIntervalSince(whole), 0.5)
        XCTAssertEqual(ACPJSON.sessionActivityDate("2026-01-02T11:00:00+01:00"), whole)
        XCTAssertNil(ACPJSON.sessionActivityDate("updated recently"))
    }

    private var audio: JSONRecord {
        ["type": "audio", "mimeType": "audio/wav", "data": Data([1, 2, 3]).base64EncodedString()]
    }
}
