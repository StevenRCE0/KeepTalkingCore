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
        var approvals: [UUID: Approval] = [:]
        var allowances: [AgentRunUse: Date] = [:]
    }

    typealias CardState = KeepTalkingContextMessage.AgentTurnContinuationState

    /// Lives until the card's row holds the answer, so the row never reads as
    /// abandoned in between.
    struct Approval: Sendable {
        let card: UUID?
        let use: AgentRunUse?
        let parameters: [String: String]
        var answer = CardState.pending
        var waiter: CheckedContinuation<CardState, Never>?
    }

    /// One caller's use of one action in one agent run.
    struct AgentRunUse: Sendable, Hashable {
        let contextID: UUID
        let caller: UUID
        let action: UUID
        let agentTurnID: UUID

        init?(_ request: KeepTalkingActionCallRequest) {
            guard let agentTurnID = request.agentTurnID else { return nil }
            (contextID, caller) = (request.contextID, request.callerNodeID)
            (action, self.agentTurnID) = (request.call.action, agentTurnID)
        }

        init?(_ run: KeepTalkingActionRun) {
            guard let agentTurnID = run.call.agentTurnID else { return nil }
            (contextID, caller) = (run.call.contextID, run.use.callerNodeID)
            (action, self.agentTurnID) = (run.use.actionID, agentTurnID)
        }
    }

    /// How long an allowed run may go without calling the action.
    static let allowanceLasts: TimeInterval = 1800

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

    func openApproval(
        requestID: UUID, card: UUID? = nil, use: AgentRunUse? = nil, parameters: [String: String] = [:]
    ) {
        state.withLockedValue {
            $0.approvals[requestID] = Approval(card: card, use: use, parameters: parameters)
        }
    }

    func closeApproval(requestID: UUID) {
        _ = state.withLockedValue { $0.approvals.removeValue(forKey: requestID) }
    }

    /// Nil when this device isn't holding a call for the card.
    func approval(requestID: UUID) -> Approval? {
        state.withLockedValue { $0.approvals[requestID] }
    }

    func awaitApproval(requestID: UUID, until deadline: Date) async -> CardState {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            self?.settleApproval(requestID: requestID, as: .cancelled)
        }
        defer { timer.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let answer = state.withLockedValue { state -> CardState in
                    let answer = state.approvals[requestID]?.answer ?? .cancelled
                    if answer == .pending { state.approvals[requestID]?.waiter = continuation }
                    return answer
                }
                if answer != .pending { continuation.resume(returning: answer) }
            }
        } onCancel: {
            settleApproval(requestID: requestID, as: .cancelled)
        }
    }

    /// False when the card was already answered, or no call waits for it.
    @discardableResult
    func settleApproval(requestID: UUID, as answer: CardState) -> Bool {
        let settled = state.withLockedValue { Self.settle(requestID, as: answer, in: &$0) }
        settled?.waiter?.resume(returning: answer)
        return settled != nil
    }

    /// The approval as it was before its answer. Nil when it has one already.
    private static func settle(_ requestID: UUID, as answer: CardState, in state: inout State) -> Approval? {
        guard let approval = state.approvals[requestID], approval.answer == .pending else { return nil }
        state.approvals[requestID]?.answer = answer
        state.approvals[requestID]?.waiter = nil
        return approval
    }

    // MARK: - Allowed agent runs

    /// Lets the run's next calls through, and approves those already waiting.
    /// Returns the cards of the latter.
    func allow(_ use: AgentRunUse, at now: Date = Date()) -> [UUID] {
        let settled = state.withLockedValue { state in
            state.allowances[use] = now
            let waiting = state.approvals.filter { $0.value.use == use }.map(\.key)
            return waiting.compactMap { Self.settle($0, as: .fulfilled, in: &state) }
        }
        for approval in settled { approval.waiter?.resume(returning: .fulfilled) }
        return settled.compactMap(\.card)
    }

    func isAllowed(_ request: KeepTalkingActionCallRequest, at now: Date = Date()) -> Bool {
        guard let use = AgentRunUse(request) else { return false }
        return state.withLockedValue { state in
            state.allowances = state.allowances.filter { now.timeIntervalSince($0.value) < Self.allowanceLasts }
            guard state.allowances[use] != nil else { return false }
            state.allowances[use] = now
            return true
        }
    }

    func disallow(where matches: @Sendable (AgentRunUse) -> Bool) {
        state.withLockedValue { state in state.allowances = state.allowances.filter { !matches($0.key) } }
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
