import Foundation

/// Agent turns waiting for an answer from another device, keyed by the card
/// that asked. One turn can wait more than once.
actor AgentCoordinator {
    private enum Wait {
        case expected
        case answered(KeepTalkingAgentTurnContinuationResponse)
        case waiting(CheckedContinuation<KeepTalkingAgentTurnContinuationResponse, any Error>)
    }

    private var waits: [UUID: Wait] = [:]

    func isWaiting(on continuationID: UUID) -> Bool {
        waits[continuationID] != nil
    }

    /// Comes before the card is saved, so no answer arrives unexpected.
    func expect(_ continuationID: UUID) {
        waits[continuationID] = .expected
    }

    func forget(_ continuationID: UUID) {
        guard case .waiting(let continuation) = waits.removeValue(forKey: continuationID) else { return }
        continuation.resume(throwing: CancellationError())
    }

    func awaitContinuation(_ continuationID: UUID) async throws -> KeepTalkingAgentTurnContinuationResponse {
        if case .answered(let response) = waits[continuationID] {
            waits[continuationID] = nil
            return response
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    waits[continuationID] = nil
                    return continuation.resume(throwing: CancellationError())
                }
                waits[continuationID] = .waiting(continuation)
            }
        } onCancel: {
            Task { await forget(continuationID) }
        }
    }

    func deliverContinuationResponse(_ response: KeepTalkingAgentTurnContinuationResponse) {
        switch waits[response.continuationMessageID] {
            case .expected:
                waits[response.continuationMessageID] = .answered(response)
            case .waiting(let continuation):
                waits[response.continuationMessageID] = nil
                continuation.resume(returning: response)
            case .answered, nil:
                break
        }
    }
}
