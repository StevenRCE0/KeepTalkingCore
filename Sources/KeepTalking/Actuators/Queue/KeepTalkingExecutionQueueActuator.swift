import FluentKit
import Foundation

public enum KeepTalkingExecutionQueueActuator {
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
            await remove(kt, request.id)
            throw error
        }
        await remove(kt, request.id)
        return result
    }

    /// Runs in its own task: a cancelled call still has to take its row away.
    private static func remove(_ kt: any KeepTalkingOperationContext, _ requestID: UUID) async {
        await Task {
            _ = try? await KeepTalkingQueueActuator.finish(
                requestID, of: KeepTalkingExecutionQueueEntry.self)(kt)
        }.value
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
        let (from, to): (KeepTalkingQueueState, KeepTalkingQueueState) =
            state == .pending ? (.running, .waitingForApproval) : (.waitingForApproval, .running)
        _ = try? await KeepTalkingQueueActuator.move(
            requestID, of: KeepTalkingExecutionQueueEntry.self, from: [from], to: to)(kt)
    }

    /// Stops a call this device is running for someone else.
    @KeepTalkingOperation(.public)
    private static func stop(_ kt: any KeepTalkingActionContext, _ requestID: UUID) {
        kt.runtime.actionCallCoordinator.stopIncoming(requestID: requestID)
    }
}
