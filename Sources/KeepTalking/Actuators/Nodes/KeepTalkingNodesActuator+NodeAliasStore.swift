import FluentKit
import Foundation

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation(.public)
    private static func stageAliasPermissionWithTrustInvitation(
        _ database: any Database,
        contextID: UUID,
        aliasID: UUID,
        toNodeID: UUID,
        grantScope: KeepTalkingActionScope? = nil,
        node: KeepTalkingNode,
        callbackForBroadcasting: (@Sendable (String) async -> Void)? = nil
    ) async throws {
        let context = try await KeepTalkingContextActuator.requireContext(contextID)(database)
        let alias = try await requireActionTag(database, aliasID)
        let action = try await requireTaggedAction(database, alias)
        let hostNode = try await KeepTalkingActionsActuator.resolveGrantHostNode(
            for: action,
            authorizingNode: node
        )(database)
        guard let hostNodeID = hostNode.id else {
            throw KeepTalkingClientError.missingNode
        }

        let alreadyTrusted =
            try await KeepTalkingActionsActuator.preferredTrustedRelation(
                from: hostNodeID,
                to: toNodeID,
                allowing: context
            )(database) != nil

        if !alreadyTrusted {
            try await KeepTalkingTrustActuator.upsertTrustInvitation(
                contextID: contextID,
                inviterNodeID: hostNodeID,
                recipientNodeID: toNodeID,
                direction: .outgoing,
                status: .pending
            )(database)
        }

        try await grantAliasPermission(
            aliasID: aliasID,
            toNodeID: toNodeID,
            scope: .context(context),
            grantScope: grantScope,
            eligibility: .grantStaging,
            node: node,
            callbackForBroadcasting: callbackForBroadcasting
        )(database)
    }

    @KeepTalkingOperation(.public)
    private static func revokeAliasPermission(
        _ database: any Database,
        aliasID: UUID,
        fromNodeID: UUID,
        context: KeepTalkingContext? = nil,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly,
        node: KeepTalkingNode,
        callbackForBroadcasting: (@Sendable (String) async -> Void)? = nil
    ) async throws {
        let alias = try await requireActionTag(database, aliasID)
        let action = try await requireTaggedAction(database, alias)
        let hostNode = try await KeepTalkingActionsActuator.resolveGrantHostNode(
            for: action,
            authorizingNode: node
        )(database)
        guard let hostNodeID = hostNode.id else {
            throw KeepTalkingClientError.missingNode
        }

        let relations = try await KeepTalkingActionsActuator.trustedRelations(
            from: hostNodeID,
            to: fromNodeID,
            allowing: context,
            eligibility: eligibility
        )(database)
        let grants = try await aliasGrants(
            database,
            matching: alias,
            relationIDs: relations.compactMap(\.id)
        )

        for grant in grants {
            try await revoke(database, grant, in: context)
        }

        try await KeepTalkingTrustActuator.reconcilePendingTrustInvitations(
            from: hostNodeID,
            to: fromNodeID,
            in: context
        )(database)

        await callbackForBroadcasting?(
            "revoke alias=\(aliasID.uuidString.lowercased()) from=\(fromNodeID.uuidString.lowercased())"
        )
    }

    @KeepTalkingOperation
    private static func aliasReachCount(
        _ database: any Database,
        aliasID: UUID,
        hostNodeID: UUID
    ) async throws -> Int {
        guard
            let alias = try await KeepTalkingMapping.find(aliasID, on: database),
            alias.kind == .tag
        else { return 0 }
        let actionIDs = try await KeepTalkingMapping.query(on: database)
            .filter(\.$kind == .tag)
            .filter(\.$normalizedValue == alias.normalizedValue)
            .all()
            .filter { $0.deletedAt == nil && $0.namespace == alias.namespace }
            .compactMap { mapping -> UUID? in
                guard case .action(let actionID)? = mapping.target else { return nil }
                return actionID
            }
        guard !actionIDs.isEmpty else { return 0 }
        return try await KeepTalkingAction.query(on: database)
            .filter(\.$id ~~ actionIDs)
            .filter(\.$node.$id == hostNodeID)
            .count()
    }

    @KeepTalkingOperation(.public)
    private static func grantedNodeIDs(
        _ database: any Database,
        forAlias aliasID: UUID,
        context: KeepTalkingContext? = nil,
        node: KeepTalkingNode
    ) async throws -> Set<UUID> {
        let scopes = try await grantedAliasScopes(
            forAlias: aliasID,
            node: node
        )(database)
        return Set(
            scopes.compactMap { nodeID, scope in
                scope.applicable(in: context) ? nodeID : nil
            }
        )
    }

    @KeepTalkingOperation(.public)
    private static func grantedAliasScopes(
        _ database: any Database,
        forAlias aliasID: UUID,
        node: KeepTalkingNode
    ) async throws -> [UUID: KeepTalkingNodeRelationApprovingContext] {
        let alias = try await requireActionTag(database, aliasID)
        let action = try await requireTaggedAction(database, alias)
        let hostNode = try await KeepTalkingActionsActuator.resolveGrantHostNode(
            for: action,
            authorizingNode: node
        )(database)
        guard let hostNodeID = hostNode.id else { return [:] }

        let relations = try await KeepTalkingNodeRelation.query(on: database)
            .filter(\.$from.$id == hostNodeID)
            .all()
        let relationByID = Dictionary(
            uniqueKeysWithValues: relations.compactMap { relation in
                relation.id.map { ($0, relation) }
            }
        )
        let grants = try await aliasGrants(
            database,
            matching: alias,
            relationIDs: Array(relationByID.keys)
        )

        var scopes: [UUID: KeepTalkingNodeRelationApprovingContext] = [:]
        for grant in grants {
            guard
                let relation = relationByID[grant.$relation.id],
                let effectiveScope = grant.approvingContext?.restricted(
                    to: relation.relationship
                )
            else {
                continue
            }
            scopes[relation.$to.id] = scopes[relation.$to.id]
                .merging(effectiveScope)
        }
        return scopes
    }

    @KeepTalkingOperation
    private static func aliasGrantPermissions(
        _ database: any Database,
        forActionID actionID: UUID,
        relationIDs: [UUID],
        context: KeepTalkingContext?
    ) async throws -> [KeepTalkingActionScope] {
        guard !relationIDs.isEmpty else { return [] }

        let actionTags = try await KeepTalkingMapping.query(on: database)
            .filter(\.$action.$id, .equal, actionID)
            .filter(\.$kind, .equal, .tag)
            .filter(\.$deletedAt == nil)
            .all()
        guard !actionTags.isEmpty else { return [] }

        return try await KeepTalkingNodeRelationAliasRelation.query(on: database)
            .filter(\.$relation.$id ~~ relationIDs)
            .with(\.$alias)
            .all()
            .filter { grant in
                grant.applicable(in: context)
                    && actionTags.contains { tag in
                        grant.alias.kind == tag.kind
                            && grant.alias.namespace == tag.namespace
                            && grant.alias.normalizedValue == tag.normalizedValue
                    }
            }
            .map { $0.permission ?? .all }
    }

    static func requireActionTag(
        _ database: any Database,
        _ aliasID: UUID
    ) async throws -> KeepTalkingMapping {
        guard
            let alias = try await KeepTalkingMapping.find(aliasID, on: database),
            alias.kind == .tag,
            alias.target != nil
        else {
            throw KeepTalkingClientError.missingMapping(aliasID)
        }
        return alias
    }

    static func requireTaggedAction(
        _ database: any Database,
        _ alias: KeepTalkingMapping
    ) async throws -> KeepTalkingAction {
        guard
            case .action(let actionID)? = alias.target,
            let action = try await KeepTalkingAction.find(actionID, on: database)
        else {
            throw KeepTalkingClientError.missingAction
        }
        return action
    }

    static func aliasGrants(
        _ database: any Database,
        matching alias: KeepTalkingMapping,
        relationIDs: [UUID]
    ) async throws -> [KeepTalkingNodeRelationAliasRelation] {
        guard !relationIDs.isEmpty else { return [] }

        return try await KeepTalkingNodeRelationAliasRelation.query(on: database)
            .filter(\.$relation.$id ~~ relationIDs)
            .with(\.$alias)
            .all()
            .filter {
                $0.alias.kind == alias.kind
                    && $0.alias.namespace == alias.namespace
                    && $0.alias.normalizedValue == alias.normalizedValue
            }
    }

    private static func revoke(
        _ database: any Database,
        _ grant: KeepTalkingNodeRelationAliasRelation,
        in context: KeepTalkingContext?
    ) async throws {
        guard let context else {
            try await grant.delete(on: database)
            return
        }
        guard case .contexts(let contexts) = grant.approvingContext else {
            try await grant.delete(on: database)
            return
        }

        let remaining = contexts.filter { $0.id != context.id }
        if remaining.isEmpty {
            try await grant.delete(on: database)
        } else {
            grant.approvingContext = .contexts(remaining)
            try await grant.update(on: database)
        }
    }

    static func consolidatedPermission(
        from grants: [KeepTalkingNodeRelationAliasRelation]
    ) -> KeepTalkingActionScope? {
        guard !grants.isEmpty else { return nil }
        let permission = KeepTalkingActionScope.union(
            grants.map { $0.permission ?? .all }
        )
        return permission.isUnrestricted ? nil : permission
    }
}

extension KeepTalkingActionPermissionScope {
    var approvingContext: KeepTalkingNodeRelationApprovingContext {
        switch self {
            case .all:
                .all
            case .context(let context):
                .contexts([context])
        }
    }

    var context: KeepTalkingContext? {
        switch self {
            case .all: nil
            case .context(let context): context
        }
    }
}

extension Optional where Wrapped == KeepTalkingNodeRelationApprovingContext {
    fileprivate func merging(
        _ other: KeepTalkingNodeRelationApprovingContext
    ) -> KeepTalkingNodeRelationApprovingContext {
        guard let current = self else { return other }
        switch (current, other) {
            case (.all, _), (_, .all):
                return .all
            case (.contexts(let lhs), .contexts(let rhs)):
                return .contexts(Array(Set(lhs + rhs)))
        }
    }
}

extension KeepTalkingNodeRelationApprovingContext {
    fileprivate func restricted(
        to relationship: KeepTalkingRelationship
    ) -> KeepTalkingNodeRelationApprovingContext? {
        switch self {
            case .all:
                switch relationship {
                    case .owner, .trustedInAllContext:
                        return .all
                    case .trusted(let contexts):
                        return contexts.isEmpty ? nil : .contexts(contexts)
                    case .pending, .preTrusted:
                        return nil
                }
            case .contexts(let contexts):
                let allowed = contexts.filter {
                    relationship.allows(context: $0)
                }
                return allowed.isEmpty ? nil : .contexts(allowed)
        }
    }
}
