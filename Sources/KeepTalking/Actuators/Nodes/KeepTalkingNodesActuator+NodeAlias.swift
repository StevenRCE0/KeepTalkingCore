import FluentKit
import Foundation

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation(.public)
    private static func stageAliasPermissionWithTrustInvitation(
        _ kt: KeepTalkingClientContext,
        contextID: UUID,
        aliasID: UUID,
        toNodeID: UUID,
        grantScope: KeepTalkingActionScope? = nil,
        lane: KeepTalkingGrantLane = .other
    ) async throws {
        let selfNode = try await requireNode(kt.config.node)(kt)

        try await KeepTalkingNodesActuator.stageAliasPermissionWithTrustInvitation(
            contextID: contextID,
            aliasID: aliasID,
            toNodeID: toNodeID,
            grantScope: grantScope,
            node: selfNode,
            callbackForBroadcasting: { reason in
                await broadcastLocalNodeState(reason: reason)(kt)
            }
        )(kt.database)
        await KeepTalkingActionsActuator.emitGrantCommits(
            [
                .init(
                    contextID: contextID,
                    toNodeID: toNodeID,
                    change: .aliasGranted(
                        reachesActionCount: await aliasReachCount(aliasID: aliasID)(kt)
                    ),
                    lane: lane
                )
            ]
        )(kt)
        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            contextID: contextID,
            reason:
                "stage_alias_permission alias=\(aliasID.uuidString.lowercased()) to=\(toNodeID.uuidString.lowercased())"
        )(kt)
    }

    @KeepTalkingOperation(.public)
    private static func grantAliasPermission(
        _ kt: KeepTalkingClientContext,
        aliasID: UUID,
        toNodeID: UUID,
        scope: KeepTalkingActionPermissionScope,
        grantScope: KeepTalkingActionScope? = nil,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly,
        lane: KeepTalkingGrantLane = .other
    ) async throws {
        let node = try await requireNode(kt.config.node)(kt)
        try await KeepTalkingNodesActuator.grantAliasPermission(
            aliasID: aliasID,
            toNodeID: toNodeID,
            scope: scope,
            grantScope: grantScope,
            eligibility: eligibility,
            node: node,
            callbackForBroadcasting: { reason in
                await broadcastLocalNodeState(reason: reason)(kt)
            }
        )(kt.database)
        await KeepTalkingActionsActuator.emitGrantCommits(
            [
                .init(
                    contextID: scope.context?.id,
                    toNodeID: toNodeID,
                    change: .aliasGranted(
                        reachesActionCount: await aliasReachCount(aliasID: aliasID)(kt)
                    ),
                    lane: lane
                )
            ]
        )(kt)
        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            contextID: scope.context?.id,
            reason:
                "grant_alias_permission alias=\(aliasID.uuidString.lowercased()) to=\(toNodeID.uuidString.lowercased())"
        )(kt)
    }

    @KeepTalkingOperation(.public)
    private static func setAliasPermissionScope(
        _ kt: KeepTalkingClientContext,
        aliasID: UUID,
        toNodeID: UUID,
        scope: KeepTalkingActionPermissionScope,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly
    ) async throws {
        let node = try await requireNode(kt.config.node)(kt)
        try await KeepTalkingNodesActuator.setAliasPermissionScope(
            aliasID: aliasID,
            toNodeID: toNodeID,
            scope: scope,
            eligibility: eligibility,
            node: node,
            callbackForBroadcasting: { reason in
                await broadcastLocalNodeState(reason: reason)(kt)
            }
        )(kt.database)
        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            contextID: scope.context?.id,
            reason:
                "set_alias_permission_scope alias=\(aliasID.uuidString.lowercased()) to=\(toNodeID.uuidString.lowercased())"
        )(kt)
    }

    @KeepTalkingOperation(.public)
    private static func revokeAliasPermission(
        _ kt: KeepTalkingClientContext,
        aliasID: UUID,
        fromNodeID: UUID,
        context: KeepTalkingContext? = nil,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly,
        lane: KeepTalkingGrantLane = .other
    ) async throws {
        let node = try await requireNode(kt.config.node)(kt)
        try await KeepTalkingNodesActuator.revokeAliasPermission(
            aliasID: aliasID,
            fromNodeID: fromNodeID,
            context: context,
            eligibility: eligibility,
            node: node,
            callbackForBroadcasting: { reason in
                await broadcastLocalNodeState(reason: reason)(kt)
            }
        )(kt.database)
        await KeepTalkingActionsActuator.emitGrantCommits(
            [
                .init(
                    contextID: context?.id,
                    toNodeID: fromNodeID,
                    change: .aliasRevoked,
                    lane: lane
                )
            ]
        )(kt)
        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            contextID: context?.id,
            reason:
                "revoke_alias_permission alias=\(aliasID.uuidString.lowercased()) from=\(fromNodeID.uuidString.lowercased())"
        )(kt)
    }

    @KeepTalkingOperation
    private static func aliasReachCount(
        _ kt: KeepTalkingClientContext,
        aliasID: UUID
    ) async -> Int {
        do {
            return try await KeepTalkingNodesActuator.aliasReachCount(
                aliasID: aliasID,
                hostNodeID: kt.config.node
            )(kt.database)
        } catch {
            return 0
        }
    }
}

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation(.public)
    private static func grantAliasPermission(
        _ database: any Database,
        aliasID: UUID,
        toNodeID: UUID,
        scope: KeepTalkingActionPermissionScope,
        grantScope: KeepTalkingActionScope? = nil,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly,
        node: KeepTalkingNode,
        callbackForBroadcasting: (@Sendable (String) async -> Void)? = nil
    ) async throws {
        try await upsertAliasPermission(
            database,
            aliasID: aliasID,
            toNodeID: toNodeID,
            scope: scope,
            grantScope: grantScope,
            eligibility: eligibility,
            mergingScope: true,
            node: node
        )

        await callbackForBroadcasting?(
            "grant alias=\(aliasID.uuidString.lowercased()) to=\(toNodeID.uuidString.lowercased())"
        )
    }

    @KeepTalkingOperation(.public)
    private static func setAliasPermissionScope(
        _ database: any Database,
        aliasID: UUID,
        toNodeID: UUID,
        scope: KeepTalkingActionPermissionScope,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly,
        node: KeepTalkingNode,
        callbackForBroadcasting: (@Sendable (String) async -> Void)? = nil
    ) async throws {
        try await database.transaction { database in
            try await upsertAliasPermission(
                database,
                aliasID: aliasID,
                toNodeID: toNodeID,
                scope: scope,
                grantScope: nil,
                eligibility: eligibility,
                mergingScope: false,
                node: node
            )
        }

        await callbackForBroadcasting?(
            "set alias scope=\(aliasID.uuidString.lowercased()) to=\(toNodeID.uuidString.lowercased())"
        )
    }

    private static func upsertAliasPermission(
        _ database: any Database,
        aliasID: UUID,
        toNodeID: UUID,
        scope: KeepTalkingActionPermissionScope,
        grantScope: KeepTalkingActionScope?,
        eligibility: KeepTalkingRelationEligibility,
        mergingScope: Bool,
        node: KeepTalkingNode
    ) async throws {
        let alias = try await requireActionTag(database, aliasID)
        let action = try await requireTaggedAction(database, alias)
        let hostNode = try await KeepTalkingActionsActuator.resolveGrantHostNode(
            for: action,
            authorizingNode: node
        )(database)
        let context = scope.context

        guard
            let hostNodeID = hostNode.id,
            let relation = try await KeepTalkingActionsActuator.preferredTrustedRelation(
                from: hostNodeID,
                to: toNodeID,
                allowing: context,
                eligibility: eligibility
            )(database)
        else {
            throw KeepTalkingClientError.relationNotTrustedOrOwned(toNodeID)
        }

        let relationID = try relation.requireID()
        let relationIDs =
            if mergingScope {
                [relationID]
            } else {
                try await KeepTalkingNodeRelation.query(on: database)
                    .filter(\.$from.$id, .equal, hostNodeID)
                    .filter(\.$to.$id, .equal, toNodeID)
                    .all()
                    .compactMap(\.id)
            }
        let matchingGrants = try await aliasGrants(
            database,
            matching: alias,
            relationIDs: relationIDs
        )
        let targetGrant = matchingGrants.first {
            $0.$relation.id == relationID
        }
        let permission =
            mergingScope
            ? grantScope
            : consolidatedPermission(from: matchingGrants)

        if let grant = targetGrant {
            grant.approvingContext =
                mergingScope
                ? KeepTalkingActionsActuator.mergedApprovingContext(
                    current: grant.approvingContext,
                    requestedScope: scope
                )
                : scope.approvingContext
            if let permission {
                grant.permission = permission
            } else if !mergingScope {
                grant.permission = nil
            }
            try await grant.update(on: database)
        } else {
            let grant = try KeepTalkingNodeRelationAliasRelation(
                relation: relation,
                alias: alias,
                approvingContext: scope.approvingContext,
                permission: permission
            )
            try await grant.create(on: database)
        }

        if !mergingScope {
            for grant in matchingGrants where grant !== targetGrant {
                try await grant.delete(on: database)
            }
        }
    }
}
