import Foundation

/// A signal made of atomic ones, one per key, that sends differences: the first batch a subscriber gets holds every
/// entry, and each later one only the entries that changed together, with nil for one that went away. Applying the
/// batches in order gives the current entries.
public protocol KeepTalkingDifferential<Key, Value>: KeepTalkingObservable where Output == [Key: Value?] {
    associatedtype Key: Hashable & Sendable
    associatedtype Value: Sendable

    /// The keys in order. A reader is woken when an entry arrives, leaves or moves.
    var keys: [Key] { get }
    /// Every value in key order. A reader is woken by any batch.
    var current: [Value] { get }
    /// How many batches have been sent.
    var version: Int { get }
    /// One entry's own signal: its value, then nil once it has gone. Nil for a key that isn't here, and the reader is
    /// woken when the keys change.
    func signal(for key: Key) -> KeepTalkingStateSignal<Value?>?
}

extension KeepTalkingDifferential {
    /// One entry. A reader is woken by that entry alone.
    public subscript(key: Key) -> Value? {
        signal(for: key)?.current ?? nil
    }

    public subscript(key: Key?) -> Value? {
        key.flatMap { self[$0] }
    }
}
