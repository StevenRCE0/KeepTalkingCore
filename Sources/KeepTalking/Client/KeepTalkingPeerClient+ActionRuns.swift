#if canImport(IrohLib)
import Foundation

extension KeepTalkingPeerClient {
    static let actionRunsDebounce: Duration = .milliseconds(500)

    /// Keeps the owner's other devices up to date on what runs here.
    func shareActionRuns() {
        let subscription = identity.actionRuns.runs.observe { [weak self] _ in self?.actionRunsChanged() }
        state.withLockedValue { $0.actionRunsSubscription = subscription }
    }

    private func actionRunsChanged() {
        let schedule = state.withLockedValue { state -> Bool in
            guard !state.stopped, !state.actionRunsPending else { return false }
            state.actionRunsPending = true
            return true
        }
        guard schedule else { return }
        spawn { client in
            try? await Task.sleep(for: Self.actionRunsDebounce)
            let runs = client.localActionRuns
            let changed = client.state.withLockedValue { state in
                state.actionRunsPending = false
                defer { state.sharedActionRuns = runs }
                return state.sharedActionRuns != runs
            }
            guard changed else { return }
            for owner in client.onlineOwners() { client.sendActionRuns(to: owner) }
        }
    }

    private var localActionRuns: [KeepTalkingActionRun] {
        identity.actionRuns.runs.current.filter { $0.use.targetNodeID == localNodeID }
    }

    func sendActionRuns(to nodeID: UUID) {
        guard isOwner(nodeID) else { return }
        do {
            try send(
                KeepTalkingOwnedDeviceExecutions(
                    revision: KeepTalkingNodeStatus.nextRevision(now: Date()), executions: localActionRuns),
                to: nodeID
            )
        } catch {
            log("action runs to \(Self.short(nodeID)) failed: \(error.localizedDescription)")
        }
    }

    func receiveActionRuns(_ incoming: KeepTalkingOwnedDeviceExecutions, from nodeID: UUID) {
        let admitted = state.withLockedValue { state -> Bool in
            guard (state.actionRunRevisions[nodeID] ?? 0) < incoming.revision else { return false }
            state.actionRunRevisions[nodeID] = incoming.revision
            return true
        }
        guard admitted else { return }
        signals.ownedDeviceActionRuns.mutate { runs in
            let reported = incoming.executions.filter { $0.use.targetNodeID == nodeID }
            guard (runs[nodeID] ?? []) != reported else { return ((), false) }
            runs[nodeID] = reported.isEmpty ? nil : reported
            return ((), true)
        }
    }

    /// A device that's gone can't say its running calls ended.
    func dropActionRuns(exceptFrom online: Set<UUID>) {
        signals.ownedDeviceActionRuns.mutate { runs in
            let before = runs
            for device in before.keys where !online.contains(device) {
                let ended = before[device]?.compactMap { $0.state == .finished ? $0 : $0.previous } ?? []
                runs[device] = ended.isEmpty ? nil : ended
            }
            return ((), runs != before)
        }
    }
}
#endif
