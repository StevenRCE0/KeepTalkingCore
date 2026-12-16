import FluentKit
import Foundation

public enum KeepTalkingExecutionQueueActuator {
    /// How long a call's row stays after it ended.
    public static let keepsEnded: TimeInterval = 300

    /// Keeps a row for the call while `operation` runs.
    static func whileExecuting<T>(
        _ kt: any KeepTalkingOperationContext,
        _ request: KeepTalkingActionCallRequest,
        operation: () async throws -> T
    ) async rethrows -> T {
        try? await KeepTalkingQueueActuator.enqueue(KeepTalkingExecutionQueueEntry(request))(kt)
        let result: T
        do {
            result = try await operation()
        } catch {
            await end(kt, request.id)
            throw error
        }
        await end(kt, request.id)
        return result
    }

    /// Runs in its own task: a cancelled call still has to end its row. One
    /// that never got its approval didn't run, so its row goes.
    private static func end(_ kt: any KeepTalkingOperationContext, _ requestID: UUID) async {
        await Task {
            let ended = try? await KeepTalkingQueueActuator.move(
                requestID, of: KeepTalkingExecutionQueueEntry.self, from: [.running], to: .finished)(kt)
            if ended == nil {
                _ = try? await KeepTalkingQueueActuator.finish(
                    requestID, of: KeepTalkingExecutionQueueEntry.self)(kt)
            }
            await clearEnded()(kt)
        }.value
    }

    @KeepTalkingOperation
    private static func clearEnded(_ kt: any KeepTalkingOperationContext) async {
        try? await KeepTalkingQueueActuator.clear(
            KeepTalkingExecutionQueueEntry.self, in: [.finished],
            updatedBefore: Date().addingTimeInterval(-keepsEnded))(kt)
    }

    /// Follows the call's approval card: waiting while it's pending, running
    /// once it's approved.
    @KeepTalkingOperation
    private static func follow(
        _ kt: any KeepTalkingOperationContext, card: KeepTalkingContextMessage
    ) async {
        guard case .agentTurnContinuation(let call, _, _, _, _, let state) = card.type,
            let requestID = UUID(uuidString: call)
        else { return }
        let (from, to): (KeepTalkingQueueState, KeepTalkingQueueState)
        switch state {
            case .pending: (from, to) = (.running, .waitingForApproval)
            case .fulfilled: (from, to) = (.waitingForApproval, .running)
            case .rejected, .cancelled: return
        }
        _ = try? await KeepTalkingQueueActuator.move(
            requestID, of: KeepTalkingExecutionQueueEntry.self, from: [from], to: to)(kt)
    }

    /// Stops a call this device is running for someone else.
    @KeepTalkingOperation(.public)
    private static func stop(_ kt: any KeepTalkingActionContext, _ requestID: UUID) {
        kt.runtime.actionCallCoordinator.stopIncoming(requestID: requestID)
    }
}
