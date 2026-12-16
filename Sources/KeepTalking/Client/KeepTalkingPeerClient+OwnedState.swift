#if canImport(IrohLib)
import Foundation

extension KeepTalkingPeerClient {
    static let ownedStateDebounce: Duration = .milliseconds(300)
    static let manageTimeout: TimeInterval = 15

    public var ownedDeviceStates: [UUID: KeepTalkingOwnedDeviceState] {
        state.withLockedValue { $0.ownedStates }
    }

    func localStateChanged() {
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
        guard let client = await deviceClient() else {
            log("no device client to describe this device to \(Self.short(nodeID))")
            return
        }
        do {
            var snapshot = try await withKeepTalkingClient(client) { kt in
                try await KeepTalkingNodesActuator.ownedDeviceState(for: nodeID)(kt)
            }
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
        guard let client = await deviceClient() else { return }
        do {
            try await withKeepTalkingClient(client) { kt in
                try await KeepTalkingNodesActuator.mergeOwnedDeviceState(incoming, from: nodeID)(kt)
            }
            log(
                "owned state from \(Self.short(nodeID)): \(incoming.actions.count) action(s), "
                    + "\(incoming.grants.count) grant(s), \(incoming.trustedNodes.count) trusted node(s)"
            )
        } catch {
            log("owned state from \(Self.short(nodeID)) failed to merge: \(error.localizedDescription)")
        }
    }

    public func manage(_ command: KeepTalkingOwnedDeviceCommand, on hostNodeID: UUID) async throws {
        guard isOwner(hostNodeID) else { throw KeepTalkingPeerClientError.notOwnedDevice(hostNodeID) }
        let request = UUID()
        let result = try await manageResults.response(for: request, timeout: Self.manageTimeout) {
            try self.send(KeepTalkingOwnedDeviceManageEnvelope.request(id: request, command: command), to: hostNodeID)
        }
        if let reason = result.error { throw KeepTalkingPeerClientError.manageRefused(reason) }
    }

    func receiveOwnedManage(_ envelope: KeepTalkingOwnedDeviceManageEnvelope, from nodeID: UUID) async {
        switch envelope {
            case .result(let result):
                manageResults.resolve(result.request, with: result)
            case .request(let id, let command):
                let failure: String?
                if let client = await deviceClient() {
                    do {
                        try await withKeepTalkingClient(client) { kt in
                            try await KeepTalkingNodesActuator.applyOwnedDeviceCommand(command)(kt)
                        }
                        failure = nil
                    } catch {
                        failure = error.localizedDescription
                    }
                } else {
                    failure = KeepTalkingPeerClientError.noExecutor.localizedDescription
                }
                log("\(Self.short(nodeID)) asked to \(Self.describe(command)): \(failure ?? "done")")
                if failure == nil {
                    await sendOwnedState(to: nodeID)
                }
                do {
                    try send(
                        KeepTalkingOwnedDeviceManageEnvelope.result(.init(request: id, error: failure)),
                        to: nodeID
                    )
                } catch {
                    log("manage result to \(Self.short(nodeID)) failed: \(error.localizedDescription)")
                }
        }
    }

    private static func describe(_ command: KeepTalkingOwnedDeviceCommand) -> String {
        switch command {
            case .grant(let actionID, let nodeID, let contextID, _):
                return "grant \(short(actionID)) to \(short(nodeID))" + (contextID.map { " in \(short($0))" } ?? "")
            case .revoke(let actionID, let nodeID, let contextID):
                return "revoke \(short(actionID)) from \(short(nodeID))" + (contextID.map { " in \(short($0))" } ?? "")
            case .revokeGrant(let grantID, let contextID):
                return "revoke grant \(short(grantID))" + (contextID.map { " in \(short($0))" } ?? "")
            case .setGrantPermission(let grantID, _):
                return "change grant \(short(grantID))"
            case .stopExecution(let requestID):
                return "stop call \(short(requestID))"
        }
    }
}
#endif
