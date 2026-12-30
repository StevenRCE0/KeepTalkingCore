import Foundation

extension KeepTalkingObservable {
    @discardableResult
    public func observeOnMain(
        lane: KeepTalkingDatabaseLane = .utility,
        _ handler: @escaping @MainActor @Sendable (Output) async -> Void
    ) -> KeepTalkingSignalSubscription {
        observe { value in
            // Bound around the Task, not inside it: an async withValue let later values overtake earlier ones on Linux.
            KeepTalkingDatabaseLane.$explicit.withValue(lane) {
                _ = Task { @MainActor () -> Void in await handler(value) }
            }
        }
    }
}
