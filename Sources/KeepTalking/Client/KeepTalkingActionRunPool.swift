import Foundation

/// The action calls in use right now, and those that ended a moment ago. Only
/// ever in memory: a call doesn't outlive the process that runs it.
public final class KeepTalkingActionRunPool: Sendable {
    /// How long a call stays after it ended.
    public static let keepsEnded: TimeInterval = 300

    public let runs = KeepTalkingStateSignal<[KeepTalkingActionRun]>([])

    func begin(_ request: KeepTalkingActionCallRequest) {
        change { runs in
            runs.append(
                KeepTalkingActionRun(
                    id: request.id, contextID: request.contextID, actionID: request.call.action,
                    callerNodeID: request.callerNodeID, targetNodeID: request.targetNodeID, state: .running,
                    createdAt: Date(),
                    parameters: KeepTalkingActionsActuator.clipped(
                        KeepTalkingActionsActuator.displayStrings(from: request.call.arguments))))
        }
    }

    /// A call that never got its approval didn't run, so nothing of it stays.
    func end(_ id: UUID, at date: Date = Date()) {
        change { runs in
            guard let index = runs.firstIndex(where: { $0.id == id }) else { return }
            if runs[index].state == .waitingForApproval {
                runs.remove(at: index)
            } else {
                runs[index].state = .finished
                runs[index].endedAt = date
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
            guard let index = runs.firstIndex(where: { $0.id == id }) else { return }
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
            runs.removeAll { $0.endedAt.map { $0 < cutoff } == true }
            return ((), runs != before)
        }
    }
}
