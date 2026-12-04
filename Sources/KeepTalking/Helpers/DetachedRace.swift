import Foundation
import NIOConcurrencyHelpers

private final class OneShotRace<T: Sendable>: Sendable {
    private struct State: Sendable {
        var settled = false
        var continuation: CheckedContinuation<T, any Error>?
        var tasksToCancel: [Task<Void, Never>] = []
    }

    private let state = NIOLockedValueBox(State())

    func install(_ continuation: CheckedContinuation<T, any Error>) -> Bool {
        state.withLockedValue { state in
            guard !state.settled, !Task.isCancelled else {
                state.settled = true
                return false
            }
            state.continuation = continuation
            return true
        }
    }

    func cancelOnSettle(_ task: Task<Void, Never>) {
        let alreadySettled = state.withLockedValue { state -> Bool in
            if state.settled { return true }
            state.tasksToCancel.append(task)
            return false
        }
        if alreadySettled {
            task.cancel()
        }
    }

    @discardableResult
    func settle(_ result: Result<T, any Error>) -> Bool {
        let extracted = state.withLockedValue {
            state -> (CheckedContinuation<T, any Error>?, [Task<Void, Never>])? in
            guard !state.settled else { return nil }
            state.settled = true
            let continuation = state.continuation
            let tasks = state.tasksToCancel
            state.continuation = nil
            state.tasksToCancel = []
            return (continuation, tasks)
        }
        guard let (continuation, tasks) = extracted else { return false }
        for task in tasks {
            task.cancel()
        }
        continuation?.resume(with: result)
        return true
    }
}

/// Runs `operation` with a wall-clock timeout and caller-cancellation wakeup,
/// without blocking a structured `TaskGroup` if `operation` ignores cancellation
/// (such as FFI or stuck transport calls).
func withDetachedTimeout<T: Sendable>(
    _ timeout: Duration,
    cancelOperationOnSettle: Bool = true,
    onTimeout: @escaping @Sendable () -> any Error,
    onLateSuccess: (@Sendable (T) -> Void)? = nil,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try Task.checkCancellation()
    let race = OneShotRace<T>()

    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            guard race.install(continuation) else {
                continuation.resume(throwing: CancellationError())
                return
            }

            let timeoutTask = Task {
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return
                }
                race.settle(.failure(onTimeout()))
            }
            race.cancelOnSettle(timeoutTask)

            let operationTask = Task {
                do {
                    let value = try await operation()
                    if !race.settle(.success(value)) {
                        onLateSuccess?(value)
                    }
                } catch {
                    race.settle(.failure(error))
                }
            }
            if cancelOperationOnSettle {
                race.cancelOnSettle(operationTask)
            }
        }
    } onCancel: {
        race.settle(.failure(CancellationError()))
    }
}

extension Task where Failure == Never, Success: Sendable {
    /// Awaits this task's value while waking the *caller* immediately with
    /// `CancellationError` if the caller is cancelled, leaving the underlying
    /// task running for other waiters.
    func valueRespectingCancellation() async throws -> Success {
        try Task<Never, Never>.checkCancellation()
        let race = OneShotRace<Success>()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard race.install(continuation) else {
                    continuation.resume(throwing: _Concurrency.CancellationError())
                    return
                }
                Task<Void, Never> {
                    let value = await self.value
                    race.settle(.success(value))
                }
            }
        } onCancel: {
            race.settle(.failure(_Concurrency.CancellationError()))
        }
    }
}
