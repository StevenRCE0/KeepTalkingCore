import Crypto
import FluentKit
import Foundation

struct KeepTalkingDirectPeerEntry: Sendable {
    let nodeID: UUID
    let relationship: KeepTalkingRelationship
    let remotePublicKey: Data
    let localPrivateKey: Curve25519.KeyAgreement.PrivateKey
}

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation
    private static func directPeers(
        _ database: any Database,
        localNodeID: UUID,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> [KeepTalkingDirectPeerEntry] {
        let outgoing = try await KeepTalkingNodeRelation.query(on: database)
            .filter(\.$from.$id == localNodeID)
            .filter(\.$to.$id != localNodeID)
            .all()
        let strongest = Dictionary(
            grouping: KeepTalkingNodeRelation.strongestFirst(outgoing),
            by: { $0.$to.id }
        ).compactMapValues(\.first)
        var entries: [KeepTalkingDirectPeerEntry] = []
        for (remoteNodeID, relation) in strongest where relation.relationship.isTrustedOrOwner {
            guard let relationID = relation.id,
                let privateKeyData = try await keychain.get(.nodeIdentityPriv(relationID: relationID)),
                let localPrivateKey = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKeyData),
                let remotePublicKey = try await latestRemotePublicKey(
                    of: remoteNodeID,
                    localNodeID: localNodeID,
                    on: database
                )
            else { continue }
            entries.append(
                KeepTalkingDirectPeerEntry(
                    nodeID: remoteNodeID,
                    relationship: relation.relationship,
                    remotePublicKey: remotePublicKey,
                    localPrivateKey: localPrivateKey
                )
            )
        }

        return entries.sorted { $0.nodeID.uuidString < $1.nodeID.uuidString }
    }

    @KeepTalkingOperation
    private static func revokeDirectTrust(
        _ database: any Database,
        of remoteNodeID: UUID,
        localNodeID: UUID
    ) async throws {
        let relations = try await KeepTalkingNodeRelation.rows(from: localNodeID, to: remoteNodeID, on: database)
        for relation in relations where relation.relationship.isTrustedOrOwner {
            relation.relationship = .pending
            try await relation.save(on: database)
        }
    }

    private static func latestRemotePublicKey(
        of remoteNodeID: UUID,
        localNodeID: UUID,
        on database: any Database
    ) async throws -> Data? {
        for relation in try await KeepTalkingNodeRelation.rows(from: remoteNodeID, to: localNodeID, on: database) {
            guard let relationID = relation.id else { continue }
            let keys = try await KeepTalkingNodeIdentityKey.query(on: database)
                .filter(\.$relation.$id == relationID)
                .sort(\.$createdAt, .descending)
                .all()
            if let key = keys.lazy.compactMap({ Data(base64Encoded: $0.publicKey) }).first(where: {
                $0.count == KeepTalkingDirectCrypto.publicKeyLength
            }) {
                return key
            }
        }

        return nil
    }
}
