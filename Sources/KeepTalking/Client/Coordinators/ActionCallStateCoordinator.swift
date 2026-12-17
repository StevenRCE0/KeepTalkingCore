import Foundation
import NIOConcurrencyHelpers

/// Coordinates pending and in-flight action calls, action-call acknowledgements
/// (including early-arrival buffering), approvals, and cancellations.
final class ActionCallStateCoordinator: Sendable {
    enum IncomingDecision: Sendable {
        case cancelledBeforeArrival
        case cached(KeepTalkingActionCallResult)
        case join(Task<KeepTalkingActionCallResult, Never>)
        case started(Task<KeepTalkingActionCallResult, Never>)
    }

    private enum WaiterRegistration<Value: Sendable> {
        case cached(Value)
        case cancelled
        case pending
    }

    struct State: Sendable {
        var pendingAcknowledgements: [UUID: CheckedContinuation<KeepTalkingRequestAck, Error>] = [:]
        var receivedAcknowledgements = BoundedMap<UUID, KeepTalkingRequestAck>(capacity: 32)
        var pendingResults: [UUID: CheckedContinuation<KeepTalkingActionCallResult, Error>] = [:]
        var receivedResults = BoundedMap<UUID, KeepTalkingActionCallResult>(capacity: 32)
        var inFlightIncoming: [UUID: Task<KeepTalkingActionCallResult, Never>] = [:]
        var inFlightLocal: [UUID: Task<KeepTalkingActionCallResult, Never>] = [:]
        var completedIncoming = BoundedMap<UUID, KeepTalkingActionCallResult>(capacity: 32)
        var incomingCallers: [UUID: UUID] = [:]
        var cancelledBeforeArrival = BoundedMap<UUID, UUID>(capacity: 256)
        var awaitingApproval: [UUID: [String: String]] = [:]
        var approvalWaiters: [UUID: CheckedContinuation<Bool?, Never>] = [:]
        var earlyApprovals: [UUID: Bool?] = [:]
        var settledApprovals = BoundedMap<UUID, Void>(capacity: 256)
    }

    private let state = NIOLockedValueBox(State())

    // MARK: - Action call acknowledgements & results

    func registerAcknowledgementWaiter(
        requestID: UUID,
        continuation: CheckedContinuation<KeepTalkingRequestAck, Error>
    ) {
        let outcome = state.withLockedValue { state -> WaiterRegistration<KeepTalkingRequestAck> in
            if let acknowledgement = state.receivedAcknowledgements.removeValue(forKey: requestID) {
                return .cached(acknowledgement)
            }
            if Task.isCancelled {
                return .cancelled
            }
            state.pendingAcknowledgements[requestID] = continuation
            return .pending
        }
        switch outcome {
            case .cached(let acknowledgement):
                continuation.resume(returning: acknowledgement)
            case .cancelled:
                continuation.resume(throwing: CancellationError())
            case .pending:
                break
        }
    }

    func cancelPendingAcknowledgement(requestID: UUID) {
        let continuation = state.withLockedValue {
            $0.pendingAcknowledgements.removeValue(forKey: requestID)
        }
        continuation?.resume(throwing: CancellationError())
    }

    func resolveAcknowledgement(_ acknowledgement: KeepTalkingRequestAck) -> Bool {
        let continuation = state.withLockedValue {
            state -> CheckedContinuation<KeepTalkingRequestAck, Error>? in
            if let continuation = state.pendingAcknowledgements.removeValue(
                forKey: acknowledgement.requestID
            ) {
                return continuation
            }
            state.receivedAcknowledgements.set(acknowledgement, forKey: acknowledgement.requestID)
            return nil
        }
        guard let continuation else {
            return false
        }
        continuation.resume(returning: acknowledgement)
        return true
    }

    func consumeReceivedAcknowledgement(for requestID: UUID) -> KeepTalkingRequestAck? {
        state.withLockedValue {
            $0.receivedAcknowledgements.removeValue(forKey: requestID)
        }
    }

    func registerResultWaiter(
        requestID: UUID,
        continuation: CheckedContinuation<KeepTalkingActionCallResult, Error>
    ) {
        let outcome = state.withLockedValue {
            state -> WaiterRegistration<KeepTalkingActionCallResult> in
            if let cached = state.receivedResults.removeValue(forKey: requestID) {
                return .cached(cached)
            }
            if Task.isCancelled {
                return .cancelled
            }
            state.pendingResults[requestID] = continuation
            return .pending
        }
        switch outcome {
            case .cached(let cached):
                continuation.resume(returning: cached)
            case .cancelled:
                continuation.resume(throwing: CancellationError())
            case .pending:
                break
        }
    }

    func resolveResult(_ result: KeepTalkingActionCallResult) -> Bool {
        let continuation = state.withLockedValue {
            state -> CheckedContinuation<KeepTalkingActionCallResult, Error>? in
            if let continuation = state.pendingResults.removeValue(forKey: result.requestID) {
                return continuation
            }
            state.receivedResults.set(result, forKey: result.requestID)
            return nil
        }
        guard let continuation else {
            return false
        }
        continuation.resume(returning: result)
        return true
    }

    func consumeReceivedResult(for requestID: UUID) -> KeepTalkingActionCallResult? {
        state.withLockedValue {
            $0.receivedResults.removeValue(forKey: requestID)
        }
    }

    func cachedReceivedResult(for requestID: UUID) -> KeepTalkingActionCallResult? {
        state.withLockedValue {
            $0.receivedResults[requestID]
        }
    }

    func failCall(requestID: UUID, error: Error) {
        let (resultCont, ackCont) = state.withLockedValue { state in
            (
                state.pendingResults.removeValue(forKey: requestID),
                state.pendingAcknowledgements.removeValue(forKey: requestID)
            )
        }
        resultCont?.resume(throwing: error)
        ackCont?.resume(throwing: error)
    }

    // MARK: - Incoming action execution & cancellation

    func beginOrJoinIncoming(
        request: KeepTalkingActionCallRequest,
        makeTask: () -> Task<KeepTalkingActionCallResult, Never>
    ) -> IncomingDecision {
        state.withLockedValue { state in
            if state.cancelledBeforeArrival[request.id] == request.callerNodeID {
                state.cancelledBeforeArrival.removeValue(forKey: request.id)
                return .cancelledBeforeArrival
            }
            if let cachedResult = state.completedIncoming[request.id] {
                return .cached(cachedResult)
            }
            if let existingTask = state.inFlightIncoming[request.id] {
                return .join(existingTask)
            }
            let createdTask = makeTask()
            state.inFlightIncoming[request.id] = createdTask
            state.incomingCallers[request.id] = request.callerNodeID
            return .started(createdTask)
        }
    }

    func finalizeIncoming(requestID: UUID, result: KeepTalkingActionCallResult) {
        state.withLockedValue { state in
            state.inFlightIncoming.removeValue(forKey: requestID)
            state.incomingCallers.removeValue(forKey: requestID)
            state.completedIncoming.set(result, forKey: requestID)
        }
    }

    func completedIncomingResult(for requestID: UUID) -> KeepTalkingActionCallResult? {
        state.withLockedValue {
            $0.completedIncoming[requestID]
        }
    }

    func cancelIncoming(targetID: UUID, canceller: UUID) -> String {
        state.withLockedValue { state in
            if state.completedIncoming[targetID] != nil {
                return "already-completed"
            }
            if let task = state.inFlightIncoming[targetID] {
                if state.incomingCallers[targetID] == canceller {
                    task.cancel()
                    return "cancelled-in-flight"
                }
                return "caller-mismatch-ignored"
            }
            state.cancelledBeforeArrival.set(canceller, forKey: targetID)
            return "recorded-before-arrival"
        }
    }

    /// The host's own stop: no caller to check.
    func stop(requestID: UUID) {
        state.withLockedValue { $0.inFlightIncoming[requestID] ?? $0.inFlightLocal[requestID] }?.cancel()
    }

    /// Runs a call of this device's own agent where `stop` can reach it without
    /// stopping the agent.
    func runLocal(
        _ request: KeepTalkingActionCallRequest,
        operation: @escaping @Sendable () async -> KeepTalkingActionCallResult
    ) async -> KeepTalkingActionCallResult {
        let task = state.withLockedValue { state in
            let task = Task { await operation() }
            state.inFlightLocal[request.id] = task
            return task
        }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        _ = state.withLockedValue { $0.inFlightLocal.removeValue(forKey: request.id) }
        let wasStopped = result.isError && task.isCancelled && !Task.isCancelled
        return wasStopped ? KeepTalkingActionsActuator.actionCallCancelledResult(request) : result
    }

    // MARK: - Incoming approval

    func openApproval(requestID: UUID, parameters: [String: String] = [:]) {
        state.withLockedValue { $0.awaitingApproval[requestID] = parameters }
    }

    func closeApproval(requestID: UUID) {
        state.withLockedValue { state in
            state.awaitingApproval[requestID] = nil
            state.earlyApprovals[requestID] = nil
        }
    }

    func isAwaitingApproval(requestID: UUID) -> Bool {
        state.withLockedValue { $0.awaitingApproval[requestID] != nil }
    }

    func hasSettledApproval(requestID: UUID) -> Bool {
        state.withLockedValue { $0.settledApprovals[requestID] != nil }
    }

    func approvalParameters(requestID: UUID) -> [String: String]? {
        state.withLockedValue { $0.awaitingApproval[requestID] }
    }

    func awaitApproval(requestID: UUID, until deadline: Date) async -> Bool? {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            self?.settleApproval(requestID: requestID, approved: nil)
        }
        defer { timer.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let early: Bool?? = state.withLockedValue { state in
                    if let early = state.earlyApprovals.removeValue(forKey: requestID) { return .some(early) }
                    guard state.awaitingApproval[requestID] != nil else { return .some(nil) }
                    state.approvalWaiters[requestID] = continuation
                    return .none
                }
                if let early { continuation.resume(returning: early) }
            }
        } onCancel: {
            settleApproval(requestID: requestID, approved: nil)
        }
    }

    @discardableResult
    func settleApproval(requestID: UUID, approved: Bool?) -> Bool {
        let outcome = state.withLockedValue { state -> (settled: Bool, waiter: CheckedContinuation<Bool?, Never>?) in
            guard state.awaitingApproval.removeValue(forKey: requestID) != nil else { return (false, nil) }
            state.settledApprovals.set((), forKey: requestID)
            guard let waiter = state.approvalWaiters.removeValue(forKey: requestID) else {
                state.earlyApprovals[requestID] = approved
                return (true, nil)
            }
            return (true, waiter)
        }
        outcome.waiter?.resume(returning: approved)
        return outcome.settled
    }

    // MARK: - Disconnect cleanup

    func failAllPending(error: Error) {
        let (pendingResults, pendingAcknowledgements, inFlightTasks) = state.withLockedValue { state in
            let results = Array(state.pendingResults.values)
            let acks = Array(state.pendingAcknowledgements.values)
            let tasks = Array(state.inFlightIncoming.values)
            state.pendingResults.removeAll()
            state.pendingAcknowledgements.removeAll()
            state.receivedResults.removeAll()
            state.receivedAcknowledgements.removeAll()
            return (results, acks, tasks)
        }
        for continuation in pendingResults {
            continuation.resume(throwing: error)
        }
        for continuation in pendingAcknowledgements {
            continuation.resume(throwing: error)
        }
        for task in inFlightTasks {
            task.cancel()
        }
    }
}
