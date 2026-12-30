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
    private let isSame: @Sendable (Value, Value) -> Bool

    public init(isSame: @escaping @Sendable (Value, Value) -> Bool) {
        self.isSame = isSame
    }

    public convenience init() where Value: Equatable {
        self.init(isSame: ==)
    }

    public var keys: [Key] { order.current }

    public var current: [Value] {
        _ = batches.current
        return state.withLockedValue { $0.ordered }
    }

    public var version: Int { batches.current }

    public func signal(for key: Key) -> KeepTalkingStateSignal<Value?>? {
        if let entry = state.withLockedValue({ $0.entries[key] }) { return entry }
        _ = order.current
        return nil
    }

    @discardableResult
    public func observe(
        _ handler: @escaping @Sendable (Batch) -> Void
    ) -> KeepTalkingSignalSubscription {
        state.withLockedValue { state in
            let replay = state.entries.mapValues { $0.current }
            return state.subscribers().register(.init(id: UUID(), handler: handler, finish: nil, replay: replay))
        }
    }

    public var values: AsyncStream<Batch> {
        state.withLockedValue { state in
            let replay = state.entries.mapValues { $0.current }
            return state.subscribers().makeStream(replay: replay)
        }
    }

    /// Sets and removes entries together. An entry set to the value it has isn't part of the batch. Without `order`,
    /// entries keep their places and new ones go last.
    func send(_ batch: Batch, order newOrder: [Key]? = nil) {
        writing.withLock { apply(batch, order: newOrder) }
    }

    /// Changes one entry.
    func mutate(_ key: Key, _ body: (inout Value?) -> Void) {
        writing.withLock {
            var value = state.withLockedValue { $0.entries[key]?.current } ?? nil
            body(&value)
            apply([key: value], order: nil)
        }
    }

    private func apply(_ batch: Batch, order newOrder: [Key]?) {
        var changed: Batch = [:]
        var updates: [(entry: KeepTalkingStateSignal<Value?>, value: Value?)] = []
        var arrived: [Key] = []
        let keys = state.withLockedValue { state -> [Key] in
            for (key, value) in batch {
                switch (state.entries[key], value) {
                    case (nil, nil):
                        continue
                    case (nil, let value?):
                        state.entries[key] = KeepTalkingStateSignal<Value?>(value) { _, _ in false }
                        arrived.append(key)
                    case (let entry?, nil):
                        state.entries[key] = nil
                        updates.append((entry, nil))
                    case (let entry?, let value?):
                        if let old = entry.current, isSame(old, value) { continue }
                        updates.append((entry, value))
                }
                changed.updateValue(value, forKey: key)
            }
            return (newOrder ?? order.current + arrived).filter { state.entries[$0] != nil }
        }
        guard !changed.isEmpty || keys != order.current else { return }
        // Each entry's readers first, outside the state lock: a reader woken here may read this signal.
        for update in updates { update.entry.send(update.value) }
        state.withLockedValue { state in
            state.ordered = keys.compactMap { state.entries[$0]?.current ?? nil }
            if !changed.isEmpty { state.hub?.send(changed) }
        }
        order.send(keys)
        batches.mutate { $0 += 1 }
    }
}
