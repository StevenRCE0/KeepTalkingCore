import FluentKit
import Foundation
import NIOConcurrencyHelpers
import Observation

public typealias KeepTalkingTableSignal<Row: Model & Sendable> = KeepTalkingStored<KeepTalkingBatchSignal<UUID, Row>>
where Row.IDValue == UUID

/// A signal whose value lives in the database: differential when the signal it keeps is. It follows every committed write to the tables it watches and reads
/// again only what those writes touched; nobody tells it that something changed. It first reads when first used.
@dynamicMemberLookup
public final class KeepTalkingStored<Signal: Sendable>: Observable, Sendable {
    /// Brings `signal` up to date, given what was written since the last read.
    typealias Read = @Sendable (_ missed: KeepTalkingRowChanges, _ signal: Signal) async throws -> Void

    private struct Reads {
        var cursor: KeepTalkingRowLog.Cursor?
        var isLoaded = false
        var isFollowing = false
        var running: Task<Void, any Error>?
        var next: Task<Void, any Error>?
        var nextLane = KeepTalkingDatabaseLane.background
        var settling: Task<Void, Never>?
        var subscription: KeepTalkingSignalSubscription?
    }

    private let followed: Signal
    private let log: KeepTalkingRowLog
    private let tables: Set<String>
    private let read: Read
    private let isWanted: @Sendable () -> Bool
    private let settle: Duration
    private let reads = NIOLockedValueBox(Reads())
    private let registrar = ObservationRegistrar()

    init(
        _ signal: Signal,
        in store: any KeepTalkingLocalStore,
        watching tables: [any Model.Type],
        settle: Duration = .milliseconds(150),
        isWanted: @escaping @Sendable () -> Bool = { false },
        read: @escaping Read
    ) {
        followed = signal
        log = store.rowLog
        self.tables = Set(tables.map { $0.schema })
        self.read = read
        self.isWanted = isWanted
        self.settle = settle
    }

    deinit {
        reads.withLockedValue { $0.subscription?.cancel() }
    }

    public var signal: Signal {
        follow()
        return followed
    }

    public subscript<Member>(dynamicMember member: KeyPath<Signal, Member>) -> Member {
        signal[keyPath: member]
    }

    /// Whether the first read has been published.
    public var isLoaded: Bool {
        follow()
        registrar.access(self, keyPath: \.isLoaded)
        return reads.withLockedValue { $0.isLoaded }
    }

    /// Returns once every write committed before the call is in the signal. Reads never overlap, and nothing is read
    /// when nothing was written.
    public func caughtUp(lane: KeepTalkingDatabaseLane? = nil) async throws {
        follow()
        let lane = lane ?? .current
        let next = reads.withLockedValue { reads -> Task<Void, any Error> in
            reads.nextLane = min(reads.nextLane, lane)
            if let next = reads.next { return next }
            let task = Task { [running = reads.running] in
                _ = await running?.result
                let lane = self.reads.withLockedValue { reads in
                    defer { reads.nextLane = .background }
                    reads.running = reads.next
                    reads.next = nil
                    return reads.nextLane
                }
                try await self.readMissed(lane: lane)
            }
            reads.next = task
            return task
        }
        try await next.value
    }

    private func readMissed(lane: KeepTalkingDatabaseLane) async throws {
        let missed = log.missed(in: tables, since: reads.withLockedValue { $0.cursor })
        if !missed.changes.isEmpty || isWanted() {
            try await withDatabaseLane(lane) { try await read(missed.changes, followed) }
        }
        let loaded = reads.withLockedValue { reads in
            defer { reads.isLoaded = true }
            reads.cursor = missed.cursor
            return !reads.isLoaded
        }
        if loaded {
            registrar.willSet(self, keyPath: \.isLoaded)
            registrar.didSet(self, keyPath: \.isLoaded)
        }
    }

    private func follow() {
        let starts = reads.withLockedValue { reads in
            defer { reads.isFollowing = true }
            return !reads.isFollowing
        }
        guard starts else { return }
        let subscription = log.writes.observe { [weak self, tables] written in
            guard written.touches(tables) else { return }
            self?.readAfterSettling()
        }
        reads.withLockedValue { $0.subscription = subscription }
        Task { try? await caughtUp(lane: .utility) }
    }

    private func readAfterSettling() {
        reads.withLockedValue { reads in
            guard reads.settling == nil else { return }
            reads.settling = Task { [weak self, settle] in
                try? await Task.sleep(for: settle)
                self?.reads.withLockedValue { $0.settling = nil }
                try? await self?.caughtUp(lane: .utility)
            }
        }
    }
}

extension KeepTalkingStored: KeepTalkingObservable, KeepTalkingDifferential where Signal: KeepTalkingDifferential {
    public var keys: [Signal.Key] { signal.keys }
    public var current: [Signal.Value] { signal.current }
    public var version: Int { signal.version }

    public func signal(for key: Signal.Key) -> KeepTalkingStateSignal<Signal.Value?> {
        signal.signal(for: key)
    }

    @discardableResult
    public func observe(
        _ handler: @escaping @Sendable ([Signal.Key: Signal.Value?]) -> Void
    ) -> KeepTalkingSignalSubscription {
        signal.observe(handler)
    }

    public var values: AsyncStream<[Signal.Key: Signal.Value?]> { signal.values }

    /// The entry, once what is stored for it has been read.
    public func value(for key: Signal.Key, lane: KeepTalkingDatabaseLane? = nil) async throws -> Signal.Value? {
        _ = signal.signal(for: key)
        try await caughtUp(lane: lane)
        return self[key]
    }
}

extension KeepTalkingStored {
    /// One value per key, read when the key is first asked for and again when a write touches it. `touched` names
    /// the keys that writes affect, or nil when it can't tell.
    static func entries<Key, Value>(
        in store: any KeepTalkingLocalStore,
        watching tables: [any Model.Type],
        isSame: @escaping @Sendable (Value, Value) -> Bool,
        touched: @escaping @Sendable (KeepTalkingRowChanges) async throws -> Set<Key>?,
        read: @escaping @Sendable (Key) async throws -> Value?
    ) -> KeepTalkingStored where Signal == KeepTalkingBatchSignal<Key, Value> {
        let keys = NIOLockedValueBox((wanted: Set<Key>(), read: Set<Key>()))
        let entries = KeepTalkingBatchSignal<Key, Value>(isSame: isSame)
        let stored = KeepTalkingStored(
            entries, in: store, watching: tables, isWanted: { keys.withLockedValue { !$0.wanted.isEmpty } }
        ) { missed, entries in
            let (wanted, known) = keys.withLockedValue { ($0.wanted, $0.read) }
            var stale = wanted
            if !missed.isEmpty, !known.isEmpty {
                stale.formUnion(try await touched(missed)?.intersection(known) ?? known)
            }
            var batch: [Key: Value?] = [:]
            for key in stale { batch.updateValue(try await read(key), forKey: key) }
            keys.withLockedValue { keys in
                keys.read.formUnion(wanted)
                keys.wanted.subtract(wanted)
            }
            entries.send(batch)
        }
        entries.whenWanted { [weak stored] key in
            let needsRead = keys.withLockedValue { keys in
                guard !keys.read.contains(key) else { return false }
                return keys.wanted.insert(key).inserted
            }
            guard needsRead else { return }
            Task { try? await stored?.caughtUp(lane: .utility) }
        }
        return stored
    }

    /// The rows of `Row`'s table that `query` keeps, by ID. A change to a `related` table reads them all again.
    static func table<Row: Model & Equatable & Sendable>(
        _ row: Row.Type = Row.self,
        in store: any KeepTalkingLocalStore,
        related: [any Model.Type] = [],
        query: @escaping @Sendable (QueryBuilder<Row>) -> QueryBuilder<Row> = { $0 }
    ) -> KeepTalkingStored where Signal == KeepTalkingBatchSignal<UUID, Row>, Row.IDValue == UUID {
        KeepTalkingStored(
            KeepTalkingBatchSignal(), in: store, watching: [Row.self] + related
        ) { missed, rows in
            let stored = query(Row.query(on: store.database))
            let isWhole = !stored.query.sorts.isEmpty || !stored.query.limits.isEmpty
            guard case .rows(let ids) = missed[Row.self], !isWhole, related.allSatisfy({ missed[$0].isEmpty }) else {
                let all = try await stored.all()
                var batch = Dictionary(rows.keys.map { ($0, Row?.none) }) { first, _ in first }
                for row in all { batch.updateValue(row, forKey: try row.requireID()) }
                return rows.send(batch, order: try all.map { try $0.requireID() })
            }
            var batch = Dictionary(ids.map { ($0, Row?.none) }) { first, _ in first }
            for row in try await stored.filter(\._$id ~~ ids).all() {
                batch.updateValue(row, forKey: try row.requireID())
            }
            rows.send(batch)
        }
    }
}
