import Foundation
import NIOConcurrencyHelpers

/// A state signal whose value is read from the database. `refresh()` returns
/// once a read that began after the call has been published, and reads never
/// overlap, so an older one can't replace a newer one.
public final class KeepTalkingStoredStateSignal<Value: Sendable & Equatable>: Sendable {
    public let signal: KeepTalkingStateSignal<Value>
    private let read: @Sendable () async throws -> Value
    private let refreshes = NIOLockedValueBox(Refreshes())

    private struct Refreshes {
        var running: Task<Void, Never>?
        var next: Task<Void, Never>?
    }

    init(_ initial: Value, read: @escaping @Sendable () async throws -> Value) {
        signal = KeepTalkingStateSignal(initial)
        self.read = read
    }

    public var current: Value { signal.current }

    public func refresh() async {
        let next = refreshes.withLockedValue { state -> Task<Void, Never> in
            if let next = state.next { return next }
            let task = Task { [running = state.running] in
                await running?.value
                self.refreshes.withLockedValue { state in
                    state.running = state.next
                    state.next = nil
                }
                guard let value = try? await self.read() else { return }
                self.signal.send(ifChanged: value)
            }
            state.next = task
            return task
        }
        await next.value
    }
}
