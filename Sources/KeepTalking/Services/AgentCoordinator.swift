import Foundation

public struct KeepTalkingAgentRunSnapshot: Sendable, Identifiable, Equatable {
    public enum State: Sendable, Equatable {
        case queued
        case running
        case suspended
        case failed(message: String)
    }

    public let id: UUID
    public let contextID: UUID
    public let promptPreview: String
    public let createdAt: Date
    public let state: State
    public let agentTurnID: UUID?

    public init(
        id: UUID,
        contextID: UUID,
        promptPreview: String,
        createdAt: Date,
        state: State,
        agentTurnID: UUID?
    ) {
        self.id = id
        self.contextID = contextID
        self.promptPreview = promptPreview
        self.createdAt = createdAt
        self.state = state
        self.agentTurnID = agentTurnID
    }
}

/// Agent turns waiting for an answer from another device, keyed by the card
/// that asked. One turn can wait more than once.
actor AgentCoordinator {
    private struct Waiter {
        let agentTurnID: UUID
        let continuation: CheckedContinuation<KeepTalkingAgentTurnContinuationResponse, any Error>
    }

    private var waiters: [UUID: Waiter] = [:]
    private var earlyResponses = BoundedMap<UUID, KeepTalkingAgentTurnContinuationResponse>(capacity: 32)

    func isWaiting(on continuationID: UUID) -> Bool {
        waiters[continuationID] != nil
    }

    func awaitContinuation(
        continuationID: UUID,
        agentTurnID: UUID
    ) async throws -> KeepTalkingAgentTurnContinuationResponse {
        if let early = earlyResponses.removeValue(forKey: continuationID) { return early }
        try Task.checkCancellation()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[continuationID] = Waiter(agentTurnID: agentTurnID, continuation: continuation)
            }
        } onCancel: {
            Task { await cancel(continuationID) }
        }
    }

    func deliverContinuationResponse(_ response: KeepTalkingAgentTurnContinuationResponse) {
        let continuationID = response.continuationMessageID
        if let waiter = waiters.removeValue(forKey: continuationID) {
            waiter.continuation.resume(returning: response)
        } else {
            earlyResponses.set(response, forKey: continuationID)
        }
    }

    private func cancel(_ continuationID: UUID) {
        waiters.removeValue(forKey: continuationID)?.continuation.resume(throwing: CancellationError())
    }
}
