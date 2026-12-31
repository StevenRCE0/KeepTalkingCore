import FluentKit
import Foundation

extension KeepTalkingActionsActuator {
    @KeepTalkingOperation
    private static func preferredTrustedRelation(
        _ database: any Database,
        from fromNodeID: UUID,
        to toNodeID: UUID,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly
    ) async throws -> KeepTalkingNodeRelation? {
        try await trustedRelations(
            from: fromNodeID,
            to: toNodeID,
            eligibility: eligibility
        )(database).first
    }

    @KeepTalkingOperation
    private static func trustedRelations(
        _ database: any Database,
        from fromNodeID: UUID,
        to toNodeID: UUID,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly
    ) async throws -> [KeepTalkingNodeRelation] {
        try await KeepTalkingNodeRelation.rows(from: fromNodeID, to: toNodeID, on: database)
            .filter { eligibility.admits($0.relationship) }
    }

    @KeepTalkingOperation
    private static func resolveGrantHostNode(
        _ database: any Database,
        for action: KeepTalkingAction,
        authorizingNode: KeepTalkingNode
    ) async throws -> KeepTalkingNode {
        let actionID = try action.requireID()
        let authorizingNodeID = try authorizingNode.requireID()

        guard let hostNodeID = action.$node.id else {
            throw KeepTalkingClientError.actionNotHostedLocally(actionID)
        }
        if hostNodeID == authorizingNodeID {
            return authorizingNode
        }

        guard
            let ownershipRelation = try await KeepTalkingNodeRelation.strongest(
                from: authorizingNodeID,
                to: hostNodeID,
                on: database
            ),
            ownershipRelation.relationship == .owner,
            let hostNode = try await KeepTalkingNode.find(hostNodeID, on: database)
        else {
            throw KeepTalkingClientError.actionNotHostedLocally(actionID)
        }

        return hostNode
    }

    static func mergedApprovingContext(
        current: KeepTalkingNodeRelationApprovingContext?,
        requestedScope: KeepTalkingActionPermissionScope
    ) -> KeepTalkingNodeRelationApprovingContext {
        switch requestedScope {
            case .all:
                return .all
            case .context(let approvingContext):
                switch current {
                    case .all:
                        return .contexts([approvingContext])
                    case .contexts(let originalContexts):
                        guard !originalContexts.contains(where: { $0.id == approvingContext.id }) else {
                            return .contexts(originalContexts)
                        }
                        return .contexts(originalContexts + [approvingContext])
                    case nil:
                        return .contexts([approvingContext])
                }
        }
    }

    @KeepTalkingOperation(.public)
    private static func grantActionPermission(
        _ database: any Database,
        actionID: UUID,
        toNodeID: UUID,
        scope: KeepTalkingActionPermissionScope,
        grantScope: KeepTalkingActionScope? = nil,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly,
        node: KeepTalkingNode,
        callbackForBroadcasting: (@Sendable (String) async -> Void)? = nil
    ) async throws {
        guard let action = try await KeepTalkingAction.find(actionID, on: database) else {
            throw KeepTalkingClientError.actionNotHostedLocally(actionID)
        }
        let hostNode = try await resolveGrantHostNode(
            for: action,
            authorizingNode: node
        )(database)
        guard
            let hostNodeID = hostNode.id,
            let relation = try await preferredTrustedRelation(
                from: hostNodeID,
                to: toNodeID,
                eligibility: eligibility
            )(database)
        else {
            throw KeepTalkingClientError.relationNotTrustedOrOwned(toNodeID)
        }

        let existingRelation = try await relation.$actionRelations.query(on: database)
            .filter(\.$action.$id == actionID)
            .first()

        if let targetActionRelation = existingRelation {
            targetActionRelation.approvingContext = mergedApprovingContext(
                current: targetActionRelation.approvingContext,
                requestedScope: scope
            )
            if let grantScope {
                targetActionRelation.permission = grantScope
            }
            try await targetActionRelation.update(on: database)
        } else {
            let newRelation: KeepTalkingNodeRelationActionRelation
            switch scope {
                case .all:
                    newRelation = try .init(
                        relation: relation,
                        action: action,
                        approvingContext: .all,
                        permission: grantScope
                    )
                case .context(let approvingContext):
                    newRelation = try .init(
                        relation: relation,
                        action: action,
                        approvingContext: .contexts([approvingContext]),
                        permission: grantScope
                    )
            }
            try await newRelation.create(on: database)
        }

        await callbackForBroadcasting?(
            "grant action=\(actionID.uuidString.lowercased()) to=\(toNodeID.uuidString.lowercased())"
        )
    }

    @KeepTalkingOperation(.public)
    private static func grantActionPermission(
        _ database: any Database,
        transaction: KeepTalkingGrantTransaction,
        node: KeepTalkingNode,
        callbackForBroadcasting: (@Sendable (String) async -> Void)? = nil
    ) async throws {
        let entries = transaction.entries
        guard !entries.isEmpty else { return }

        try await database.transaction { database in
            for entry in entries {
                switch entry.change {
                    case .grant(let scope):
                        if let contextID = entry.key.contextID {
                            try await stageActionPermission(
                                contextID: contextID,
                                actionID: entry.key.actionID,
                                toNodeID: entry.key.nodeID,
                                grantScope: scope,
                                node: node
                            )(database)
                        } else {
                            try await grantActionPermission(
                                actionID: entry.key.actionID,
                                toNodeID: entry.key.nodeID,
                                scope: .all,
                                grantScope: scope,
                                node: node
                            )(database)
                        }
                    case .revoke:
                        let context: KeepTalkingContext?
                        if let contextID = entry.key.contextID {
                            context = try await KeepTalkingContextActuator.requireContext(
                                contextID
                            )(database)
                        } else {
                            context = nil
                        }
                        try await revokeActionPermission(
                            actionID: entry.key.actionID,
                            fromNodeID: entry.key.nodeID,
                            context: context,
                            eligibility: context == nil ? .trustedOnly : .grantStaging,
                            node: node
                        )(database)
                }
            }
        }

        await callbackForBroadcasting?(
            "grant transaction entries=\(entries.count)"
        )
    }

    @KeepTalkingOperation(.public)
    private static func stageActionPermission(
        _ database: any Database,
        contextID: UUID,
        actionID: UUID,
        toNodeID: UUID,
        grantScope: KeepTalkingActionScope? = nil,
        node: KeepTalkingNode,
        callbackForBroadcasting: (@Sendable (String) async -> Void)? = nil
    ) async throws {
        let context = try await KeepTalkingContextActuator.requireContext(contextID)(database)
        guard let action = try await KeepTalkingAction.find(actionID, on: database) else {
            throw KeepTalkingClientError.actionNotHostedLocally(actionID)
        }
        let hostNode = try await resolveGrantHostNode(
            for: action,
            authorizingNode: node
        )(database)
        guard let hostNodeID = hostNode.id else {
            throw KeepTalkingClientError.missingNode
        }

        let alreadyTrusted =
            try await preferredTrustedRelation(
                from: hostNodeID,
                to: toNodeID
            )(database) != nil

        if !alreadyTrusted {
            try await KeepTalkingNodesActuator.stagePeerIntent(
                node: toNodeID,
                host: hostNodeID,
                in: contextID
            )(database)
        }

        try await grantActionPermission(
            actionID: actionID,
            toNodeID: toNodeID,
            scope: .context(context),
            grantScope: grantScope,
            eligibility: .grantStaging,
            node: node,
            callbackForBroadcasting: callbackForBroadcasting
        )(database)
    }

    @KeepTalkingOperation(.public)
    private static func allowedActionScope(
        _ database: any Database,
        node: KeepTalkingNode,
        action: KeepTalkingAction,
        context: KeepTalkingContext?,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly
    ) async throws -> KeepTalkingActionScope? {
        guard let hostNodeID = action.$node.id else { return nil }
        let nodeID = try node.requireID()
        let actionID = try action.requireID()

        let relationIDs = try await trustedRelations(
            from: hostNodeID,
            to: nodeID,
            eligibility: eligibility
        )(database)
        .compactMap(\.id)
        guard !relationIDs.isEmpty else { return nil }

        let directPermissions =
            try await KeepTalkingNodeRelationActionRelation
            .query(on: database)
            .filter(\.$relation.$id ~~ relationIDs)
            .filter(\.$action.$id, .equal, actionID)
            .all()
            .filter { $0.applicable(in: context) }
            .map { $0.permission ?? .all }
        let aliasPermissions = try await KeepTalkingNodesActuator.aliasGrantPermissions(
            forActionID: actionID,
            relationIDs: relationIDs,
            context: context
        )(database)
        let permissions = directPermissions + aliasPermissions
        guard !permissions.isEmpty else { return nil }
        return KeepTalkingActionScope.union(permissions)
    }

    @KeepTalkingOperation(.public)
    private static func isActionGrantedToNode(
        _ database: any Database,
        node: KeepTalkingNode,
        action: KeepTalkingAction,
        context: KeepTalkingContext?,
        selfNode: KeepTalkingNode
    ) async throws -> Bool {
        _ = try selfNode.requireID()
        guard
            let scope = try await allowedActionScope(
                node: node,
                action: action,
                context: context
            )(database)
        else {
            return false
        }

        return !scope.isDenied
    }

    @KeepTalkingOperation
    private static func holdsAnyGrant(
        _ database: any Database,
        from hostNodeID: UUID,
        to targetNodeID: UUID,
        in context: KeepTalkingContext
    ) async throws -> Bool {
        let node = KeepTalkingNode(id: targetNodeID)
        let hostedActions = try await KeepTalkingAction.query(on: database)
            .filter(\.$node.$id == hostNodeID)
            .all()

        for action in hostedActions {
            let scope = try await allowedActionScope(
                node: node,
                action: action,
                context: context,
                eligibility: .grantStaging
            )(database)
            if scope != nil {
                return true
            }
        }
        return false
    }

    @KeepTalkingOperation(.public)
    private static func revokeActionPermission(
        _ database: any Database,
        actionID: UUID,
        fromNodeID: UUID,
        context: KeepTalkingContext? = nil,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly,
        node: KeepTalkingNode,
        callbackForBroadcasting: (@Sendable (String) async -> Void)? = nil
    ) async throws {
        let hostNode = try await resolveGrantHostNode(
            for: try await KeepTalkingAction.find(actionID, on: database)
                ?? { throw KeepTalkingClientError.actionNotHostedLocally(actionID) }(),
            authorizingNode: node
        )(database)

        guard
            let hostNodeID = hostNode.id,
            let relation = try await preferredTrustedRelation(
                from: hostNodeID,
                to: fromNodeID,
                eligibility: eligibility
            )(database)
        else {
            throw KeepTalkingClientError.relationNotTrustedOrOwned(fromNodeID)
        }

        let actionRelations = try await relation.$actionRelations.query(on: database)
            .filter(\.$action.$id == actionID)
            .all()

        for actionRelation in actionRelations {
            try await actionRelation.delete(on: database)
        }

        try await KeepTalkingNodesActuator.reconcilePeerIntents(
            from: hostNodeID,
            to: fromNodeID,
            in: context
        )(database)

        await callbackForBroadcasting?(
            "revoke action=\(actionID.uuidString.lowercased()) from=\(fromNodeID.uuidString.lowercased())"
        )
    }

    /// Takes one context out of every grant a host made to a node. An all-contexts grant becomes a list of the others.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func excludeContext(
        _ database: any Database,
        _ contextID: UUID,
        fromGrantsTo nodeID: UUID,
        hostNodeID: UUID
    ) async throws -> Int {
        let relationIDs = try await KeepTalkingNodeRelation.rows(from: hostNodeID, to: nodeID, on: database)
            .compactMap(\.id)
        guard !relationIDs.isEmpty else { return 0 }
        let others = try await KeepTalkingContext.query(on: database).filter(\.$id != contextID).all()

        return try await withDatabase(database, lane: .background) { database in
            var changed = 0
            for grant in try await KeepTalkingNodeRelationActionRelation.query(on: database)
                .filter(\.$relation.$id ~~ relationIDs)
                .all()
            where grant.applicable(in: KeepTalkingContext(id: contextID)) {
                changed += 1
                if let remaining = grant.approvingContext?.excluding(contextID, from: others) {
                    grant.approvingContext = remaining
                    try await grant.update(on: database)
                } else {
                    try await grant.delete(on: database)
                }
            }
            for grant in try await KeepTalkingNodeRelationAliasRelation.query(on: database)
                .filter(\.$relation.$id ~~ relationIDs)
                .all()
            where grant.applicable(in: KeepTalkingContext(id: contextID)) {
                changed += 1
                if let remaining = grant.approvingContext?.excluding(contextID, from: others) {
                    grant.approvingContext = remaining
                    try await grant.update(on: database)
                } else {
                    try await grant.delete(on: database)
                }
            }
            try await KeepTalkingNodesActuator.reconcilePeerIntents(
                from: hostNodeID,
                to: nodeID,
                in: KeepTalkingContext(id: contextID)
            )(database)
            return changed
        }
    }

    static func revokeCommits(
        toNodeID: UUID,
        contexts: [KeepTalkingContext]?,
        lane: KeepTalkingGrantLane
    ) -> [KeepTalkingGrantCommit] {
        guard let contexts, !contexts.isEmpty else {
            return [
                .init(contextID: nil, toNodeID: toNodeID, change: .actionRevoked, lane: lane)
            ]
        }
        return contexts.map {
            .init(contextID: $0.id, toNodeID: toNodeID, change: .actionRevoked, lane: lane)
        }
    }

    static func contexts(
        of approvingContext: KeepTalkingNodeRelationApprovingContext?
    ) -> [KeepTalkingContext]? {
        switch approvingContext {
            case .contexts(let contexts):
                return contexts
            case .all, nil:
                return nil
        }
    }

    @KeepTalkingOperation
    private static func reconcilePeerIntents(
        _ database: any Database,
        forRelation relationID: UUID,
        in contexts: [KeepTalkingContext]?
    ) async throws {
        try await withDatabase(database, lane: .background) { database in
            guard let relation = try await KeepTalkingNodeRelation.find(relationID, on: database) else {
                return
            }

            let targets: [KeepTalkingContext?] = contexts ?? [nil]
            for context in targets {
                try await KeepTalkingNodesActuator.reconcilePeerIntents(
                    from: relation.$from.id,
                    to: relation.$to.id,
                    in: context
                )(database)
            }
        }
    }
}
