import FluentKit
import Foundation

extension KeepTalkingActionsActuator {
    @KeepTalkingOperation(.public)
    private static func listAvailableActions(_ kt: KeepTalkingClientContext) async throws -> [KeepTalkingActionSummary]
    {
        let db = kt.localStore.database
        let actions = try await KeepTalkingAction.query(on: db).all()
        var summaries: [KeepTalkingActionSummary] = []

        for action in actions {
            guard let actionID = action.id else { continue }

            let grants =
                try await KeepTalkingNodeRelationActionRelation.query(on: db)
                .filter(\.$action.$id, .equal, actionID)
                .with(\.$relation)
                .all()
                .compactMap { link -> KeepTalkingActionGrantSummary? in
                    let relation = link.relation
                    guard relation.$from.id == kt.config.node else { return nil }

                    return KeepTalkingActionGrantSummary(
                        toNodeID: relation.$to.id,
                        approvingContext: link.approvingContext,
                        permission: link.permission
                    )
                }

            let isMCP: Bool
            let isSkill: Bool
            let isPrimitive: Bool
            let isFilesystem: Bool
            let name: String
            let description: String
            switch action.payload {
                case .mcpBundle(let bundle):
                    isMCP = true
                    isSkill = false
                    isPrimitive = false
                    isFilesystem = false
                    name = bundle.name
                    description = action.descriptor?.action?.description ?? bundle.indexDescription
                case .skill(let bundle):
                    isMCP = false
                    isSkill = true
                    isPrimitive = false
                    isFilesystem = false
                    name = bundle.name
                    description = action.descriptor?.action?.description ?? bundle.indexDescription
                case .primitive(let bundle):
                    isMCP = false
                    isSkill = false
                    isPrimitive = true
                    isFilesystem = false
                    name = bundle.name
                    description = action.descriptor?.action?.description ?? bundle.indexDescription
                case .filesystem(let bundle):
                    isMCP = false
                    isSkill = false
                    isPrimitive = false
                    isFilesystem = true
                    name = bundle.name
                    description = action.descriptor?.action?.description ?? bundle.indexDescription
                case .plugin(let bundle):
                    isMCP = false
                    isSkill = false
                    isPrimitive = false
                    isFilesystem = false
                    name = bundle.name
                    description = action.descriptor?.action?.description ?? bundle.indexDescription
                case .acp(let bundle):
                    isMCP = false
                    isSkill = false
                    isPrimitive = false
                    isFilesystem = false
                    name = bundle.name
                    description = action.descriptor?.action?.description ?? bundle.indexDescription
                case .semanticRetrieval(let bundle):
                    isMCP = false
                    isSkill = false
                    isPrimitive = false
                    isFilesystem = false
                    name = bundle.name
                    description = action.descriptor?.action?.description ?? bundle.indexDescription
                case .actionCreation(let bundle):
                    isMCP = false
                    isSkill = false
                    isPrimitive = false
                    isFilesystem = false
                    name = bundle.name
                    description = action.descriptor?.action?.description ?? bundle.indexDescription
            }

            summaries.append(
                KeepTalkingActionSummary(
                    actionID: actionID,
                    ownerNodeID: action.$node.id,
                    isMCP: isMCP,
                    isSkill: isSkill,
                    isPrimitive: isPrimitive,
                    isFilesystem: isFilesystem,
                    name: name,
                    description: description,
                    hostedLocally: action.$node.id == kt.config.node,
                    remoteAuthorisable: action.remoteAuthorisable ?? false,
                    grants: grants
                )
            )
        }

        return summaries.sorted { lhs, rhs in
            if lhs.hostedLocally != rhs.hostedLocally {
                return lhs.hostedLocally && !rhs.hostedLocally
            }
            if lhs.name != rhs.name {
                return lhs.name < rhs.name
            }

            return lhs.actionID.uuidString < rhs.actionID.uuidString
        }
    }

    @KeepTalkingOperation(.public)
    private static func grantActionPermission(
        _ kt: KeepTalkingClientContext,
        actionID: UUID,
        toNodeID: UUID,
        scope: KeepTalkingActionPermissionScope,
        grantScope: KeepTalkingActionScope? = nil,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly,
        lane: KeepTalkingGrantLane = .other
    ) async throws {
        let selfNode = try await KeepTalkingNodesActuator.requireNode(kt.config.node)(kt)

        try await KeepTalkingActionsActuator.grantActionPermission(
            actionID: actionID,
            toNodeID: toNodeID,
            scope: scope,
            grantScope: grantScope,
            eligibility: eligibility,
            node: selfNode,
            callbackForBroadcasting: { reason in
                await KeepTalkingNodesActuator.broadcastLocalNodeState(reason: reason)(kt)
            }
        )(kt.database)
        let contextID = scope.scopedContextID
        await emitGrantCommits(
            [
                .init(
                    contextID: contextID,
                    toNodeID: toNodeID,
                    change: .actionGranted(scope: grantScope),
                    lane: lane
                )
            ]
        )(kt)
        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            contextID: contextID,
            reason:
                "grant_action_permission action=\(actionID.uuidString.lowercased()) to=\(toNodeID.uuidString.lowercased())"
        )(kt)
    }

    @KeepTalkingOperation(.public)
    private static func copyGrantsToOwnedNode(
        _ kt: KeepTalkingClientContext,
        targetNodeID: UUID,
        contextID: UUID,
        lane: KeepTalkingGrantLane = .other
    ) async throws -> Int {
        let selfNodeID = kt.config.node
        let context = KeepTalkingContext(id: contextID)
        let database = kt.localStore.database

        guard
            let ownerRelation = try await KeepTalkingNodeRelation.strongest(
                from: selfNodeID,
                to: targetNodeID,
                on: database
            ),
            ownerRelation.relationship == .owner
        else {
            throw KeepTalkingClientError.relationNotTrustedOrOwned(targetNodeID)
        }

        var managedNodeIDs = [selfNodeID]
        let ownedRelations =
            try await KeepTalkingNodeRelation.query(on: database)
            .filter(\.$from.$id == selfNodeID)
            .all()
            .filter { $0.relationship == .owner }
        managedNodeIDs.append(contentsOf: ownedRelations.compactMap { $0.$to.id })

        let inboundRelations =
            try await KeepTalkingNodeRelation.query(on: database)
            .filter(\.$from.$id ~~ managedNodeIDs)
            .filter(\.$to.$id == selfNodeID)
            .all()
            .filter { $0.relationship.isTrustedOrOwner }

        let relationIDs = inboundRelations.compactMap(\.id)
        guard !relationIDs.isEmpty else { return 0 }

        let grantRows =
            try await KeepTalkingNodeRelationActionRelation.query(on: database)
            .filter(\.$relation.$id ~~ relationIDs)
            .with(\.$action)
            .all()
            .filter { $0.applicable(in: context) }
        guard !grantRows.isEmpty else { return 0 }

        var grantCount = 0
        var commits: [KeepTalkingGrantCommit] = []

        for grant in grantRows {
            let actionID = grant.$action.id
            guard grant.action.$node.id == selfNodeID else { continue }

            let existing = try await KeepTalkingActionsActuator.allowedActionScope(
                node: KeepTalkingNode(id: targetNodeID),
                action: grant.action,
                context: context
            )(kt.database)
            if existing != nil { continue }

            let scope: KeepTalkingActionPermissionScope =
                if case .all = grant.approvingContext { .all } else { .context(context) }

            let selfNode = try await KeepTalkingNodesActuator.requireNode(selfNodeID)(kt)
            try await KeepTalkingActionsActuator.grantActionPermission(
                actionID: actionID,
                toNodeID: targetNodeID,
                scope: scope,
                grantScope: grant.permission,
                node: selfNode,
                callbackForBroadcasting: { reason in
                    await KeepTalkingNodesActuator.broadcastLocalNodeState(reason: reason)(kt)
                }
            )(kt.database)
            commits.append(
                .init(
                    contextID: scope.scopedContextID,
                    toNodeID: targetNodeID,
                    change: .actionGranted(scope: grant.permission),
                    lane: lane
                )
            )
            grantCount += 1
        }

        if !commits.isEmpty {
            await emitGrantCommits(commits)(kt)
            await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
                contextID: contextID,
                reason:
                    "copy_grants_to_owned_node target=\(targetNodeID.uuidString.lowercased()) count=\(grantCount)"
            )(kt)
        }

        return grantCount
    }

    @KeepTalkingOperation(.public)
    private static func grantActionPermission(
        _ kt: KeepTalkingClientContext,
        transaction: KeepTalkingGrantTransaction,
        lane: KeepTalkingGrantLane = .other
    ) async throws {
        let selfNode = try await KeepTalkingNodesActuator.requireNode(kt.config.node)(kt)

        try await KeepTalkingActionsActuator.grantActionPermission(
            transaction: transaction,
            node: selfNode,
            callbackForBroadcasting: { reason in
                await KeepTalkingNodesActuator.broadcastLocalNodeState(reason: reason)(kt)
            }
        )(kt.database)
        await emitGrantCommits(
            transaction.entries.map { entry in
                let change: KeepTalkingGrantCommit.Change
                switch entry.change {
                    case .grant(let scope): change = .actionGranted(scope: scope)
                    case .revoke: change = .actionRevoked
                }

                return KeepTalkingGrantCommit(
                    contextID: entry.key.contextID,
                    toNodeID: entry.key.nodeID,
                    change: change,
                    lane: lane
                )
            }
        )(kt)
        for contextID in Set(transaction.entries.map(\.key.contextID)) {
            await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
                contextID: contextID,
                reason: "grant_transaction"
            )(kt)
        }
    }

    @KeepTalkingOperation(.public)
    private static func stageActionPermission(
        _ kt: KeepTalkingClientContext,
        contextID: UUID,
        actionID: UUID,
        toNodeID: UUID,
        grantScope: KeepTalkingActionScope? = nil,
        lane: KeepTalkingGrantLane = .other
    ) async throws {
        let selfNode = try await KeepTalkingNodesActuator.requireNode(kt.config.node)(kt)

        try await KeepTalkingActionsActuator.stageActionPermission(
            contextID: contextID,
            actionID: actionID,
            toNodeID: toNodeID,
            grantScope: grantScope,
            node: selfNode,
            callbackForBroadcasting: { reason in
                await KeepTalkingNodesActuator.broadcastLocalNodeState(reason: reason)(kt)
            }
        )(kt.database)
        await emitGrantCommits(
            [
                .init(
                    contextID: contextID,
                    toNodeID: toNodeID,
                    change: .actionGranted(scope: grantScope),
                    lane: lane
                )
            ]
        )(kt)
        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            contextID: contextID,
            reason:
                "stage_action_permission action=\(actionID.uuidString.lowercased()) to=\(toNodeID.uuidString.lowercased())"
        )(kt)
    }

    @KeepTalkingOperation
    private static func emitGrantCommits(
        _ kt: KeepTalkingClientContext,
        _ commits: [KeepTalkingGrantCommit]
    ) async {
        guard !commits.isEmpty else { return }
        kt.signals.grantCommits.send(commits)
    }

    @KeepTalkingOperation(.public)
    private static func updateGrantPermission(
        _ kt: KeepTalkingClientContext,
        grantID: UUID,
        grantScope: KeepTalkingActionScope?
    ) async throws {
        guard
            let grant = try await KeepTalkingNodeRelationActionRelation.find(
                grantID,
                on: kt.localStore.database
            )
        else {
            throw KeepTalkingClientError.missingAction
        }
        grant.permission = grantScope
        try await grant.update(on: kt.localStore.database)
        await KeepTalkingNodesActuator.broadcastLocalNodeState(
            reason: "update_grant_permission grant=\(grantID.uuidString.lowercased())"
        )(kt)

        switch grant.approvingContext {
            case .all:
                await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
                    reason: "update_grant_permission_all"
                )(kt)
            case .contexts(let contexts):
                for contextID in contexts.compactMap(\.id) {
                    await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
                        contextID: contextID,
                        reason: "update_grant_permission_context"
                    )(kt)
                }
            case nil:
                break
        }
    }

    @KeepTalkingOperation(.public)
    private static func listMCPToolNames(
        _ kt: KeepTalkingClientContext,
        actionID: UUID
    ) async throws -> [String] {
        guard
            let action = try await KeepTalkingAction.find(
                actionID,
                on: kt.localStore.database
            )
        else {
            throw KeepTalkingClientError.missingAction
        }
        let names = try await kt.mcpManager.listActionToolNames(action: action)
        await cacheMCPTools(actionID: actionID, toolNames: names)(kt)

        return names
    }

    @KeepTalkingOperation(.public)
    private static func cacheMCPTools(
        _ kt: KeepTalkingClientContext,
        actionID: UUID,
        toolNames: [String]
    ) async {
        guard
            let action = try? await KeepTalkingAction.find(
                actionID,
                on: kt.localStore.database
            ),
            case .mcpBundle(var bundle) = action.payload
        else {
            return
        }
        bundle.cachedTools = toolNames
        action.payload = .mcpBundle(bundle)
        try? await action.save(on: kt.localStore.database)
    }

    @KeepTalkingOperation(.public)
    private static func revokeActionPermission(
        _ kt: KeepTalkingClientContext,
        actionID: UUID,
        fromNodeID: UUID,
        context: KeepTalkingContext? = nil,
        eligibility: KeepTalkingRelationEligibility = .trustedOnly,
        lane: KeepTalkingGrantLane = .other
    ) async throws {
        let selfNode = try await KeepTalkingNodesActuator.requireNode(kt.config.node)(kt)

        try await KeepTalkingActionsActuator.revokeActionPermission(
            actionID: actionID,
            fromNodeID: fromNodeID,
            context: context,
            eligibility: eligibility,
            node: selfNode,
            callbackForBroadcasting: { reason in
                await KeepTalkingNodesActuator.broadcastLocalNodeState(reason: reason)(kt)
            }
        )(kt.database)
        await emitGrantCommits(
            [
                .init(
                    contextID: context?.id,
                    toNodeID: fromNodeID,
                    change: .actionRevoked,
                    lane: lane
                )
            ]
        )(kt)
    }

    @KeepTalkingOperation(.public)
    private static func revokeActionPermissionGrant(
        _ kt: KeepTalkingClientContext,
        grantID: UUID,
        lane: KeepTalkingGrantLane = .other
    ) async throws {
        let db = kt.localStore.database
        guard let row = try await KeepTalkingNodeRelationActionRelation.find(grantID, on: db)
        else { return }
        let actionID = row.$action.id
        let revokedContexts = KeepTalkingActionsActuator.contexts(of: row.approvingContext)
        let relationID = row.$relation.id
        let grantee = try await row.$relation.get(on: db).$to.id
        try await row.delete(on: db)
        try await KeepTalkingActionsActuator.reconcilePeerIntents(
            forRelation: relationID,
            in: revokedContexts
        )(db)
        await emitGrantCommits(
            KeepTalkingActionsActuator.revokeCommits(
                toNodeID: grantee,
                contexts: revokedContexts,
                lane: lane
            )
        )(kt)
        await KeepTalkingNodesActuator.broadcastLocalNodeState(
            reason:
                "revoke-grant grant=\(grantID.uuidString.lowercased()) action=\(actionID.uuidString.lowercased())"
        )(kt)
    }

    @KeepTalkingOperation(.public)
    private static func excludeContext(
        _ kt: KeepTalkingClientContext,
        _ contextID: UUID,
        fromGrantsTo nodeID: UUID,
        lane: KeepTalkingGrantLane = .other
    ) async throws {
        let changed = try await excludeContext(
            contextID,
            fromGrantsTo: nodeID,
            hostNodeID: kt.config.node
        )(kt.database)
        guard changed > 0 else { return }
        await emitGrantCommits(
            [.init(contextID: contextID, toNodeID: nodeID, change: .actionRevoked, lane: lane)]
        )(kt)
        await KeepTalkingNodesActuator.broadcastLocalNodeState(
            reason:
                "exclude-context node=\(nodeID.uuidString.lowercased()) context=\(contextID.uuidString.lowercased())"
        )(kt)
    }

    @KeepTalkingOperation(.public)
    private static func revokeContextFromGrant(
        _ kt: KeepTalkingClientContext,
        grantID: UUID,
        contextID: UUID,
        lane: KeepTalkingGrantLane = .other
    ) async throws {
        let db = kt.localStore.database
        guard let row = try await KeepTalkingNodeRelationActionRelation.find(grantID, on: db)
        else { return }
        let grantee = try await row.$relation.get(on: db).$to.id

        guard case .contexts(let contexts) = row.approvingContext else {
            let relationID = row.$relation.id
            try await row.delete(on: db)
            try await KeepTalkingActionsActuator.reconcilePeerIntents(
                forRelation: relationID,
                in: nil
            )(db)
            await emitGrantCommits(
                KeepTalkingActionsActuator.revokeCommits(
                    toNodeID: grantee,
                    contexts: nil,
                    lane: lane
                )
            )(kt)
            await KeepTalkingNodesActuator.broadcastLocalNodeState(
                reason:
                    "revoke-grant grant=\(grantID.uuidString.lowercased()) context=\(contextID.uuidString.lowercased())"
            )(kt)

            return
        }

        let remaining = contexts.filter { $0.id != contextID }
        if remaining.isEmpty {
            try await row.delete(on: db)
        } else {
            row.approvingContext = .contexts(remaining)
            try await row.save(on: db)
        }
        try await KeepTalkingActionsActuator.reconcilePeerIntents(
            forRelation: row.$relation.id,
            in: [KeepTalkingContext(id: contextID)]
        )(db)
        await emitGrantCommits(
            [
                .init(
                    contextID: contextID,
                    toNodeID: grantee,
                    change: .actionRevoked,
                    lane: lane
                )
            ]
        )(kt)
        await KeepTalkingNodesActuator.broadcastLocalNodeState(
            reason:
                "revoke-context grant=\(grantID.uuidString.lowercased()) context=\(contextID.uuidString.lowercased())"
        )(kt)
    }
}
