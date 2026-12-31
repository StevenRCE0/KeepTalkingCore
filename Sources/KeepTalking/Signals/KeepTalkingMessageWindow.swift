import FluentKit
import Foundation
import NIOConcurrencyHelpers

extension KeepTalkingMessageRange {
    /// No rows.
    public static let empty = Self(lower: .end, upper: .end)
}

/// A conversation's messages inside a range. What to show is this signal's parameter: `show(_:)` sets it, and the range
/// follows, reading the rows it takes in and dropping the ones it leaves out as one batch. A write to a message, one
/// of its attachments or their files reaches the rows inside the range.
public final class KeepTalkingMessageWindow: Sendable {
    public enum Focus: Sendable, Hashable {
        /// The first rows of the scope.
        case oldest
        /// The last rows of the scope.
        case latest
        /// A page of rows on either side of this one.
        case around(UUID)
    }

    /// Where the window is. It moves after its rows do, so `focus` says which request the rows answer.
    public struct Position: Sendable, Equatable {
        /// Nil until something has been shown.
        public var focus: Focus?
        public var range = KeepTalkingMessageRange.empty
        /// Whether `scope` has rows on either side of the range.
        public var hasOlder = false
        public var hasNewer = false
    }

    public let contextID: UUID
    /// The rows the window may ever show: a conversation, or one thread of it.
    public let scope: KeepTalkingMessageRange
    public let position: KeepTalkingStateSignal<Position>
    public let messages: KeepTalkingStored<KeepTalkingBatchSignal<UUID, KeepTalkingContextMessage>>
    /// The files of the attachments in the window, by blob ID.
    public let blobRecords: KeepTalkingBatchSignal<String, KeepTalkingBlobRecord>

    private let reader: Reader

    init(
        contextID: UUID,
        scope: KeepTalkingMessageRange,
        pageSize: Int,
        maxLoaded: Int,
        in store: any KeepTalkingLocalStore
    ) {
        let reader = Reader(
            contextID: contextID, scope: scope, pageSize: pageSize, maxLoaded: maxLoaded, store: store)
        self.contextID = contextID
        self.scope = scope
        self.reader = reader
        position = reader.position
        blobRecords = reader.blobRecords
        messages = KeepTalkingStored(
            KeepTalkingBatchSignal { $0 === $1 }, in: store,
            watching: [KeepTalkingContextMessage.self, KeepTalkingContextAttachment.self, KeepTalkingBlobRecord.self],
            isWanted: { reader.wanted != nil }
        ) { missed, rows in
            try await reader.read(missed, into: rows)
        }
    }

    /// The row's place in its conversation, as the store holds it.
    public func key(for messageID: UUID) -> KeepTalkingMessageKey? {
        reader.key(for: messageID)
    }

    /// Returns once the rows answer `focus`, or a later request. Rows already here are kept when the new range touches
    /// them, and replaced when it doesn't. Asking for what is shown does nothing.
    public func show(_ focus: Focus) async throws {
        guard reader.request(focus) else { return }
        try await messages.caughtUp(lane: .interactive)
    }
}

extension KeepTalkingMessageWindow {
    fileprivate final class Reader: Sendable {
        typealias Rows = KeepTalkingBatchSignal<UUID, KeepTalkingContextMessage>

        private struct State {
            var keys: [UUID: KeepTalkingMessageKey] = [:]
            var wanted: Focus?
        }

        /// The window as it is about to be.
        private struct Draft {
            struct Row {
                let id: UUID
                let key: KeepTalkingMessageKey
                let isToolHint: Bool
            }

            var position: Position
            var rows: [Row]
            var read = KeepTalkingMessagePage()

            mutating func add(_ page: KeepTalkingMessagePage) {
                read.messages += page.messages
                read.keysByID.merge(page.keysByID) { $1 }
                read.blobRecords.merge(page.blobRecords) { $1 }
                let added = page.messages.compactMap { message -> Row? in
                    guard let id = message.id, let key = page.keysByID[id] else { return nil }
                    return Row(id: id, key: key, isToolHint: message.type.isToolHint)
                }
                let ids = Set(added.map(\.id))
                rows = (rows.filter { !ids.contains($0.id) } + added).sorted { $0.key < $1.key }
            }

            func count(before key: KeepTalkingMessageKey) -> Int {
                rows.count { $0.key < key && !$0.isToolHint }
            }

            func count(after key: KeepTalkingMessageKey) -> Int {
                rows.count { $0.key > key && !$0.isToolHint }
            }

            /// Ends the range at the page's far row when there are more rows past it.
            mutating func end(older page: KeepTalkingMessagePage, in scope: KeepTalkingMessageRange) {
                position.hasOlder = page.hasMore
                let first = page.messages.compactMap { $0.id.flatMap { page.keysByID[$0] } }.min()
                position.range.lower = page.hasMore ? first.map { .before($0) } ?? scope.lower : scope.lower
            }

            mutating func end(newer page: KeepTalkingMessagePage, in scope: KeepTalkingMessageRange) {
                position.hasNewer = page.hasMore
                let last = page.messages.compactMap { $0.id.flatMap { page.keysByID[$0] } }.max()
                position.range.upper = page.hasMore ? last.map { .after($0) } ?? scope.upper : scope.upper
            }

            /// Drops rows from the end farther from the focus until no more than `limit` are left. Tool hints don't
            /// count, as in a page.
            mutating func trim(to limit: Int, focusKey: KeepTalkingMessageKey?) {
                var excess = rows.count { !$0.isToolHint } - limit
                guard excess > 0 else { return }
                let dropsOlder =
                    switch position.focus {
                        case .oldest: false
                        case .around: focusKey.map { count(before: $0) > count(after: $0) } ?? true
                        case .latest, nil: true
                    }
                while excess > 0, let row = dropsOlder ? rows.first : rows.last {
                    if !row.isToolHint { excess -= 1 }
                    if dropsOlder { rows.removeFirst() } else { rows.removeLast() }
                }
                if dropsOlder {
                    position.hasOlder = true
                    if let first = rows.first { position.range.lower = .before(first.key) }
                } else {
                    position.hasNewer = true
                    if let last = rows.last { position.range.upper = .after(last.key) }
                }
            }
        }

        let position = KeepTalkingStateSignal(Position())
        let blobRecords = KeepTalkingBatchSignal<String, KeepTalkingBlobRecord> {
            $0.availability == $1.availability && $0.relativePath == $1.relativePath
                && $0.receivedBytes == $1.receivedBytes && $0.byteCount == $1.byteCount
                && $0.mimeType == $1.mimeType
        }

        private let contextID: UUID
        private let scope: KeepTalkingMessageRange
        private let pageSize: Int
        private let maxLoaded: Int
        private let store: any KeepTalkingLocalStore
        private let state = NIOLockedValueBox(State())

        init(
            contextID: UUID, scope: KeepTalkingMessageRange, pageSize: Int, maxLoaded: Int,
            store: any KeepTalkingLocalStore
        ) {
            self.contextID = contextID
            self.scope = scope
            self.pageSize = pageSize
            self.maxLoaded = maxLoaded
            self.store = store
        }

        var wanted: Focus? { state.withLockedValue { $0.wanted } }

        func key(for messageID: UUID) -> KeepTalkingMessageKey? {
            state.withLockedValue { $0.keys[messageID] }
        }

        /// Whether the caller has a read to wait for.
        func request(_ focus: Focus) -> Bool {
            let position = position.current
            let isShown =
                switch focus {
                    case .latest: position.focus == focus && !position.hasNewer
                    case .oldest: position.focus == focus && !position.hasOlder
                    case .around: position.focus == focus
                }
            return state.withLockedValue { state in
                if state.wanted == nil, isShown { return false }
                state.wanted = focus
                return true
            }
        }

        func read(_ missed: KeepTalkingRowChanges, into rows: Rows) async throws {
            if let focus = wanted {
                defer { state.withLockedValue { if $0.wanted == focus { $0.wanted = nil } } }
                let wasShown = position.current.focus != nil
                do {
                    try await move(to: focus, in: rows)
                } catch {
                    // Whoever waits for the answer hears that there is none.
                    if wasShown { position.mutate { $0.focus = focus } }
                    throw error
                }
                // Everything in the first range was read after every write in `missed`.
                guard wasShown else { return }
            }
            guard !missed.isEmpty, position.current.focus != nil else { return }
            try await follow(missed, in: rows)
        }

        // MARK: - Moving the range

        private func move(to focus: Focus, in rows: Rows) async throws {
            var draft = draft(of: rows)
            let isShown = draft.position.focus != nil
            draft.position.focus = focus
            var focusKey: KeepTalkingMessageKey?
            switch focus {
                case .latest:
                    if !isShown || draft.position.hasNewer {
                        let beyond =
                            isShown
                            ? KeepTalkingMessageRange(lower: draft.position.range.upper, upper: scope.upper) : scope
                        let page = try await page(of: beyond, toward: .backward, limit: pageSize)
                        if !isShown || page.hasMore { draft.rows = [] }
                        draft.add(page)
                        draft.position.hasNewer = false
                        draft.position.range.upper = scope.upper
                        if !isShown || page.hasMore { draft.end(older: page, in: scope) }
                    }
                case .oldest:
                    if !isShown || draft.position.hasOlder {
                        let beyond =
                            isShown
                            ? KeepTalkingMessageRange(lower: scope.lower, upper: draft.position.range.lower) : scope
                        let page = try await page(of: beyond, toward: .forward, limit: pageSize)
                        if !isShown || page.hasMore { draft.rows = [] }
                        draft.add(page)
                        draft.position.hasOlder = false
                        draft.position.range.lower = scope.lower
                        if !isShown || page.hasMore { draft.end(newer: page, in: scope) }
                    }
                case .around(let id):
                    focusKey = try await storedKey(of: id)
                    if let key = focusKey {
                        try await surround(key, keepingRows: isShown && draft.position.range.contains(key), in: &draft)
                    }
            }
            draft.trim(to: maxLoaded, focusKey: focusKey)
            publish(draft, in: rows)
        }

        private func surround(
            _ key: KeepTalkingMessageKey, keepingRows: Bool, in draft: inout Draft
        ) async throws {
            if !keepingRows {
                draft.rows = []
                draft.position.range = KeepTalkingMessageRange(lower: .before(key), upper: .before(key))
                (draft.position.hasOlder, draft.position.hasNewer) = (true, true)
            }
            let older = pageSize - draft.count(before: key)
            if older > 0, draft.position.hasOlder {
                let page = try await page(
                    of: KeepTalkingMessageRange(lower: scope.lower, upper: draft.position.range.lower),
                    toward: .backward, limit: older)
                draft.add(page)
                draft.end(older: page, in: scope)
            }
            let newer = pageSize - draft.count(after: key)
            if newer > 0, draft.position.hasNewer {
                let page = try await page(
                    of: KeepTalkingMessageRange(lower: draft.position.range.upper, upper: scope.upper),
                    toward: .forward, limit: newer)
                draft.add(page)
                draft.end(newer: page, in: scope)
            }
        }

        private func storedKey(of messageID: UUID) async throws -> KeepTalkingMessageKey? {
            if let key = key(for: messageID) { return key }
            let key = try await KeepTalkingMessagingActuator.messageKeys(for: [messageID], in: contextID)(
                store.database)[messageID]
            return key.flatMap { scope.contains($0) ? $0 : nil }
        }

        // MARK: - Following writes

        private func follow(_ missed: KeepTalkingRowChanges, in rows: Rows) async throws {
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

            var draft = draft(of: rows)
            let focusKey: KeepTalkingMessageKey? =
                if case .around(let id) = draft.position.focus { key(for: id) } else { nil }
            if readsRange {
                let isOldest = draft.position.focus == .oldest
                let page = try await page(
                    of: draft.position.range, toward: isOldest ? .forward : .backward, limit: maxLoaded)
                draft.rows = []
                draft.add(page)
                if page.hasMore {
                    if isOldest { draft.end(newer: page, in: scope) } else { draft.end(older: page, in: scope) }
                }
                publish(draft, in: rows)
            } else if !written.isEmpty {
                var page = try await KeepTalkingMessagingActuator.messages(
                    withIDs: written, in: contextID, attachments: .rowsAndBlobRecords
                )(store.database)
                page.messages.removeAll { row in
                    !(row.id.flatMap { page.keysByID[$0] }.map(draft.position.range.contains) ?? false)
                }
                draft.rows.removeAll { written.contains($0.id) }
                draft.add(page)
                draft.trim(to: maxLoaded, focusKey: focusKey)
                publish(draft, in: rows)
            }
            if !missed[KeepTalkingBlobRecord.self].isEmpty {
                try await readBlobRecords(of: rows.current)
            }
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
            of range: KeepTalkingMessageRange, toward direction: KeepTalkingMessagePageDirection, limit: Int
        ) async throws -> KeepTalkingMessagePage {
            try await KeepTalkingMessagingActuator.messagePage(
                in: contextID, range: range, direction: direction, limit: limit,
                attachments: .rowsAndBlobRecords, counting: .excludingToolHints
            )(store.database)
        }

        private func draft(of rows: Rows) -> Draft {
            let keys = state.withLockedValue { $0.keys }
            return Draft(
                position: position.current,
                rows: rows.current.compactMap { message in
                    guard let id = message.id, let key = keys[id] else { return nil }
                    return .init(id: id, key: key, isToolHint: message.type.isToolHint)
                })
        }

        private func publish(_ draft: Draft, in rows: Rows) {
            let staying = Set(draft.rows.map(\.id))
            var batch: [UUID: KeepTalkingContextMessage?] = [:]
            for id in rows.keys where !staying.contains(id) { batch.updateValue(nil, forKey: id) }
            for message in draft.read.messages {
                if let id = message.id, staying.contains(id) { batch.updateValue(message, forKey: id) }
            }
            state.withLockedValue { state in
                state.keys = Dictionary(draft.rows.map { ($0.id, $0.key) }) { first, _ in first }
            }

            var referenced: Set<String> = []
            for id in staying {
                let message: KeepTalkingContextMessage? = batch[id] ?? rows[id]
                referenced.formUnion((message?.$attachments.value ?? []).map(\.blobID))
            }
            var blobs: [String: KeepTalkingBlobRecord?] = [:]
            for (id, record) in draft.read.blobRecords where referenced.contains(id) {
                blobs.updateValue(record, forKey: id)
            }
            for id in blobRecords.keys where !referenced.contains(id) { blobs.updateValue(nil, forKey: id) }

            blobRecords.send(blobs)
            rows.send(batch, order: draft.rows.map(\.id))
            position.send(draft.position)
        }
    }
}
