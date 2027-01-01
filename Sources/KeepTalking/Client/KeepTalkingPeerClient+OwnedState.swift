#if canImport(IrohLib)
import Foundation

extension KeepTalkingPeerClient {
    static let ownedStateDebounce: Duration = .milliseconds(300)

    public var ownedDeviceStates: [UUID: KeepTalkingOwnedDeviceState] {
        state.withLockedValue { $0.ownedStates }
    }

    public func localStateChanged() {
        let schedule = state.withLockedValue { state -> Bool in
            guard !state.stopped, !state.ownedStatePending else { return false }
            state.ownedStatePending = true

            return true
        }
        guard schedule else { return }
        spawn { client in
            try? await Task.sleep(for: Self.ownedStateDebounce)
            client.state.withLockedValue { $0.ownedStatePending = false }
            for owner in client.onlineOwners() {
                await client.sendOwnedState(to: owner)
            }
        }
    }

    func sendOwnedState(to nodeID: UUID) async {
        guard isOwner(nodeID) else { return }
        do {
            var snapshot = try await KeepTalkingNodesActuator.ownedDeviceState(for: nodeID)(identity)
            snapshot.deviceWakeHandles = state.withLockedValue { $0.deviceWakeHandles }
            try send(snapshot, to: nodeID)
        } catch {
            log("owned state to \(Self.short(nodeID)) failed: \(error.localizedDescription)")
        }
    }

    func receiveOwnedState(_ incoming: KeepTalkingOwnedDeviceState, from nodeID: UUID) async {
        guard incoming.node.id == nodeID else {
            log("refused owned state from \(Self.short(nodeID)): mismatched node")
            return
        }
        let admitted = state.withLockedValue { state -> [UUID: KeepTalkingOwnedDeviceState]? in
            guard (state.ownedStates[nodeID]?.revision ?? 0) < incoming.revision else { return nil }
            state.ownedStates[nodeID] = incoming

            return state.ownedStates
        }
        guard let admitted else { return }
        signals.ownedDeviceStates.send(admitted)
        do {
            try await KeepTalkingNodesActuator.mergeOwnedDeviceState(incoming, from: nodeID)(identity)
            log(
                "owned state from \(Self.short(nodeID)): \(incoming.actions.count) action(s), "
                    + "\(incoming.grants.count) grant(s), \(incoming.trustedNodes.count) trusted node(s)"
            )
            await requestImages(of: incoming.alias?.appearance)
        } catch {
            log("owned state from \(Self.short(nodeID)) failed to merge: \(error.localizedDescription)")
        }
    }
}
#endif
