import Foundation
import OrchestrationCore

/// A window address carries no authority. The optional context is the return address.
struct WorkHistoryLocation: Hashable {
    let projectID: UUID
    var anchor: WorkAnchor
    var origin: WorkContext?
    private(set) var rootSegment: HistorySegment? = nil

    /// Freeze a root link to the segment that was active at the time of the click.
    func pinRoot(in session: SessionReference) -> Self {
        var result = self
        if anchor == .session(session.id), projectID == session.projectID {
            result.rootSegment = session.activeHistorySegment
        }
        return result
    }

    func at(_ anchor: WorkAnchor) -> Self {
        .init(projectID: projectID, anchor: anchor, origin: origin)
    }
}

enum WorkHistoryIssue: Error { case missing, exactMissing, failed }

struct HistoryFamily {
    let children: [HistoryChild]
    private let parents: [UUID: WorkAnchor]

    init(segment: HistorySegment, children: [HistoryChild]) {
        self.children = children.filter { $0.segment == segment }
        struct Source: Hashable {
            let runtime: Data
            let remote: Data?
            let name: Data
            init(_ child: HistoryChild, _ name: String) {
                runtime = Data(child.runtimeID.utf8)
                remote = child.remoteSessionID.map { Data($0.utf8) }
                self.name = Data(name.utf8)
            }
        }
        let bySource = Dictionary(grouping: self.children) { Source($0, $0.source.id) }
        var edges = [UUID: WorkAnchor]()
        for child in self.children {
            let parent = Source(child, child.source.parentID)
            let matches = bySource[parent] ?? []
            if parent.remote == parent.name && matches.isEmpty { edges[child.id] = .segment(segment) }
            else if parent.remote != parent.name, matches.count == 1 {
                edges[child.id] = .child(segment, matches[0].id)
            }
        }
        // Suppress cycles, including self references, without inventing a parent for an orphan.
        var invalid = Set<UUID>()
        var visited = Set<UUID>()
        for id in edges.keys where !visited.contains(id) {
            var path: [UUID] = []
            var seen = Set<UUID>()
            var cursor: UUID? = id
            while let next = cursor, !visited.contains(next) {
                guard seen.insert(next).inserted else {
                    invalid.formUnion(path.drop(while: { $0 != next }))
                    break
                }
                path.append(next)
                cursor = edges[next]?.childID
            }
            visited.formUnion(seen)
        }
        parents = edges.filter { !invalid.contains($0.key) }
    }

    func parent(of child: UUID) -> WorkAnchor? { parents[child] }
    func ancestors(of child: UUID) -> [WorkAnchor] {
        var result: [WorkAnchor] = []
        var next = parents[child]
        while let parent = next {
            result.append(parent)
            next = parent.childID.flatMap { parents[$0] }
        }
        return result
    }

    func descendants(of anchor: WorkAnchor) -> [HistoryChild] {
        children.filter { parents[$0.id] == anchor }
    }
}

struct WorkHistorySlice {
    enum Cursor: Hashable { case target, before(Int64), after(Int64) }
    let segment: HistorySegment
    let family: HistoryFamily
    let child: HistoryChild?
    let page: HistoryPage
    let turn: HistoryTurn?
    let earlier: Bool
    let later: Bool

    static func read(_ location: WorkHistoryLocation, session: SessionReference?, reader: (any HistoryReader)?,
                     cursor: Cursor = .target) async throws -> Self {
        guard let session, session.id == location.anchor.sessionID, session.projectID == location.projectID else {
            throw WorkHistoryIssue.missing
        }
        let anchor = location.anchor
        let segment = anchor.segment ?? location.rootSegment ?? session.activeHistorySegment
        guard session.historySegments.contains(segment) else { throw WorkHistoryIssue.missing }
        guard let reader else { throw WorkHistoryIssue.failed }
        let family = HistoryFamily(segment: segment, children: try await reader.historyChildren(segment))
        let child = family.children.first { $0.id == anchor.childID }
        if anchor.childID != nil && child == nil { throw WorkHistoryIssue.exactMissing }
        let page: HistoryPage
        var turn: HistoryTurn?
        var earlier = false
        var later = false
        switch cursor {
        case .before(let ordinal):
            page = try await reader.historyTail(segment, childID: anchor.childID, before: ordinal, limit: 40)
            earlier = page.hasMore
            later = true
        case .after(let ordinal):
            page = try await reader.historyPage(segment, childID: anchor.childID, after: ordinal, limit: 40)
            earlier = true
            later = page.hasMore
        case .target:
            switch anchor {
            case .message(let ref):
                guard let exact = try await reader.historyMessage(ref) else { throw WorkHistoryIssue.exactMissing }
                let tail = try await reader.historyPage(segment, childID: ref.childID, after: exact.ordinal, limit: 39)
                page = .init(messages: [exact] + tail.messages, hasMore: tail.hasMore, partial: tail.partial || !exact.missingFiles.isEmpty)
                earlier = try await !reader.historyTail(segment, childID: ref.childID, before: exact.ordinal, limit: 1).messages.isEmpty
                later = tail.hasMore
            case .turn(let ref):
                guard let exact = try await reader.historyTurn(ref) else { throw WorkHistoryIssue.exactMissing }
                turn = exact
                page = .init(messages: [], hasMore: false, partial: false)
            default:
                page = try await reader.historyTail(segment, childID: anchor.childID, before: nil, limit: 40)
                earlier = page.hasMore
            }
        }
        return Self(segment: segment, family: family, child: child, page: page, turn: turn, earlier: earlier, later: later)
    }

    /// Multiple tool rows can reference one child. Only a unique, scope-matched witness is precise.
    func delegation(in reader: any HistoryReader) async throws -> WorkAnchor? {
        guard let child, let parent = family.parent(of: child.id) else { return nil }
        var after: Int64?
        var witness: HistoryMessageReference?
        repeat {
            try Task.checkCancellation()
            let page = try await reader.historyPage(segment, childID: parent.childID, after: after, limit: 128)
            for row in page.messages where row.runtimeID.utf8.elementsEqual(child.runtimeID.utf8) &&
                row.remoteSessionID.map({ Data($0.utf8) }) == child.remoteSessionID.map({ Data($0.utf8) }) &&
                row.item.tool?.sessionReferences?.contains(where: { $0.utf8.elementsEqual(child.source.id.utf8) }) == true {
                if witness != nil { return parent }
                witness = row.reference
            }
            guard page.hasMore, let last = page.messages.last, after != last.ordinal else { break }
            after = last.ordinal
        } while true
        return witness.map(WorkAnchor.message) ?? parent
    }
}
