import Foundation

/// The action calls in use right now, and those that ended a moment ago, with
/// the same caller's earlier ones of the action. Only ever in memory: a call
/// doesn't outlive the process that runs it.
public final class KeepTalkingActionRunPool: Sendable {
    /// How long a caller's last call of an action stays after it ended.
    public static let keepsEnded: TimeInterval = 300
    /// How many ended calls stay for each caller and action.
    static let keepsCalls = 20

    public let runs = KeepTalkingStateSignal<[KeepTalkingActionRun]>([])

    func begin(_ request: KeepTalkingActionCallRequest) {
        change { runs in
            runs.append(
                KeepTalkingActionRun(
                    id: request.id, contextID: request.contextID, actionID: request.call.action,
                    callerNodeID: request.callerNodeID, targetNodeID: request.targetNodeID, state: .running,
                    createdAt: Date(),
                    parameters: KeepTalkingActionsActuator.clipped(
                        KeepTalkingActionsActuator.displayStrings(from: request.call.arguments)),
                    agentTurnID: request.agentTurnID))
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
            Self.prune(&runs, endedBefore: cutoff)
            return ((), runs != before)
        }
    }

    private static func prune(_ runs: inout [KeepTalkingActionRun], endedBefore cutoff: Date) {
        let current = Set(runs.filter { $0.endedAt.map { $0 >= cutoff } ?? true }.map(\.use))
        let ended = runs.filter { $0.endedAt != nil && current.contains($0.use) }
        let kept = Set(
            Dictionary(grouping: ended, by: \.use).values.flatMap { $0.suffix(keepsCalls).map(\.id) })
        runs.removeAll { $0.endedAt != nil && !kept.contains($0.id) }
    }
}
