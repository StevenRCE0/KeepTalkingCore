import Foundation

public protocol KeepTalkingObservable: Sendable {
    associatedtype Value: Sendable

    @discardableResult
    func observe(_ handler: @escaping @Sendable (Value) -> Void) -> KeepTalkingSignalSubscription

    var values: AsyncStream<Value> { get }
}
