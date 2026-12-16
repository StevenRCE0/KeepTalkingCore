import Foundation

/// Loads a value once per key, however many callers ask at the same time.
public actor KeepTalkingSharedCache<Key: Hashable & Sendable, Value: Sendable> {
    private var loads: [Key: Task<Value, any Error>] = [:]
    private let load: @Sendable (Key) async throws -> Value

    public init(load: @escaping @Sendable (Key) async throws -> Value) {
        self.load = load
    }

    public func value(for key: Key) async throws -> Value {
        if let running = loads[key] { return try await running.value }
        let task = Task { [load] in try await load(key) }
        loads[key] = task
        do {
            return try await task.value
        } catch {
            if loads[key] == task { loads[key] = nil }
            throw error
        }
    }

    public func set(_ value: Value, for key: Key) {
        loads[key] = Task { value }
    }

    public func drop(_ key: Key) {
        loads[key] = nil
    }

    public func dropAll() {
        loads.removeAll()
    }
}
