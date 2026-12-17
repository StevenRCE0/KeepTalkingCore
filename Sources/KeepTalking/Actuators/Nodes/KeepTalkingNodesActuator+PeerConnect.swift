import Crypto
import FluentKit
import Foundation

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation
    private static func connectPeer(
        _ database: any Database,
        node peerID: UUID,
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        remotePublicKey: Data,
        localNodeID: UUID,
        keychain: any KeepTalkingKeychainStore
    ) async throws {
        guard peerID != localNodeID else { throw KeepTalkingClientError.missingRelation }
        let outgoingID = try await database.transaction { db -> UUID in
            try await KeepTalkingNode.findOrCreate(localNodeID, on: db)
            try await KeepTalkingNode.findOrCreate(peerID, on: db)
            let outgoing = try await trustedRelation(from: localNodeID, to: peerID, on: db)
            try await replaceIdentityKey(of: outgoing, with: Data(localPrivateKey.publicKey.rawRepresentation), on: db)
            let incoming = try await trustedRelation(from: peerID, to: localNodeID, on: db)
            try await replaceIdentityKey(of: incoming, with: remotePublicKey, on: db)
            return try outgoing.requireID()
        }
        try await keychain.set(
            .nodeIdentityPriv(relationID: outgoingID),
            value: Data(localPrivateKey.rawRepresentation)
        )
    }

    private static func trustedRelation(
        from fromID: UUID,
        to toID: UUID,
        on database: any Database
    ) async throws -> KeepTalkingNodeRelation {
        let relation = try await KeepTalkingNodeRelation.firstOrCreate(
            from: fromID,
            to: toID,
            initial: .trusted,
            on: database
        )
        if relation.relationship == .seen {
            relation.relationship = .trusted
            try await relation.save(on: database)
        }
        return relation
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
        _ kt: any KeepTalkingReceivingContext,
        _ invite: KeepTalkingPeerInvite,
        claimingSlot: UUID? = nil
    ) throws {
        try KeepTalkingTransferActuator.sendEnvelope(
            KeepTalkingPeerInviteEnvelope(context: kt.config.contextID, invite: invite, claimingSlot: claimingSlot)
        )(kt)
    }
}
