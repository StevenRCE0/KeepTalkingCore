import Crypto
import FluentKit
import Foundation

extension KeepTalkingNodesActuator {
    static func ensureLocalIdentityRelation(
        _ kt: any KeepTalkingOperationContext
    ) async throws -> KeepTalkingNodeRelation {
        let database = kt.database
        _ = try await getCurrentNodeInstance()(kt)
        let relation = try await KeepTalkingNodeRelation.firstOrCreate(
            from: kt.node,
            to: kt.node,
            initial: .owner,
            on: database
        )
        if relation.relationship != .owner {
            relation.relationship = .owner
            try await relation.save(on: database)
        }

        _ = try await KeepTalkingNodesActuator.ensureOutgoingIdentityKeypair(
            for: relation,
            keychain: kt.keychain
        )(database)

        return relation
    }
}

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation
    private static func ensureOutgoingIdentityKeypair(
        _ database: any Database,
        for relation: KeepTalkingNodeRelation,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> KeepTalkingNodeIdentityKey {
        guard let relationID = relation.id else {
            throw KeepTalkingClientError.missingRelation
        }

        if let existingKeypair = try await KeepTalkingNodeIdentityKey.query(on: database)
            .filter(\.$relation.$id, .equal, relationID)
            .sort(\.$createdAt, .descending)
            .first()
        {
            if try await keychain.get(.nodeIdentityPriv(relationID: relationID)) != nil {
                return existingKeypair
            }
            let regenerated = Curve25519.KeyAgreement.PrivateKey()
            try await keychain.set(
                .nodeIdentityPriv(relationID: relationID),
                value: Data(regenerated.rawRepresentation)
            )
            existingKeypair.publicKey = Data(regenerated.publicKey.rawRepresentation)
                .base64EncodedString()
            try await existingKeypair.save(on: database)
            return existingKeypair
        }

        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = Data(privateKey.publicKey.rawRepresentation)
            .base64EncodedString()
        let keypair = try KeepTalkingNodeIdentityKey(
            relation: relation,
            publicKey: publicKey
        )
        try await keypair.save(on: database)
        try await keychain.set(
            .nodeIdentityPriv(relationID: relationID),
            value: Data(privateKey.rawRepresentation)
        )
        return keypair
    }

    @KeepTalkingOperation(.public)
    private static func eraseRemoteNodeRelationsAndNonLocalActionRelations(
        _ database: any Database,
        preservingLocalNode localNode: KeepTalkingNode
    ) async throws {
        let localNodeID = try localNode.requireID()

        try await database.transaction { database in
            let localRelations = try await KeepTalkingNodeRelation.query(on: database)
                .filter(\.$from.$id, .equal, localNodeID)
                .filter(\.$to.$id, .equal, localNodeID)
                .all()

            let preservedLocalRelation = try await KeepTalkingNodeRelation.firstOrCreate(
                from: localNodeID,
                to: localNodeID,
                initial: .owner,
                on: database
            )
            if preservedLocalRelation.relationship != .owner {
                preservedLocalRelation.relationship = .owner
                try await preservedLocalRelation.save(on: database)
            }

            let preservedLocalRelationID = try preservedLocalRelation.requireID()

            for relation in localRelations
            where relation.id != preservedLocalRelationID {
                try await relation.delete(on: database)
            }

            let remoteRelations = try await KeepTalkingNodeRelation.query(on: database)
                .all()
                .filter { relation in
                    !(relation.$from.id == localNodeID && relation.$to.id == localNodeID)
                }

            for relation in remoteRelations {
                try await relation.delete(on: database)
            }

            let remainingActionRelations =
                try await KeepTalkingNodeRelationActionRelation.query(on: database).all()

            for relation in remainingActionRelations
            where relation.$relation.id != preservedLocalRelationID {
                try await relation.delete(on: database)
            }
        }
    }

    /// Removes a node and everything anchored to it from the local database.
    @KeepTalkingOperation(.public)
    private static func deleteNodeLocally(
        _ database: any Database,
        _ nodeID: UUID,
        localNodeID: UUID,
        blobStore: KeepTalkingBlobStore? = nil
    ) async throws {
        guard nodeID != localNodeID else { return }

        let avatarBlobIDs = try await KeepTalkingNodesActuator.mappingBlobIDs(
            KeepTalkingMapping.query(on: database).filter(\.$node.$id == nodeID)
        )

        try await database.transaction { database in
            let relations = try await KeepTalkingNodeRelation.query(on: database)
                .group(.or) { group in
                    group.filter(\.$from.$id, .equal, nodeID)
                    group.filter(\.$to.$id, .equal, nodeID)
                }
                .all()
            let relationIDs = relations.compactMap(\.id)
            if !relationIDs.isEmpty {
                try await KeepTalkingNodeIdentityKey.query(on: database)
                    .filter(\.$relation.$id ~~ relationIDs)
                    .delete()
                try await KeepTalkingNodeRelationActionRelation.query(on: database)
                    .filter(\.$relation.$id ~~ relationIDs)
                    .delete()
            }
            for relation in relations {
                try await relation.delete(on: database)
            }

            let ownedActions = try await KeepTalkingAction.query(on: database)
                .filter(\.$node.$id, .equal, nodeID)
                .all()
            let ownedActionIDs = ownedActions.compactMap(\.id)
            if !ownedActionIDs.isEmpty {
                try await KeepTalkingNodeRelationActionRelation.query(on: database)
                    .filter(\.$action.$id ~~ ownedActionIDs)
                    .delete()
            }
            for action in ownedActions {
                try await action.delete(on: database)
            }

            try await KeepTalkingNodesActuator.removePeerIntents(node: nodeID)(database)

            if let node = try await KeepTalkingNode.find(nodeID, on: database) {
                try await node.delete(on: database)
            }
        }

        if let blobStore, !avatarBlobIDs.isEmpty {
            try await KeepTalkingTransferActuator.pruneStrayBlobs(
                among: avatarBlobIDs,
                blobStore: blobStore
            )(database)
        }
    }

    @KeepTalkingOperation(.public)
    private static func knownNodeIDs(_ database: any Database) async throws -> [UUID] {
        return try await KeepTalkingMessagingActuator.allIDs(
            of: KeepTalkingNode.self
        )(database)
    }
}
