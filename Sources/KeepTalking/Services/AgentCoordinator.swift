import Foundation

/// Agent turns waiting for an answer from another device, keyed by the card
/// that asked. One turn can wait more than once.
actor AgentCoordinator {
    private var waiters: [UUID: CheckedContinuation<KeepTalkingAgentTurnContinuationResponse, any Error>] = [:]
    private var earlyResponses = BoundedMap<UUID, KeepTalkingAgentTurnContinuationResponse>(capacity: 32)

    func isWaiting(on continuationID: UUID) -> Bool {
        waiters[continuationID] != nil
    }

    func awaitContinuation(continuationID: UUID) async throws -> KeepTalkingAgentTurnContinuationResponse {
        if let early = earlyResponses.removeValue(forKey: continuationID) { return early }
        try Task.checkCancellation()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[continuationID] = continuation
            }
        } onCancel: {
            Task { await cancel(continuationID) }
        }
    }

    func deliverContinuationResponse(_ response: KeepTalkingAgentTurnContinuationResponse) {
        let continuationID = response.continuationMessageID
        if let waiter = waiters.removeValue(forKey: continuationID) {
            waiter.resume(returning: response)
        } else {
            earlyResponses.set(response, forKey: continuationID)
        }
    }

    private func cancel(_ continuationID: UUID) {
        waiters.removeValue(forKey: continuationID)?.resume(throwing: CancellationError())
    }
}
