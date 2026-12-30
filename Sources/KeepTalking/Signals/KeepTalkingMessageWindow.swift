import FluentKit
import Foundation
import NIOConcurrencyHelpers

extension KeepTalkingMessageRange {
    /// No rows.
    public static let empty = Self(lower: .end, upper: .end)
}

/// A conversation's messages inside a range. The range is this signal's parameter, and it is stored too: moving it
/// reads the rows it takes in and drops the rows it leaves out, and a write to a message, one of its attachments or
/// their files reaches the rows inside it.
public final class KeepTalkingMessageWindow: Sendable {
    public enum Docking: Sendable {
        case bottom
        case top
    }

    public enum Direction: Sendable {
        case older
        case newer
    }

    /// Whether `scope` has rows on either side of the range.
    public struct Edges: Sendable, Equatable {
        public var hasOlder = false
        public var hasNewer = false
    }

    public let contextID: UUID
    /// The rows the window may ever show: a conversation, or one thread of it.
    public let scope: KeepTalkingMessageRange
    public let docking: Docking
    /// The stretch of `scope` whose rows `messages` holds. Empty until the first page is asked for.
    public let range: KeepTalkingStateSignal<KeepTalkingMessageRange>
    public let edges: KeepTalkingStateSignal<Edges>
    public let messages: KeepTalkingStored<KeepTalkingBatchSignal<UUID, KeepTalkingContextMessage>>
    /// The files of the attachments in the window, by blob ID.
    public let blobRecords: KeepTalkingBatchSignal<String, KeepTalkingBlobRecord>

    private let reader: Reader

    init(
        contextID: UUID,
        scope: KeepTalkingMessageRange,
        docking: Docking,
        pageSize: Int,
        maxLoaded: Int,
        in store: any KeepTalkingLocalStore
    ) {
        let reader = Reader(
            contextID: contextID, scope: scope, docking: docking, pageSize: pageSize, maxLoaded: maxLoaded,
            store: store)
        self.contextID = contextID
        self.scope = scope
        self.docking = docking
        self.reader = reader
        range = reader.range
        edges = reader.edges
        blobRecords = reader.blobRecords
        messages = KeepTalkingStored(
            KeepTalkingBatchSignal { $0 === $1 }, in: store,
            watching: [KeepTalkingContextMessage.self, KeepTalkingContextAttachment.self, KeepTalkingBlobRecord.self],
            isWanted: { reader.hasMoves }
        ) { missed, rows in
            try await reader.read(missed, into: rows)
        }
    }

    /// The row's place in its conversation, as the store holds it.
    public func key(for messageID: UUID) -> KeepTalkingMessageKey? {
        reader.key(for: messageID)
    }

    /// Moves the range onto the first page: the newest rows of the scope when docked at the bottom, the oldest when
    /// docked at the top. Once it is there this does nothing.
    public func showFirstPage() async throws {
        try await request(.first)
    }

    /// Moves one edge of the range out by a page. The other edge moves in when the window would hold too much.
    public func extend(_ direction: Direction) async throws {
        try await request(.extend(direction))
    }

    /// Extends away from the docked edge.
    public func extendAway() async throws {
        try await extend(docking == .bottom ? .older : .newer)
    }

    private func request(_ move: Reader.Move) async throws {
        guard reader.request(move) else { return }
        try await messages.caughtUp(lane: .interactive)
    }
}

extension KeepTalkingMessageWindow {
    fileprivate final class Reader: Sendable {
        enum Move: Sendable, Hashable {
            case first
            case extend(Direction)
        }

        private struct State {
            var keys: [UUID: KeepTalkingMessageKey] = [:]
            var moves: [Move] = []
            var runningMoves: Set<Move> = []
            var hasShownFirst = false
        }

        let range = KeepTalkingStateSignal(KeepTalkingMessageRange.empty)
        let edges = KeepTalkingStateSignal(Edges())
        let blobRecords = KeepTalkingBatchSignal<String, KeepTalkingBlobRecord> {
            $0.availability == $1.availability && $0.relativePath == $1.relativePath
                && $0.receivedBytes == $1.receivedBytes && $0.byteCount == $1.byteCount
                && $0.mimeType == $1.mimeType
        }

        private let contextID: UUID
        private let scope: KeepTalkingMessageRange
        private let docking: Docking
        private let pageSize: Int
        private let maxLoaded: Int
        private let store: any KeepTalkingLocalStore
        private let state = NIOLockedValueBox(State())

        init(
            contextID: UUID, scope: KeepTalkingMessageRange, docking: Docking, pageSize: Int, maxLoaded: Int,
            store: any KeepTalkingLocalStore
        ) {
            self.contextID = contextID
            self.scope = scope
            self.docking = docking
            self.pageSize = pageSize
            self.maxLoaded = maxLoaded
            self.store = store
        }

        var hasMoves: Bool { state.withLockedValue { !$0.moves.isEmpty } }

        func key(for messageID: UUID) -> KeepTalkingMessageKey? {
            state.withLockedValue { $0.keys[messageID] }
        }

        /// Whether the caller has a read to wait for.
        func request(_ move: Move) -> Bool {
            let edges = edges.current
            return state.withLockedValue { state in
                if state.moves.contains(move) { return true }
                switch move {
                    case .first:
                        guard !state.hasShownFirst else { return false }
                    case .extend(let direction):
                        if state.runningMoves.contains(move) { return true }
                        guard state.hasShownFirst, direction == .older ? edges.hasOlder : edges.hasNewer else {
                            return false
                        }
                }
                state.moves.append(move)
                return true
            }
        }

        func read(
            _ missed: KeepTalkingRowChanges, into rows: KeepTalkingBatchSignal<UUID, KeepTalkingContextMessage>
        ) async throws {
            let moves = state.withLockedValue { state in
                defer { state.moves = [] }
                state.runningMoves = Set(state.moves)
                return state.moves
            }
            defer { state.withLockedValue { $0.runningMoves = [] } }
            var didShowFirst = false
            for move in moves {
                switch move {
                    case .first:
                        guard !state.withLockedValue({ $0.hasShownFirst }) else { continue }
                        try await showFirstPage(in: rows)
                        didShowFirst = true
                    case .extend(let direction):
                        let edges = edges.current
                        guard state.withLockedValue({ $0.hasShownFirst }),
                            direction == .older ? edges.hasOlder : edges.hasNewer
                        else { continue }
                        try await extend(direction, in: rows)
                }
            }
            // The first page was read after every write in `missed`.
            guard !missed.isEmpty, !didShowFirst, state.withLockedValue({ $0.hasShownFirst }) else { return }
            try await follow(missed, in: rows)
        }

        // MARK: - Moving the range

        private func showFirstPage(in rows: KeepTalkingBatchSignal<UUID, KeepTalkingContextMessage>) async throws {
            let direction: Direction = docking == .bottom ? .older : .newer
            let page = try await page(of: scope, toward: direction, limit: pageSize)
            publish(page, removing: Set(rows.keys).subtracting(page.messages.compactMap(\.id)), in: rows)
            var range = scope
            var edges = Edges()
            narrow(&range, &edges, to: page, toward: direction)
            self.range.send(range)
            self.edges.send(edges)
            state.withLockedValue { $0.hasShownFirst = true }
        }

        private func extend(
            _ direction: Direction, in rows: KeepTalkingBatchSignal<UUID, KeepTalkingContextMessage>
        ) async throws {
            let held = state.withLockedValue { $0.keys.values.sorted() }
            let currentRange = range.current
            let beyond =
                direction == .older
                ? KeepTalkingMessageRange(
                    lower: scope.lower, upper: held.first.map(KeepTalkingMessageBound.before) ?? currentRange.lower)
                : KeepTalkingMessageRange(
                    lower: held.last.map(KeepTalkingMessageBound.after) ?? currentRange.upper, upper: scope.upper)
            let page = try await page(of: beyond, toward: direction, limit: pageSize)
            publish(page, in: rows)
            var range = range.current
            var edges = edges.current
            switch direction {
                case .older: range.lower = scope.lower
                case .newer: range.upper = scope.upper
            }
            narrow(&range, &edges, to: page, toward: direction)
            self.range.send(range)
            self.edges.send(edges)
            trim(direction == .older ? .newer : .older, in: rows)
        }

        /// Stops the range at the far end of a page that didn't reach the end of what it was read from.
        private func narrow(
            _ range: inout KeepTalkingMessageRange, _ edges: inout Edges, to page: KeepTalkingMessagePage,
            toward direction: Direction
        ) {
            let keys = page.messages.compactMap { $0.id.flatMap { page.keysByID[$0] } }
            switch direction {
                case .older:
                    edges.hasOlder = page.hasMore
                    if page.hasMore, let first = keys.min() { range.lower = .before(first) }
                case .newer:
                    edges.hasNewer = page.hasMore
                    if page.hasMore, let last = keys.max() { range.upper = .after(last) }
            }
        }

        /// Moves one edge in until the window holds no more than it may. Tool hints don't count, as in a page.
        private func trim(_ end: Direction, in rows: KeepTalkingBatchSignal<UUID, KeepTalkingContextMessage>) {
            let held = rows.current
            var excess = held.count(where: { !$0.type.isToolHint }) - maxLoaded
            guard excess > 0 else { return }
            var dropped: Set<UUID> = []
            for row in end == .older ? held : held.reversed() {
                guard excess > 0, let id = row.id else { break }
                if !row.type.isToolHint { excess -= 1 }
                dropped.insert(id)
            }
            let kept = state.withLockedValue { state in
                state.keys.filter { !dropped.contains($0.key) }.values.sorted()
            }
            publish(KeepTalkingMessagePage(), removing: dropped, in: rows)
            switch end {
                case .older:
                    if let first = kept.first { range.mutate { $0.lower = .before(first) } }
                    edges.mutate { $0.hasOlder = true }
                case .newer:
                    if let last = kept.last { range.mutate { $0.upper = .after(last) } }
                    edges.mutate { $0.hasNewer = true }
            }
        }

        // MARK: - Following writes

        private func follow(
            _ missed: KeepTalkingRowChanges, in rows: KeepTalkingBatchSignal<UUID, KeepTalkingContextMessage>
        ) async throws {
            let held = Set(rows.keys)
            var written: Set<UUID> = []
            var readsRange = false
            switch missed[KeepTalkingContextMessage.self] {
                case .all: readsRange = true
                case .rows(let ids): written = ids
            }
            switch missed[KeepTalkingContextAttachment.self] {
                case .all:
                    written.formUnion(held)
                case .rows(let ids) where !ids.isEmpty:
                    let attachments = try await KeepTalkingContextAttachment.query(on: store.database)
                        .filter(\.$id ~~ ids).all()
                    // One that's gone can't say which message it was on.
                    if attachments.count != ids.count { written.formUnion(held) }
                    written.formUnion(
                        attachments.lazy.filter { $0.$context.id == self.contextID }.compactMap(\.$parentMessage.id))
                case .rows:
                    break
            }

            if readsRange {
                try await readRange(in: rows)
            } else if !written.isEmpty {
                let range = range.current
                var page = try await KeepTalkingMessagingActuator.messages(
                    withIDs: written, in: contextID, attachments: .rowsAndBlobRecords
                )(store.database)
                page.messages.removeAll { row in
                    !(row.id.flatMap { page.keysByID[$0] }.map(range.contains) ?? false)
                }
                publish(
                    page, removing: written.intersection(held).subtracting(page.messages.compactMap(\.id)), in: rows)
                trim(docking == .bottom ? .older : .newer, in: rows)
            }
            if !missed[KeepTalkingBlobRecord.self].isEmpty {
                try await readBlobRecords(of: rows.current)
            }
        }

        /// Reads the range again from the docked edge, for writes that didn't name their rows.
        private func readRange(in rows: KeepTalkingBatchSignal<UUID, KeepTalkingContextMessage>) async throws {
            let direction: Direction = docking == .bottom ? .older : .newer
            let page = try await page(of: range.current, toward: direction, limit: max(rows.keys.count, pageSize))
            publish(page, removing: Set(rows.keys).subtracting(page.messages.compactMap(\.id)), in: rows)
            var range = range.current
            var edges = edges.current
            if page.hasMore { narrow(&range, &edges, to: page, toward: direction) }
            self.range.send(range)
            self.edges.send(edges)
        }

        private func readBlobRecords(of messages: [KeepTalkingContextMessage]) async throws {
            let blobIDs = Set(messages.flatMap { ($0.$attachments.value ?? []).map(\.blobID) })
            guard !blobIDs.isEmpty else { return }
            var batch = Dictionary(blobIDs.map { ($0, KeepTalkingBlobRecord?.none) }) { first, _ in first }
            for record in try await KeepTalkingBlobRecord.query(on: store.database).filter(\.$id ~~ blobIDs).all() {
                if let id = record.id { batch.updateValue(record, forKey: id) }
            }
            blobRecords.send(batch)
        }

        // MARK: - Reading and publishing

        private func page(
            of range: KeepTalkingMessageRange, toward direction: Direction, limit: Int
        ) async throws -> KeepTalkingMessagePage {
            try await KeepTalkingMessagingActuator.messagePage(
                in: contextID, range: range, direction: direction == .older ? .backward : .forward, limit: limit,
                attachments: .rowsAndBlobRecords, counting: .excludingToolHints
            )(store.database)
        }

        private func publish(
            _ page: KeepTalkingMessagePage, removing: Set<UUID> = [],
            in rows: KeepTalkingBatchSignal<UUID, KeepTalkingContextMessage>
        ) {
            var batch: [UUID: KeepTalkingContextMessage?] = [:]
            for id in removing { batch.updateValue(nil, forKey: id) }
            for row in page.messages {
                if let id = row.id { batch.updateValue(row, forKey: id) }
            }
            let order = state.withLockedValue { state in
                for id in removing { state.keys[id] = nil }
                for row in page.messages {
                    if let id = row.id, let key = page.keysByID[id] { state.keys[id] = key }
                }
                return state.keys.sorted { $0.value < $1.value }.map(\.key)
            }
            var blobBatch: [String: KeepTalkingBlobRecord?] = page.blobRecords.mapValues { $0 }
            if !removing.isEmpty {
                let replaced = Set(page.messages.compactMap(\.id))
                var referenced = Set(page.messages.flatMap { ($0.$attachments.value ?? []).map(\.blobID) })
                for row in rows.current where row.id.map({ !removing.contains($0) && !replaced.contains($0) }) ?? false
                {
                    referenced.formUnion((row.$attachments.value ?? []).map(\.blobID))
                }
                for id in blobRecords.keys where !referenced.contains(id) && blobBatch[id] == nil {
                    blobBatch.updateValue(nil, forKey: id)
                }
            }
            blobRecords.send(blobBatch)
            rows.send(batch, order: order)
        }
    }
}
