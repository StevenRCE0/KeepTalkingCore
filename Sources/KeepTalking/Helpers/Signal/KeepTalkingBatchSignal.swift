import Foundation
import NIOConcurrencyHelpers

/// State signals by key, changed together: the differential signal for state kept in memory.
public final class KeepTalkingBatchSignal<Key: Hashable & Sendable, Value: Sendable>: KeepTalkingDifferential, Sendable
{
    public typealias Batch = [Key: Value?]

    private struct State {
        var entries: [Key: KeepTalkingStateSignal<Value?>] = [:]
        var ordered: [Value] = []
        var hub: KeepTalkingSignal<Batch>?

        mutating func subscribers() -> KeepTalkingSignal<Batch> {
            if let hub { return hub }
            let created = KeepTalkingSignal<Batch>()
            hub = created
            return created
        }
    }

    private let state = NIOLockedValueBox(State())
    private let order = KeepTalkingStateSignal<[Key]>([])
    private let batches = KeepTalkingStateSignal(0)
    private let writing = NIOLock()
    private let wanted = NIOLockedValueBox<(@Sendable (Key) -> Void)?>(nil)
    private let isSame: @Sendable (Value, Value) -> Bool

    public init(isSame: @escaping @Sendable (Value, Value) -> Bool) {
        self.isSame = isSame
    }

    public convenience init() where Value: Equatable {
        self.init { $0 == $1 }
    }

    public var keys: [Key] { order.current }

    public var current: [Value] {
        _ = batches.current
        return state.withLockedValue { $0.ordered }
    }

    public var version: Int { batches.current }

    public func signal(for key: Key) -> KeepTalkingStateSignal<Value?> {
        let (entry, isNew) = state.withLockedValue { state -> (KeepTalkingStateSignal<Value?>, Bool) in
            if let entry = state.entries[key] { return (entry, false) }
            let waiting = KeepTalkingStateSignal<Value?>(nil) { _, _ in false }
            state.entries[key] = waiting
            return (waiting, true)
        }
        if isNew { wanted.withLockedValue { $0 }?(key) }
        return entry
    }

    /// Calls `handler` with each key the first time it is read while it has no entry.
    func whenWanted(_ handler: @escaping @Sendable (Key) -> Void) {
        wanted.withLockedValue { $0 = handler }
    }

    @discardableResult
    public func observe(
        _ handler: @escaping @Sendable (Batch) -> Void
    ) -> KeepTalkingSignalSubscription {
        state.withLockedValue { state in
            let replay: Batch = state.entries.compactMapValues { $0.rawValue }.mapValues { $0 }
            return state.subscribers().register(.init(id: UUID(), handler: handler, finish: nil, replay: replay))
        }
    }

    public var values: AsyncStream<Batch> {
        state.withLockedValue { state in
            let replay: Batch = state.entries.compactMapValues { $0.rawValue }.mapValues { $0 }
            return state.subscribers().makeStream(replay: replay)
        }
    }

    /// Sets and removes entries together. An entry set to the value it has isn't part of the batch. Without `order`,
    /// entries keep their places and new ones go last.
    func send(_ batch: Batch, order newOrder: [Key]? = nil) {
        writing.withLock { apply(batch, order: newOrder) }
    }

    /// Edits the entries as a dictionary. What differs afterwards is sent as one batch.
    @discardableResult
    func mutate<Result>(_ body: (inout [Key: Value]) throws -> Result) rethrows -> Result {
        try writing.withLock {
            let old = state.withLockedValue { $0.entries.compactMapValues { $0.rawValue } }
            var entries = old
            let result = try body(&entries)
            var batch: Batch = [:]
            for key in old.keys where entries[key] == nil { batch.updateValue(nil, forKey: key) }
            for (key, value) in entries { batch.updateValue(value, forKey: key) }
            apply(batch, order: nil)
            return result
        }
    }

    /// Changes one entry.
    func mutate(_ key: Key, _ body: (inout Value?) -> Void) {
        writing.withLock {
            var value = state.withLockedValue { $0.entries[key]?.rawValue } ?? nil
            body(&value)
            apply([key: value], order: nil)
        }
    }

    private func apply(_ batch: Batch, order newOrder: [Key]?) {
        let notifications = state.withLockedValue {
            state -> (entries: [KeepTalkingStateSignal<Value?>], orderChanged: Bool, versionChanged: Bool) in
            var changed: Batch = [:]
            var updates: [(entry: KeepTalkingStateSignal<Value?>, value: Value?)] = []
            var arrived: [Key] = []
            var gone: Set<Key> = []
            for (key, value) in batch {
                let entry = state.entries[key]
                switch (entry?.rawValue ?? nil, value) {
                    case (nil, nil):
                        continue
                    case (let old?, let value?) where isSame(old, value):
                        continue
                    case (nil, _):
                        arrived.append(key)
                        if entry == nil { state.entries[key] = KeepTalkingStateSignal<Value?>(value) { _, _ in false } }
                    case (_, nil):
                        state.entries[key] = nil
                        gone.insert(key)
                    default:
                        break
                }
                if let entry { updates.append((entry, value)) }
                changed.updateValue(value, forKey: key)
            }
            let keys = (newOrder ?? order.rawValue + arrived).filter { !gone.contains($0) }
            let orderChanged = keys != order.rawValue
            guard !changed.isEmpty || orderChanged else { return ([], false, false) }
            var notifiedEntries: [KeepTalkingStateSignal<Value?>] = []
            notifiedEntries.reserveCapacity(updates.count)
            for update in updates {
                if update.entry.replace(update.value) { notifiedEntries.append(update.entry) }
            }
            state.ordered = keys.compactMap { state.entries[$0]?.rawValue ?? nil }
            if !changed.isEmpty { state.hub?.send(changed) }
            let didChangeOrder = order.replace(keys)
            let didChangeVersion = batches.replace(batches.rawValue + 1)
            return (notifiedEntries, didChangeOrder, didChangeVersion)
        }
        // Outside the state lock: every value in the batch is already in place before any observer wakes.
        for entry in notifications.entries { entry.notifyObservers() }
        if notifications.orderChanged { order.notifyObservers() }
        if notifications.versionChanged { batches.notifyObservers() }
    }
}
