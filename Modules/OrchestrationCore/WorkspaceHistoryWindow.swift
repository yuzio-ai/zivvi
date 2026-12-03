import Foundation

/// A bounded first read for each observed stream. Earlier pages are fetched only
/// when requested. Eviction discards these projections, never stored records.
struct WorkspaceHistoryWindow {
    struct Stream {
        let segment: HistorySegment
        let child: HistoryChild?
        private(set) var messages: [HistoryMessage]
        private(set) var hasMore: Bool
        private(set) var partial: Bool

        init(segment: HistorySegment, child: HistoryChild?, reader: any HistoryReader) async throws {
            self.segment = segment
            self.child = child
            let page = try await reader.historyTail(segment, childID: child?.id, before: nil, limit: 120)
            messages = page.messages.map(\.presentationProjection)
            hasMore = page.hasMore
            partial = page.partial
        }

        mutating func prependPage(from reader: any HistoryReader) async throws {
            guard hasMore, let before = messages.first?.ordinal else { return }
            let page = try await reader.historyTail(segment, childID: child?.id, before: before, limit: 120)
            messages.insert(contentsOf: page.messages.map(\.presentationProjection), at: 0)
            hasMore = page.hasMore
            partial = partial || page.partial
        }
    }

    var streams: [Stream] = []

    init(reference: SessionReference, reader: any HistoryReader, retaining previous: Self? = nil) async throws {
        let segments = (reference.frozenSegments ?? []).map(\.id) + [reference.segmentID]
        for id in segments {
            let segment = HistorySegment(sessionID: reference.id, segmentID: id)
            if id != reference.segmentID, let frozen = previous?.streams.filter({ $0.segment == segment }), !frozen.isEmpty {
                streams.append(contentsOf: frozen)
                continue
            }
            let children = try await reader.historyChildren(segment)
            for child in [nil] + children.map(Optional.some) {
                let count = previous?.streams.first { $0.segment == segment && $0.child?.id == child?.id }?.messages.count ?? 0
                var stream = try await Stream(segment: segment, child: child, reader: reader)
                while stream.hasMore && stream.messages.count < count { try await stream.prependPage(from: reader) }
                streams.append(stream)
            }
        }
    }

    mutating func loadEarlier(from reader: any HistoryReader) async throws {
        for index in streams.indices where streams[index].hasMore {
            try await streams[index].prependPage(from: reader)
        }
    }
}
