import Foundation
import NIOConcurrencyHelpers
import Observation

/// One current value. Sending a value that is the same as the current one does nothing.
public final class KeepTalkingStateSignal<Value: Sendable>: KeepTalkingObservable, Observable, Sendable {
    public typealias Subscription = KeepTalkingSignalSubscription

    private struct State {
        var value: Value
        var hub: KeepTalkingSignal<Value>?

        mutating func subscribers() -> KeepTalkingSignal<Value> {
            if let hub { return hub }
            let created = KeepTalkingSignal<Value>()
            hub = created
            return created
        }
    }

    private let state: NIOLockedValueBox<State>
    private let isSame: @Sendable (Value, Value) -> Bool
    private let registrar = ObservationRegistrar()

    public init(_ initial: Value, isSame: @escaping @Sendable (Value, Value) -> Bool) {
        state = NIOLockedValueBox(State(value: initial))
        self.isSame = isSame
    }

    public convenience init(_ initial: Value) where Value: Equatable {
        self.init(initial) { $0 == $1 }
    }

    public var current: Value {
        registrar.access(self, keyPath: \.current)
        return state.withLockedValue { $0.value }
    }

    /// Reads the value without registering an observation dependency.
    var rawValue: Value {
        state.withLockedValue { $0.value }
    }

    /// Updates the value and notifies subscribers without firing `ObservationRegistrar` yet.
    @discardableResult
    func replace(_ value: Value) -> Bool {
        state.withLockedValue { state in
            guard !isSame(state.value, value) else { return false }
            state.value = value
            state.hub?.send(value)
            return true
        }
    }

    func notifyObservers() {
        registrar.willSet(self, keyPath: \.current)
        registrar.didSet(self, keyPath: \.current)
    }

    @discardableResult
    public func observe(
        _ handler: @escaping @Sendable (Value) -> Void
    ) -> Subscription {
        state.withLockedValue { state in
            state.subscribers().register(.init(id: UUID(), handler: handler, finish: nil, replay: state.value))
        }
    }

    public var values: AsyncStream<Value> {
        state.withLockedValue { state in
            state.subscribers().makeStream(replay: state.value)
        }
    }

    /// Whether `value` differed from the current one.
    @discardableResult
    func send(_ value: Value) -> Bool {
        change { $0 = value }.changed
    }

    @discardableResult
    func mutate<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        try change(body).result
    }

    private func change<Result>(_ body: (inout Value) throws -> Result) rethrows -> (result: Result, changed: Bool) {
        let outcome = try state.withLockedValue { state -> (result: Result, changed: Bool) in
            let old = state.value
            let result = try body(&state.value)
            guard !isSame(old, state.value) else { return (result, false) }
            state.hub?.send(state.value)
            return (result, true)
        }
        // After the lock: an observer's onChange runs inline on the producer and may read `current`.
        if outcome.changed {
            registrar.willSet(self, keyPath: \.current)
            registrar.didSet(self, keyPath: \.current)
        }
        return outcome
    }
}
