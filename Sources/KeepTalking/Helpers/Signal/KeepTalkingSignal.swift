import Foundation

public final class KeepTalkingSignal<Value: Sendable>: KeepTalkingObservable, Sendable {
    public typealias Subscription = KeepTalkingSignalSubscription

    struct Subscriber: Sendable {
        let id: UUID
        let handler: @Sendable (Value) -> Void
        let finish: (@Sendable () -> Void)?
        let replay: Value?
    }

    enum Command: Sendable {
        case emit(Value)
        case subscribe(Subscriber)
        case unsubscribe(UUID)
    }

    private let hub: AsyncStream<Command>.Continuation

    public init() {
        let (stream, continuation) = AsyncStream<Command>.makeStream(
            bufferingPolicy: .unbounded
        )
        hub = continuation
        Task.detached(priority: .userInitiated) {
            await Self.pump(stream)
        }
    }

    deinit {
        hub.finish()
    }

    private static func pump(_ stream: AsyncStream<Command>) async {
        var subscribers: [UUID: Subscriber] = [:]
        var order: [UUID] = []
        for await command in stream {
            switch command {
                case .emit(let value):
                    for id in order {
                        subscribers[id]?.handler(value)
                    }
                case .subscribe(let subscriber):
                    subscribers[subscriber.id] = subscriber
                    order.append(subscriber.id)
                    if let replay = subscriber.replay {
                        subscriber.handler(replay)
                    }
                case .unsubscribe(let id):
                    if subscribers.removeValue(forKey: id) != nil {
                        order.removeAll { $0 == id }
                    }
            }
        }
        for id in order {
            subscribers[id]?.finish?()
        }
    }

    @discardableResult
    public func observe(
        _ handler: @escaping @Sendable (Value) -> Void
    ) -> Subscription {
        register(Subscriber(id: UUID(), handler: handler, finish: nil, replay: nil))
    }

    public var values: AsyncStream<Value> {
        makeStream(replay: nil)
    }

    func send(_ value: Value) {
        hub.yield(.emit(value))
    }

    func register(_ subscriber: Subscriber) -> Subscription {
        hub.yield(.subscribe(subscriber))
        let hub = self.hub
        let id = subscriber.id
        return Subscription { hub.yield(.unsubscribe(id)) }
    }

    func makeStream(replay: Value?) -> AsyncStream<Value> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let subscription = register(
                Subscriber(
                    id: UUID(),
                    handler: { continuation.yield($0) },
                    finish: { continuation.finish() },
                    replay: replay
                )
            )
            continuation.onTermination = { _ in subscription.cancel() }
        }
    }
}
