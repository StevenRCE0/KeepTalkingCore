import Crypto
import FluentKit
import Foundation

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation
    private static func connectPeer(
        _ database: any Database,
        node peerID: UUID,
        scope: KeepTalkingNodeTrustScope,
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        remotePublicKey: Data,
        localNodeID: UUID,
        keychain: any KeepTalkingKeychainStore
    ) async throws {
        guard peerID != localNodeID else { throw KeepTalkingClientError.missingRelation }
        let outgoingID = try await database.transaction { db -> UUID in
            try await KeepTalkingNode.findOrCreate(localNodeID, on: db)
            try await KeepTalkingNode.findOrCreate(peerID, on: db)
            let outgoing = try await KeepTalkingNodeRelation.firstOrCreate(
                from: localNodeID,
                to: peerID,
                initial: mergedTrustRelationship(current: .pending, requestedScope: scope),
                on: db
            )
            let merged = mergedTrustRelationship(current: outgoing.relationship, requestedScope: scope)
            if merged != outgoing.relationship {
                outgoing.relationship = merged
                try await outgoing.save(on: db)
            }
            try await replaceIdentityKey(of: outgoing, with: Data(localPrivateKey.publicKey.rawRepresentation), on: db)
            let incoming = try await KeepTalkingNodeRelation.firstOrCreate(
                from: peerID,
                to: localNodeID,
                initial: .pending,
                on: db
            )
            try await replaceIdentityKey(of: incoming, with: remotePublicKey, on: db)
            return try outgoing.requireID()
        }
        try await keychain.set(
            .nodeIdentityPriv(relationID: outgoingID),
            value: Data(localPrivateKey.rawRepresentation)
        )
    }

    private static func replaceIdentityKey(
        of relation: KeepTalkingNodeRelation,
        with publicKey: Data,
        on database: any Database
    ) async throws {
        for key in try await relation.$identityKeys.get(on: database) {
            try await key.delete(on: database)
        }
        try await KeepTalkingNodeIdentityKey(
            relation: relation,
            publicKey: publicKey.base64EncodedString()
        ).save(on: database)
    }
}

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation(.public)
    private static func sendPeerInvite(
        _ kt: KeepTalkingClientContext,
        _ invite: KeepTalkingPeerInvite,
        claimingSlot: UUID? = nil
    ) throws {
        try KeepTalkingTransferActuator.sendEnvelope(
            KeepTalkingPeerInviteEnvelope(context: kt.config.contextID, invite: invite, claimingSlot: claimingSlot)
        )(kt)
    }
}
