import Crypto
import FluentKit
import Foundation

extension KeepTalkingNodesActuator {
    static func ensureLocalIdentityRelation(
        _ kt: KeepTalkingClientContext
    ) async throws -> KeepTalkingNodeRelation {
        let database = kt.localStore.database
        _ = try await getCurrentNodeInstance()(kt)
        let relation = try await KeepTalkingNodeRelation.firstOrCreate(
            from: kt.config.node,
            to: kt.config.node,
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

    @KeepTalkingOperation
    private static func handleIncomingP2PPresence(
        _ kt: KeepTalkingClientContext,
        _ presence: KeepTalkingP2PPresencePayload
    ) async throws {
        let nodeIDText = presence.node.uuidString.lowercased()
        do {
            try await markNodeDiscovered(presence.node)(kt)
        } catch {
            kt.client.debug(
                "mark node discovered failed node=\(nodeIDText) error=\(error.localizedDescription)"
            )
        }
    }
}

extension KeepTalkingNodesActuator {
    /// Replace the current node-trust scope for an existing relation.
    @KeepTalkingOperation(.public)
    private static func updateTrustedContexts(
        _ database: any Database,
        node targetNodeID: UUID,
        allContexts: Bool,
        contextIDs: Set<UUID>,
        localNodeID: UUID
    ) async throws {
        guard
            let relation = try await KeepTalkingNodeRelation.query(on: database)
                .filter(\.$from.$id, .equal, localNodeID)
                .filter(\.$to.$id, .equal, targetNodeID)
                .first()
        else {
            throw KeepTalkingClientError.missingRelation
        }

        if case .owner = relation.relationship {
            return
        }

        if allContexts {
            relation.relationship = .trustedInAllContext
        } else if contextIDs.isEmpty {
            throw KeepTalkingClientError.invalidTrustScope
        } else {
            let contexts = try await KeepTalkingContext.query(on: database)
                .filter(\.$id ~~ Array(contextIDs))
                .all()
            relation.relationship = .trusted(contexts)
        }
        try await relation.save(on: database)
    }

    /// Marks a remote node as trusted or owned and returns the local public key for that relation.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func trust(
        _ database: any Database,
        node targetNodeID: UUID,
        scope: KeepTalkingNodeTrustScope = .allContexts,
        own: Bool = false,
        localNode: KeepTalkingNode,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> String {
        let localNodeID = try localNode.requireID()

        try await KeepTalkingNode.findOrCreate(targetNodeID, on: database)

        let initial: KeepTalkingRelationship
        if own {
            initial = .owner
        } else {
            switch scope {
                case .allContexts:
                    initial = .trustedInAllContext
                case .context(let context):
                    initial = .trusted([context])
            }
        }
        let relation = try await KeepTalkingNodeRelation.firstOrCreate(
            from: localNodeID,
            to: targetNodeID,
            initial: initial,
            on: database
        )
        let merged =
            own
            ? KeepTalkingRelationship.owner
            : mergedTrustRelationship(current: relation.relationship, requestedScope: scope)
        if merged != relation.relationship {
            relation.relationship = merged
            try await relation.save(on: database)
        }

        return try await ensureOutgoingIdentityKeypair(
            for: relation,
            keychain: keychain
        )(database).publicKey
    }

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

    /// Records a remote node's public key so it can complete a pending trust handshake.
    @KeepTalkingOperation(.public)
    private static func lure(
        _ database: any Database,
        node sourceNodeID: UUID,
        publicKey: String,
        localNodeID: UUID,
        overwrite: Bool = false
    ) async throws {
        let trimmedPublicKey = publicKey.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmedPublicKey.isEmpty else {
            throw KeepTalkingKVServiceError.invalidStoredValue
        }
        guard
            let publicKeyData = Data(base64Encoded: trimmedPublicKey),
            (try? Curve25519.KeyAgreement.PublicKey(
                rawRepresentation: publicKeyData
            )) != nil
        else {
            throw KeepTalkingKVServiceError.invalidStoredValue
        }
        guard sourceNodeID != localNodeID else {
            return
        }

        let (relation, existingIdentityKey) = try await identityKey(
            for: sourceNodeID,
            localNodeID: localNodeID
        )(database)
        guard let relation else {
            throw KeepTalkingClientError.missingRelation
        }

        if !overwrite && existingIdentityKey != nil {
            return
        }
        if overwrite {
            let existingKeys = try await relation.$identityKeys.get(on: database)
            for key in existingKeys {
                try await key.delete(on: database)
            }
        }

        let identityKey = try KeepTalkingNodeIdentityKey(
            relation: relation,
            publicKey: trimmedPublicKey
        )
        try await identityKey.save(on: database)
    }

    @KeepTalkingOperation(.public)
    private static func identityKey(
        _ database: any Database,
        for sourceNodeID: UUID,
        localNodeID: UUID
    ) async throws -> (
        relation: KeepTalkingNodeRelation?,
        identityKey: KeepTalkingNodeIdentityKey?
    ) {
        guard try await KeepTalkingNode.find(localNodeID, on: database) != nil else {
            throw KeepTalkingClientError.missingNode
        }

        try await KeepTalkingNode.findOrCreate(sourceNodeID, on: database)
        let relation = try await KeepTalkingNodeRelation.firstOrCreate(
            from: sourceNodeID,
            to: localNodeID,
            initial: .pending,
            on: database
        )

        guard relation.id != nil else {
            return (nil, nil)
        }

        let existingKeys = try await relation.$identityKeys.get(on: database)
        return (relation, existingKeys.first)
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

            try await KeepTalkingTrustActuator.deleteTrustInvitations(
                involving: nodeID
            )(database)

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

    private static func mergedTrustRelationship(
        current: KeepTalkingRelationship,
        requestedScope: KeepTalkingNodeTrustScope
    ) -> KeepTalkingRelationship {
        switch requestedScope {
            case .allContexts:
                switch current {
                    case .owner:
                        return .owner
                    case .trustedInAllContext, .trusted, .preTrusted, .pending:
                        return .trustedInAllContext
                }
            case .context(let context):
                switch current {
                    case .owner, .trustedInAllContext:
                        return current
                    case .trusted(let existingContexts):
                        var merged = Set(existingContexts)
                        merged.insert(context)
                        return .trusted(Array(merged))
                    case .preTrusted, .pending:
                        return .trusted([context])
                }
        }
    }
}
