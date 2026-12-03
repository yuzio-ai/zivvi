import ACP
import AgentRuntimeCore
import Foundation
import OrchestrationCore
import XCTest
@testable import ACPRuntimeAdapter
@testable import Zivvi

final class ACPToolProjectionTests: XCTestCase {
    func testStructuredToolCredentialsAreExcludedFromLiveAndReplayHistory() throws {
        let update: JSONRecord = [
            "sessionUpdate": "tool_call", "toolCallId": "http", "title": "Request",
            "rawInput": ["headers": ["Authorization": "private-bearer"], "method": "GET"],
            "rawOutput": ["records": [["refresh_token": "private-refresh", "status": "done"]]]
        ]
        var live = ACPEventMapper()
        let tool = try XCTUnwrap(mappedTool(live.mapSessionUpdate(update).events))
        XCTAssertTrue(tool.arguments.contains("GET"))
        XCTAssertFalse(tool.arguments.contains("private-bearer"))
        XCTAssertTrue(tool.historicalOutput.text.contains("done"))
        XCTAssertFalse(tool.historicalOutput.text.contains("private-refresh"))
        var replay = ACPEventMapper()
        replay.beginHistoryReplay()
        _ = replay.mapSessionUpdate(update)
        XCTAssertEqual(replay.finishHistoryReplay().first?.tool, tool)
    }

    func testLiveReplayAndCacheRetainEachToolDiffPathAndProgramName() throws {
        let first = "/work/\u{00E9}.txt"
        let second = "/work/e\u{0301}.txt"
        let announcement: JSONRecord = [
            "sessionUpdate": "tool_call", "toolCallId": "edit", "title": "Edit files",
            "name": "write_text", "kind": "edit",
            "content": [diff(first, "first"), diff(second, "second"), diff(first, "third"), diff("relative", "invalid")],
        ]
        let renaming: JSONRecord = [
            "sessionUpdate": "tool_call_update", "toolCallId": "edit", "name": "replace_text",
        ]
        var live = ACPEventMapper()
        let announced = try XCTUnwrap(mappedTool(live.mapSessionUpdate(announcement).events))
        XCTAssertEqual(announced.programName?.text, "write_text")
        let liveTool = try XCTUnwrap(mappedTool(live.mapSessionUpdate(renaming).events))
        XCTAssertEqual(liveTool.name, "edit")
        XCTAssertEqual(liveTool.programName?.text, "replace_text")
        XCTAssertNil(liveTool.editArguments)
        let edits = try XCTUnwrap(liveTool.editPreview)
        XCTAssertEqual(edits.files.map(\.pathIdentity), [Data(first.utf8), Data(second.utf8)])
        XCTAssertEqual(edits.files.map { $0.edits.map(\.newText) }, [["first", "third"], ["second"]])

        var replay = ACPEventMapper()
        replay.beginHistoryReplay()
        _ = replay.mapSessionUpdate(announcement)
        _ = replay.mapSessionUpdate(renaming)
        XCTAssertEqual(replay.finishHistoryReplay().first?.tool, liveTool)

        let cached = CachedTranscriptItem(id: "edit", kind: .tool, tool: liveTool)
        let restored = try JSONDecoder().decode(CachedTranscriptItem.self, from: JSONEncoder().encode(cached))
        XCTAssertEqual(restored.asHistoryItem.tool?.editPreview, edits)
        XCTAssertEqual(restored.asHistoryItem.tool?.programName?.text, "replace_text")

        let cleared = try XCTUnwrap(mappedTool(live.mapSessionUpdate([
            "sessionUpdate": "tool_call_update", "toolCallId": "edit", "content": [],
        ]).events))
        XCTAssertNil(cleared.editPreview)
        XCTAssertEqual(cleared.programName?.text, "replace_text")
    }

    func testToolDiffPreviewLimitsBytesAcrossAllPathsAndKeepsOmittedCounts() {
        let maximum = RuntimeTool.EditArguments.maximumPreviewBytes
        let text = String(repeating: "a", count: maximum)
        let overLineLimit = String(repeating: "line\n", count: RuntimeTool.EditArguments.maximumPreviewLinesPerSide + 1)
        let preview = RuntimeTool.EditPreview(grouping: [
            ("/one", .init(oldText: "", newText: overLineLimit)),
            ("/two", .init(oldText: "", newText: text)),
            ("/three", .init(oldText: "", newText: "not stored")),
        ])
        XCTAssertEqual(preview.files.map(\.path), ["/one", "/two", "/three"])
        XCTAssertEqual(preview.files.map(\.omittedPreviewCount), [1, 0, 1])
        XCTAssertEqual(preview.files.flatMap(\.edits).reduce(0) { $0 + $1.newText.utf8.count }, maximum)

        let tooManyFiles = RuntimeTool.EditPreview(grouping: (0...RuntimeTool.EditPreview.maximumFiles).map {
            ("/path-\($0)", .init(oldText: "", newText: "change"))
        })
        XCTAssertEqual(tooManyFiles.files.count, RuntimeTool.EditPreview.maximumFiles)
        XCTAssertEqual(tooManyFiles.omittedFileCount, 1)
    }

    @MainActor
    func testHistoricalToolDiffTabsTrackOnlyTheirSelectedFile() throws {
        let first = "/work/one.txt"
        let second = "/work/two.txt"
        var tool = RuntimeTool(id: "edit", name: "edit")
        tool.editPreview = .init(grouping: [
            (first, .init(oldText: "", newText: "one")),
            (second, .init(oldText: "", newText: "two")),
        ])
        let item = TranscriptItem(id: "edit", kind: .tool, tool: tool)
        let tabs = WorkbenchTabsModel()
        let session = UUID()
        for path in [first, second, first] {
            tabs.openToolDiff(item, sessionID: session, projectName: nil, title: "Changes", filePath: path) {
                item.toolSummary
            }
        }
        XCTAssertEqual(tabs.editorTabs.count, 2)
        let firstTab = try XCTUnwrap(tabs.editorTabs.first)
        let secondTab = try XCTUnwrap(tabs.editorTabs.last)
        XCTAssertEqual(firstTab.toolDiff?.path, first)
        XCTAssertEqual(firstTab.toolDiff?.lines.last?.text, "one")
        XCTAssertEqual(secondTab.toolDiff?.path, second)
        XCTAssertEqual(secondTab.toolDiff?.lines.last?.text, "two")

        tool.editPreview = nil
        tool.editArguments = .init(path: second, edits: [.init(oldText: "", newText: "only two")])
        item.tool = tool
        XCTAssertNil(firstTab.toolDiff)
        XCTAssertEqual(secondTab.toolDiff?.lines.last?.text, "only two")
    }

    @MainActor
    func testLongProgramNameUsesScalarBoundariesInTranscriptAndCachedHistory() async throws {
        let limit = RuntimeTool.ProgramName.maximumBytes
        let prefix = String(repeating: "a", count: limit - 1)
        let longName = prefix + "🙂" + String(repeating: "b", count: limit)
        let patch: JSONRecord = [
            "sessionUpdate": "tool_call_update", "toolCallId": "tool", "name": longName,
        ]
        XCTAssertEqual(ACPToolCallUpdate(patch)?.name, longName)

        var mapper = ACPEventMapper()
        let tool = try XCTUnwrap(mappedTool(mapper.mapSessionUpdate(patch).events))
        let controller = SessionController()
        let runtime = FakeRuntime()
        await controller.connect(runtime)
        controller.receive(.init(instanceID: runtime.instanceID, event: .tool(tool)))
        let transcriptTool = try XCTUnwrap(controller.transcript.last?.tool)
        let name = try XCTUnwrap(transcriptTool.programName)
        XCTAssertEqual(name.text, prefix)
        XCTAssertTrue(name.isTruncated)
        XCTAssertLessThanOrEqual(name.text.utf8.count, limit)

        let cached = CachedTranscriptItem(id: "tool", kind: .tool, tool: transcriptTool)
        let data = try JSONEncoder().encode(cached)
        XCTAssertLessThan(data.count, longName.utf8.count)
        XCTAssertEqual(try JSONDecoder().decode(CachedTranscriptItem.self, from: data).tool?.programName, name)

        var cacheRecord = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? JSONRecord)
        var toolRecord = try XCTUnwrap(cacheRecord["tool"] as? JSONRecord)
        let oldNameFields: [Any] = [longName, ["text": longName, "isTruncated": false]]
        for field in oldNameFields {
            toolRecord["programName"] = field
            cacheRecord["tool"] = toolRecord
            let existingData = try JSONSerialization.data(withJSONObject: cacheRecord)
            let existing = try JSONDecoder().decode(CachedTranscriptItem.self, from: existingData)
            XCTAssertEqual(existing.tool?.programName, name)
        }
    }

    @MainActor
    func testCanonicallyEquivalentToolNameAndFilePathPatchesReachTranscript() async throws {
        let composed = "\u{00E9}"
        let decomposed = "e\u{0301}"
        var mapper = ACPEventMapper()
        let controller = SessionController()
        let runtime = FakeRuntime()
        await controller.connect(runtime)
        let announcement: JSONRecord = [
            "sessionUpdate": "tool_call", "toolCallId": "edit", "title": "Edit file",
            "kind": "edit", "name": composed, "content": [diff("/" + composed, "value")],
        ]
        let renamed: JSONRecord = [
            "sessionUpdate": "tool_call_update", "toolCallId": "edit", "name": decomposed,
        ]
        let moved: JSONRecord = [
            "sessionUpdate": "tool_call_update", "toolCallId": "edit",
            "content": [diff("/" + decomposed, "value")],
        ]
        func receive(_ update: JSONRecord) throws {
            let eventTool = try XCTUnwrap(mappedTool(mapper.mapSessionUpdate(update).events))
            controller.receive(.init(instanceID: runtime.instanceID, event: .tool(eventTool)))
        }
        try receive(announcement)
        try receive(renamed)
        let renamedInTranscript = try XCTUnwrap(controller.transcript.last?.tool?.programName)
        XCTAssertEqual(Data(renamedInTranscript.text.utf8), Data(decomposed.utf8))
        try receive(moved)
        let row = try XCTUnwrap(controller.transcript.last)
        XCTAssertEqual(row.tool?.editArguments?.pathIdentity, Data(("/" + decomposed).utf8))
        XCTAssertEqual(row.toolSummary?.editArguments?.pathIdentity, Data(("/" + decomposed).utf8))
    }

    @MainActor
    func testByteDistinctDiffBodyUpdatesRefreshLiveHistoryAndExistingDiffTabs() async throws {
        let composed = "\u{00E9}"
        let decomposed = "e\u{0301}"
        let path = "/work/edit.txt"
        let sibling = "/work/another.txt"
        let controller = SessionController()
        let runtime = FakeRuntime()
        await controller.connect(runtime)

        for isGrouped in [false, true] {
            let id = isGrouped ? "multiple" : "single"
            for changesOldText in [false, true] {
                let stableText = "Earlier text"
                let oldText = changesOldText ? composed : stableText
                let newText = changesOldText ? stableText : composed
                let initial = ["type": "diff", "path": path, "oldText": oldText, "newText": newText]
                let revised = ["type": "diff", "path": path,
                               "oldText": changesOldText ? decomposed : oldText,
                               "newText": changesOldText ? newText : decomposed]
                let siblings = isGrouped ? [diff(sibling, "another change")] : []
                let call: JSONRecord = [
                    "sessionUpdate": "tool_call", "toolCallId": id, "title": "Edit files",
                    "content": [initial] + siblings, "status": "completed",
                ]
                let patch: JSONRecord = [
                    "sessionUpdate": "tool_call_update", "toolCallId": id, "content": [revised] + siblings,
                ]

                var mapper = ACPEventMapper()
                let original = try XCTUnwrap(mappedTool(mapper.mapSessionUpdate(call).events))
                let updated = try XCTUnwrap(mappedTool(mapper.mapSessionUpdate(patch).events))
                XCTAssertNotEqual(original, updated)
                controller.receive(.init(instanceID: runtime.instanceID, event: .tool(original)))
                let row = try XCTUnwrap(controller.transcript.first { $0.tool?.id == id })
                let tabs = WorkbenchTabsModel()
                let presentation = ToolCallPresentation(try XCTUnwrap(row.toolSummary))
                let initialEdit = try XCTUnwrap(presentation.edit(forPath: path))
                tabs.openToolDiff(row, sessionID: UUID(), projectName: nil, title: "Diff",
                                  filePath: presentation.historyFilePath(for: initialEdit)) { row.toolSummary }
                let tab = try XCTUnwrap(tabs.editorTabs.first)

                controller.receive(.init(instanceID: runtime.instanceID, event: .tool(updated)))
                XCTAssertEqual(row.tool, updated)
                let line = try XCTUnwrap(tab.toolDiff?.lines.first { $0.kind == (changesOldText ? .removal : .insertion) })
                XCTAssertEqual(Data(line.text.utf8), Data(decomposed.utf8))

                let cached = CachedTranscriptItem(id: id, kind: .tool, tool: row.tool)
                let restored = try JSONDecoder().decode(CachedTranscriptItem.self, from: JSONEncoder().encode(cached))
                XCTAssertEqual(restored.asHistoryItem.tool, updated)
            }
        }
    }

    @MainActor
    func testByteDistinctToolSessionReferencesRefreshRootAndSubagentHistory() async throws {
        let composed = "\u{00E9}"
        let decomposed = "e\u{0301}"
        let call: JSONRecord = [
            "sessionUpdate": "tool_call", "toolCallId": "edit", "title": "Edit files",
            "name": "edit_program", "status": "completed",
            "content": [diff("/work/file.txt", "first"), ["type": "session", "sessionId": composed]],
        ]
        let patch: JSONRecord = [
            "sessionUpdate": "tool_call_update", "toolCallId": "edit",
            "content": [diff("/work/file.txt", "first"), ["type": "session", "sessionId": decomposed]],
        ]
        let groupedPatch: JSONRecord = [
            "sessionUpdate": "tool_call_update", "toolCallId": "edit",
            "content": [diff("/work/file.txt", "first"), diff("/work/other.txt", "second"),
                        ["type": "session", "sessionId": decomposed]],
        ]
        let controller = SessionController()
        let runtime = FakeRuntime()
        await controller.connect(runtime)
        var live = ACPEventMapper()
        let before = try XCTUnwrap(mappedTool(live.mapSessionUpdate(call, knowsSession: { _ in true }).events))
        let after = try XCTUnwrap(mappedTool(live.mapSessionUpdate(patch, knowsSession: { _ in true }).events))
        XCTAssertNotEqual(before, after)
        for tool in [before, after] {
            controller.receive(.init(instanceID: runtime.instanceID, event: .tool(tool)))
        }
        let latest = try XCTUnwrap(controller.transcript.last?.tool)
        XCTAssertEqual(latest.sessionReferences?.map { Data($0.utf8) }, [Data(decomposed.utf8)])

        let cached = CachedTranscriptItem(id: "edit", kind: .tool, tool: latest)
        let restored = try JSONDecoder().decode(CachedTranscriptItem.self, from: JSONEncoder().encode(cached))
        XCTAssertEqual(restored.asHistoryItem.tool?.sessionReferences?.map { Data($0.utf8) }, [Data(decomposed.utf8)])

        func child(_ id: String, history: [HistoryItem] = []) -> RuntimeSubagent {
            .init(sessionID: id, parentID: "root", title: id, detail: nil, state: "running",
                  stopReason: nil, error: nil, canCancel: true, history: history,
                  legacyPlan: [], plans: [], booleanOptions: [], selectOptions: [], usage: nil, workingDirectory: nil)
        }
        func receiveChild(_ snapshot: RuntimeSubagent) {
            controller.receive(.init(instanceID: runtime.instanceID, event: .subagentUpdated(snapshot)))
        }
        receiveChild(child(composed))
        receiveChild(child(decomposed))
        var replay = ACPEventMapper()
        replay.beginHistoryReplay()
        _ = replay.mapSessionUpdate(call, knowsSession: { _ in true })
        let initial = child("worker", history: replay.visibleReplayedItems)
        receiveChild(initial)
        _ = replay.mapSessionUpdate(patch, knowsSession: { _ in true })
        let revised = child("worker", history: replay.visibleReplayedItems)
        XCTAssertNotEqual(initial, revised)
        receiveChild(revised)
        let workerID = Data("worker".utf8)
        let single = try XCTUnwrap(controller.subagents.first { $0.id == workerID }?.history.first?.tool)
        XCTAssertEqual(single.programName?.text, "edit_program")
        let singleEdit = try XCTUnwrap(single.editArguments)
        XCTAssertEqual(singleEdit.path, "/work/file.txt")
        XCTAssertEqual(ToolEditDiff.preview(for: singleEdit).map(\.text), ["first"])
        let references = (single.sessionReferences ?? []).map { Data($0.utf8) }
        XCTAssertEqual(controller.subagents.filter { references.contains($0.id) }.map(\.id), [Data(decomposed.utf8)])

        _ = replay.mapSessionUpdate(groupedPatch, knowsSession: { _ in true })
        receiveChild(child("worker", history: replay.visibleReplayedItems))
        let grouped = try XCTUnwrap(controller.subagents.first { $0.id == workerID }?.history.first?.tool)
        XCTAssertEqual(grouped.programName?.text, "edit_program")
        let files = try XCTUnwrap(grouped.editPreview?.files)
        XCTAssertEqual(files.map(\.path), ["/work/file.txt", "/work/other.txt"])
        XCTAssertEqual(files.map { ToolEditDiff.preview(for: $0).map(\.text) }, [["first"], ["second"]])
    }

    @MainActor
    func testHistoricalStructuredSingleFileTabStaysPinnedWhenMoreFilesArrive() throws {
        let first = "/work/one.txt"
        let second = "/work/two.txt"
        var mapper = ACPEventMapper()
        let initial = try XCTUnwrap(mappedTool(mapper.mapSessionUpdate([
            "sessionUpdate": "tool_call", "toolCallId": "edit", "title": "Edit files",
            "content": [diff(first, "one")],
        ]).events))
        let cached = CachedTranscriptItem(id: "edit", kind: .tool, tool: initial)
        let restored = try JSONDecoder().decode(CachedTranscriptItem.self, from: JSONEncoder().encode(cached))
        let item = TranscriptItem(id: "edit", kind: .tool, tool: restored.tool)
        let tabs = WorkbenchTabsModel()
        let session = UUID()
        func open(_ path: String) throws {
            let presentation = ToolCallPresentation(try XCTUnwrap(item.toolSummary))
            let edit = try XCTUnwrap(presentation.edit(forPath: path))
            let selected = try XCTUnwrap(presentation.historyFilePath(for: edit))
            tabs.openToolDiff(item, sessionID: session, projectName: nil, title: "Changes", filePath: selected) {
                item.toolSummary
            }
        }

        try open(first)
        let original = try XCTUnwrap(tabs.editorTabs.first)
        XCTAssertEqual(original.toolDiff?.lines.last?.text, "one")
        item.tool = try XCTUnwrap(mappedTool(mapper.mapSessionUpdate([
            "sessionUpdate": "tool_call_update", "toolCallId": "edit",
            "content": [diff(first, "updated one"), diff(second, "two")],
        ]).events))
        XCTAssertEqual(original.toolDiff?.path, first)
        XCTAssertEqual(original.toolDiff?.lines.last?.text, "updated one")
        try open(first)
        XCTAssertEqual(tabs.editorTabs.count, 1)
        try open(second)
        XCTAssertEqual(tabs.editorTabs.count, 2)

        item.tool = try XCTUnwrap(mappedTool(mapper.mapSessionUpdate([
            "sessionUpdate": "tool_call_update", "toolCallId": "edit",
            "content": [diff(second, "only two")],
        ]).events))
        XCTAssertNil(original.toolDiff)
        XCTAssertEqual(tabs.editorTabs.last?.toolDiff?.lines.last?.text, "only two")
    }

    @MainActor
    func testLegacyToolSnapshotDecodesWithoutProgramOrGroupedEdits() throws {
        let json = #"""
        {
          "id":"legacy","name":"edit","arguments":"","output":"","state":"completed","truncated":false,
          "editArguments":{"path":"/old.txt","edits":[{"oldText":"","newText":"old"}],"replacementCount":1}
        }
        """#
        let tool = try JSONDecoder().decode(RuntimeTool.self, from: Data(json.utf8))
        XCTAssertNil(tool.editPreview)
        XCTAssertNil(tool.programName)
        XCTAssertEqual(tool.editArguments?.path, "/old.txt")
        XCTAssertEqual(tool.editArguments?.edits.map(\.newText), ["old"])

        let presentation = ToolCallPresentation(try XCTUnwrap(TranscriptItem(id: tool.id, kind: .tool, tool: tool).toolSummary))
        let edit = try XCTUnwrap(presentation.edit(forPath: "/old.txt"))
        XCTAssertEqual(ToolEditDiff.preview(for: edit).map(\.text), ["old"])
        XCTAssertNil(presentation.historyFilePath(for: edit))
    }

    private func mappedTool(_ events: [AgentEvent]) -> RuntimeTool? {
        events.compactMap { if case .tool(let tool) = $0 { tool } else { nil } }.last
    }

    private func diff(_ path: String, _ text: String) -> JSONRecord {
        ["type": "diff", "path": path, "newText": text]
    }
}
