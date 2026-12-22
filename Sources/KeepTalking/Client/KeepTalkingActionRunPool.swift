import Foundation

/// The actions in use right now, and those used a moment ago. Only ever in
/// memory: a call doesn't outlive the process that runs it.
public final class KeepTalkingActionRunPool: Sendable {
    /// How long a run stays after its last call ended.
    public static let keepsEnded: TimeInterval = 300

    public let runs = KeepTalkingStateSignal<[KeepTalkingActionRun]>([])

    func begin(_ request: KeepTalkingActionCallRequest) {
        let use = KeepTalkingActionRun.Use(
            targetNodeID: request.targetNodeID, callerNodeID: request.callerNodeID, actionID: request.call.action)
        let call = KeepTalkingActionRun.Call(
            id: request.id, contextID: request.contextID, agentTurnID: request.agentTurnID,
            parameters: KeepTalkingActionsActuator.clipped(
                KeepTalkingActionsActuator.displayStrings(from: request.call.arguments)),
            startedAt: Date())
        change { runs in
            if let index = runs.firstIndex(where: { $0.use == use && $0.state == .finished }) {
                runs[index].begin(call)
            } else {
                let taken = Set(runs.filter { $0.use == use }.map(\.slot))
                var slot = 0
                while taken.contains(slot) { slot += 1 }
                runs.append(KeepTalkingActionRun(use: use, slot: slot, state: .running, call: call))
            }
        }
    }

    /// A call that never got its approval didn't run, so the run goes back to
    /// how it was. One that ran beside another joins that one's earlier calls.
    func end(_ requestID: UUID, at date: Date = Date()) {
        change { runs in
            guard let index = runs.firstIndex(where: { $0.call.id == requestID }) else { return }
            var ended = runs[index]
            if ended.state == .waitingForApproval {
                guard let previous = ended.previous else {
                    runs.remove(at: index)
                    return
                }
                ended = previous
            } else {
                ended.state = .finished
                ended.call.endedAt = date
            }
            if let beside = runs.firstIndex(where: { $0.use == ended.use && $0.slot != ended.slot }) {
                runs[beside].keep([ended.call] + ended.earlier)
                runs.remove(at: index)
            } else {
                runs[index] = ended
            }
        }
    }

    /// Follows the call's approval card: waiting while it's pending, running
    /// once it's approved.
    func follow(_ card: KeepTalkingContextMessage) {
        guard case .agentTurnContinuation(let call, _, _, _, _, let state) = card.type,
            let id = UUID(uuidString: call)
        else { return }
        change { runs in
            guard let index = runs.firstIndex(where: { $0.call.id == id }) else { return }
            switch (state, runs[index].state) {
                case (.pending, .running): runs[index].state = .waitingForApproval
                case (.fulfilled, .waitingForApproval): runs[index].state = .running
                default: break
            }
        }
    }

    private func change(_ body: (inout [KeepTalkingActionRun]) -> Void) {
        let cutoff = Date().addingTimeInterval(-Self.keepsEnded)
        runs.mutate { runs in
            let before = runs
            body(&runs)
            runs.removeAll { $0.call.endedAt.map { $0 < cutoff } ?? false }
            return ((), runs != before)
        }
    }
}
