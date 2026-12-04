import Foundation
import NIOConcurrencyHelpers
import Observation

public final class KeepTalkingStateSignal<Value: Sendable>: KeepTalkingObservable, Observable, Sendable {
    public typealias Subscription = KeepTalkingSignalSubscription

    private let signal = KeepTalkingSignal<Value>()
    private let state: NIOLockedValueBox<Value>
    private let registrar = ObservationRegistrar()

    public init(_ initial: Value) {
        state = NIOLockedValueBox(initial)
    }

    public var current: Value {
        registrar.access(self, keyPath: \.current)
        return state.withLockedValue { $0 }
    }

    // Call only after releasing the lock: onChange runs inline on the producer and may read current.
    private func notifyObservers() {
        registrar.willSet(self, keyPath: \.current)
        registrar.didSet(self, keyPath: \.current)
    }

    @discardableResult
    public func observe(
        _ handler: @escaping @Sendable (Value) -> Void
    ) -> Subscription {
        state.withLockedValue { current in
            signal.register(
                .init(id: UUID(), handler: handler, finish: nil, replay: current)
            )
        }
    }

    public var values: AsyncStream<Value> {
        state.withLockedValue { current in
            signal.makeStream(replay: current)
        }
    }

    func send(_ value: Value) {
        state.withLockedValue { current in
            current = value
            signal.send(value)
        }
        notifyObservers()
    }

    @discardableResult
    func mutate<Result>(
        _ body: (inout Value) -> (result: Result, emit: Bool)
    ) -> Result {
        let outcome = state.withLockedValue { current -> (result: Result, emit: Bool) in
            let (result, emit) = body(&current)
            if emit {
                signal.send(current)
            }
            return (result, emit)
        }
        if outcome.emit {
            notifyObservers()
        }
        return outcome.result
    }
}

extension KeepTalkingStateSignal where Value: Equatable {
    @discardableResult
    func send(ifChanged value: Value) -> Bool {
        let changed: Bool = state.withLockedValue { current in
            guard current != value else { return false }
            current = value
            signal.send(value)
            return true
        }
        if changed { notifyObservers() }
        return changed
    }
}
