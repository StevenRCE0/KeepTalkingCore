import Foundation

/// Insertion-order FIFO bounded dictionary.
///
/// Updates preserve capacity by refreshing an existing key's position or
/// evicting the oldest inserted entry when `capacity` is exceeded.
struct BoundedMap<Key: Hashable, Value> {
    let capacity: Int
    private var storage: [Key: Value] = [:]
    private var order: [Key] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var count: Int { storage.count }
    var isEmpty: Bool { storage.isEmpty }

    subscript(key: Key) -> Value? {
        storage[key]
    }

    mutating func set(_ value: Value, forKey key: Key) {
        if storage[key] != nil {
            order.removeAll { $0 == key }
        }
        storage[key] = value
        order.append(key)

        while order.count > capacity {
            let evicted = order.removeFirst()
            storage.removeValue(forKey: evicted)
        }
    }

    @discardableResult
    mutating func removeValue(forKey key: Key) -> Value? {
        guard let removed = storage.removeValue(forKey: key) else {
            return nil
        }
        order.removeAll { $0 == key }
        return removed
    }

    mutating func removeAll() {
        storage.removeAll()
        order.removeAll()
    }
}

extension BoundedMap: Sendable where Key: Sendable, Value: Sendable {}
