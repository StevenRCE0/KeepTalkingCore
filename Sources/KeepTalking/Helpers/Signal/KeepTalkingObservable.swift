import Foundation

public protocol KeepTalkingObservable: Sendable {
    associatedtype Output: Sendable

    @discardableResult
    func observe(_ handler: @escaping @Sendable (Output) -> Void) -> KeepTalkingSignalSubscription

    var values: AsyncStream<Output> { get }
}
