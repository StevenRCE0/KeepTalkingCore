import Crypto
import FluentKit
import Foundation

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation(.public)
    private static func devicePublicKey(_ kt: any KeepTalkingOperationContext) async throws -> String {
        try await devicePrivateKey(kt).publicKey.rawRepresentation.base64EncodedString()
    }

    @KeepTalkingOperation(.public)
    private static func connectOwnedDevices(
        _ kt: any KeepTalkingActionContext,
        publicKeys: [UUID: String]
    ) async throws -> Int {
        let privateKey = try await devicePrivateKey(kt)
        let linked = try await directPeers(localNodeID: kt.node, keychain: kt.keychain)(kt.database)
        var changed = 0
        for (node, publicKey) in publicKeys where node != kt.node {
            guard
                let remotePublicKey = Data(base64Encoded: publicKey),
                (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: remotePublicKey)) != nil,
                !linked.contains(where: {
                    $0.nodeID == node && $0.relationship == .owner && $0.remotePublicKey == remotePublicKey
                        && $0.localPrivateKey.rawRepresentation == privateKey.rawRepresentation
                })
            else { continue }
            try Task.checkCancellation()
            try await connectPeer(
                node: node,
                localPrivateKey: privateKey,
                remotePublicKey: remotePublicKey,
                as: .owner,
                localNodeID: kt.node,
                keychain: kt.keychain
            )(kt.database)
            changed += 1
        }
        if changed > 0 {
            await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
                contextID: nil, reason: "owned_devices_connected")(kt)
        }

        return changed
    }

    private static func devicePrivateKey(
        _ kt: any KeepTalkingOperationContext
    ) async throws -> Curve25519.KeyAgreement.PrivateKey {
        let relation = try await ensureLocalIdentityRelation(kt)
        guard let stored = try await kt.keychain.get(.nodeIdentityPriv(relationID: try relation.requireID())) else {
            throw KeepTalkingClientError.localIdentityPrivateKeyMissing
        }

        return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: stored)
    }
}
