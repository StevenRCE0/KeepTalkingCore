#if canImport(IrohLib)
import Foundation

extension KeepTalkingPeerClient {
    static let executionsDebounce: Duration = .milliseconds(500)

    /// Keeps the owner's other devices up to date on what runs here.
    func shareExecutions() {
        let subscription = identity.queues.execution.signal.observe { [weak self] _ in self?.executionsChanged() }
        state.withLockedValue { $0.executionsSubscription = subscription }
    }

    private func executionsChanged() {
        let schedule = state.withLockedValue { state -> Bool in
            guard !state.stopped, !state.executionsPending else { return false }
            state.executionsPending = true
            return true
        }
        guard schedule else { return }
        spawn { client in
            try? await Task.sleep(for: Self.executionsDebounce)
            let running = client.localExecutions
            let changed = client.state.withLockedValue { state in
                state.executionsPending = false
                defer { state.sharedExecutions = running }
                return state.sharedExecutions != running
            }
            guard changed else { return }
            for owner in client.onlineOwners() { client.sendExecutions(to: owner) }
        }
    }

    private var localExecutions: [KeepTalkingExecutionQueueEntry.Snapshot] {
        identity.queues.execution.current.filter { $0.targetNodeID == localNodeID }
    }

    func sendExecutions(to nodeID: UUID) {
        guard isOwner(nodeID) else { return }
        do {
            try send(
                KeepTalkingOwnedDeviceExecutions(
                    revision: KeepTalkingNodeStatus.nextRevision(now: Date()), executions: localExecutions),
                to: nodeID
            )
        } catch {
            log("executions to \(Self.short(nodeID)) failed: \(error.localizedDescription)")
        }
    }

    func receiveExecutions(_ incoming: KeepTalkingOwnedDeviceExecutions, from nodeID: UUID) {
        let admitted = state.withLockedValue { state -> Bool in
            guard (state.executionRevisions[nodeID] ?? 0) < incoming.revision else { return false }
            state.executionRevisions[nodeID] = incoming.revision
            return true
        }
        guard admitted else { return }
        signals.ownedDeviceExecutions.mutate { executions in
            let running = incoming.executions.filter { $0.targetNodeID == nodeID }
            guard (executions[nodeID] ?? []) != running else { return ((), false) }
            executions[nodeID] = running.isEmpty ? nil : running
            return ((), true)
        }
    }

    /// A device that's gone can't say its running calls ended.
    func dropExecutions(exceptFrom online: Set<UUID>) {
        signals.ownedDeviceExecutions.mutate { executions in
            let before = executions
            for device in before.keys where !online.contains(device) {
                let ended = before[device]?.filter { $0.endedAt != nil } ?? []
                executions[device] = ended.isEmpty ? nil : ended
            }
            return ((), executions != before)
        }
    }
}
#endif
