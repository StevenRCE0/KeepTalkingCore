#if canImport(IrohLib)
import Foundation

extension KeepTalkingPeerClient {
    public func setDeviceWakeHandles(_ handles: [KeepTalkingPushWakeHandle]) {
        let changed = state.withLockedValue { state in
            guard state.deviceWakeHandles != handles else { return false }
            state.deviceWakeHandles = handles
            return true
        }
        if changed { localStateChanged() }
    }

    func approvalAsked(_ ask: KeepTalkingApprovalAsk) {
        spawn { client in
            await client.pushToOwners(
                .actionAuthorisation,
                kind: .action,
                sealing: ask,
                as: Self.askPurpose,
                where: { $0.ownDeviceNotifications?.receivesApprovals ?? true }
            )
        }
    }

    func approvalSettled(_ settlement: KeepTalkingApprovalSettlement) {
        for nodeID in onlineOwners() {
            do {
                try send(KeepTalkingRemoteActionEnvelope.approvalSettled(settlement), to: nodeID)
            } catch {
                log("settle to \(Self.short(nodeID)) failed: \(error.localizedDescription)")
            }
        }
        spawn {
            await $0.pushToOwners(
                .contextMessage,
                kind: .revocation,
                sealing: settlement,
                as: Self.settlePurpose
            )
        }
    }

    static let askPurpose = "push-wake-approval"
    static let settlePurpose = "push-wake-approval-settle"
    static let preferencesPurpose = "push-wake-preferences"

    func pushToOwners(
        _ purpose: KeepTalkingPushWakePurpose,
        kind: KeepTalkingPushWakeKind,
        sealing payload: some Encodable & Sendable,
        as sealPurpose: String,
        where include: @Sendable (KeepTalkingOwnedDeviceState) -> Bool = { _ in true }
    ) async {
        let targets = state.withLockedValue { state in
            state.ownedStates.compactMap { nodeID, owned -> (UUID, KeepTalkingPushWakeHandle)? in
                guard
                    state.relationships[nodeID] == .owner,
                    include(owned),
                    let handle = owned.deviceWakeHandles?.first(where: { $0.purpose == purpose })
                else { return nil }
                return (nodeID, handle)
            }
        }
        guard !targets.isEmpty, let wakeService else { return }

        for (nodeID, handle) in targets {
            do {
                let sealed = try await KeepTalkingCryptoActuator.encryptAsymmetricPayload(
                    try JSONEncoder().encode(payload),
                    recipientNodeID: nodeID,
                    purpose: sealPurpose
                )(identity)
                let outcome = try await wakeService.sendPushWake(kind, handle: handle, payload: sealed)
                if !outcome.isAccepted {
                    log("\(sealPurpose) push to \(Self.short(nodeID)) refused: \(outcome.status) \(outcome.reason)")
                }
            } catch {
                log("\(sealPurpose) push to \(Self.short(nodeID)) failed: \(error.localizedDescription)")
            }
        }
    }
}
#endif
