import FluentKit
import Foundation

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation
    private static func ownedDeviceState(
        _ kt: any KeepTalkingActionContext,
        for recipientNodeID: UUID
    ) async throws -> KeepTalkingOwnedDeviceState {
        let database = kt.database
        let selfNodeID = kt.node
        let node = try await getCurrentNodeInstance()(kt)
        let revision = KeepTalkingNodeStatus.nextRevision()

        let relations = try await KeepTalkingNodeRelation.query(on: database)
            .filter(\.$from.$id == selfNodeID)
            .filter(\.$to.$id != selfNodeID)
            .all()
            .filter { $0.relationship.isTrustedOrOwner }
        var trustedNodes: [KeepTalkingOwnedDeviceState.TrustedNode] = []
        for nodeID in Set(relations.map(\.$to.id)).sorted(by: { $0.uuidString < $1.uuidString }) {
            guard
                let strongest = KeepTalkingNodeRelation.strongestFirst(
                    relations.filter { $0.$to.id == nodeID }
                ).first
            else { continue }
            trustedNodes.append(
                .init(
                    nodeID: nodeID,
                    relationship: strongest.relationship,
                    name: try await KeepTalkingNodesActuator.alias(for: .node(nodeID))(database)
                )
            )
        }

        let hosted = KeepTalkingActionsActuator.deduplicatedAndSortedActions(
            try await KeepTalkingAction.query(on: database).filter(\.$node.$id == selfNodeID).all()
        )
        let grants = try await ownedGrants(
            database,
            relations: relations,
            hosted: hosted,
            recipient: recipientNodeID
        )
        let appearances = try await ownActionAppearances(kt)
        var actions: [KeepTalkingAdvertisedAction] = []
        for action in hosted {
            guard let actionID = action.id else { continue }
            let scopes = grants.filter { $0.actionID == actionID && $0.nodeID == recipientNodeID }
                .map { $0.permission ?? .all }
            let scope = scopes.isEmpty ? nil : KeepTalkingActionScope.union(scopes)
            if let advertised = await advertisedAction(
                kt,
                from: action,
                appearance: appearances[actionID],
                grantScope: scope?.isUnrestricted == true ? nil : scope
            ) {
                actions.append(advertised)
            }
        }

        return KeepTalkingOwnedDeviceState(
            node: node,
            revision: revision,
            actions: actions,
            trustedNodes: trustedNodes,
            grants: grants,
            alias: try await ownedGlobalAlias(localNodeID: selfNodeID, revision: revision)(database)
        )
    }

    private static func ownedGrants(
        _ database: any Database,
        relations: [KeepTalkingNodeRelation],
        hosted: [KeepTalkingAction],
        recipient: UUID
    ) async throws -> [KeepTalkingOwnedDeviceState.Grant] {
        let targets = Dictionary(
            relations.compactMap { relation in relation.id.map { ($0, relation.$to.id) } },
            uniquingKeysWith: { first, _ in first }
        )
        let hostedIDs = Set(hosted.compactMap(\.id))
        guard !targets.isEmpty, !hostedIDs.isEmpty else { return [] }

        var grants: [KeepTalkingOwnedDeviceState.Grant] = []
        let links = try await KeepTalkingNodeRelationActionRelation.query(on: database)
            .filter(\.$relation.$id ~~ Array(targets.keys))
            .filter(\.$action.$id ~~ Array(hostedIDs))
            .all()
        for link in links {
            guard let nodeID = targets[link.$relation.id], let approving = link.approvingContext else { continue }
            grants.append(
                .init(
                    grantID: link.id,
                    actionID: link.$action.id,
                    nodeID: nodeID,
                    approvingContext: approving,
                    permission: link.permission,
                    wakeHandles: nodeID == recipient ? link.wakeHandles : nil
                )
            )
        }

        let tags = try await KeepTalkingMapping.query(on: database)
            .filter(\.$kind, .equal, .tag)
            .filter(\.$deletedAt == nil)
            .all()
            .filter { $0.$action.id.map(hostedIDs.contains) ?? false }
        if !tags.isEmpty {
            let tagGrants = try await KeepTalkingNodeRelationAliasRelation.query(on: database)
                .filter(\.$relation.$id ~~ Array(targets.keys))
                .with(\.$alias)
                .all()
            for grant in tagGrants {
                guard let nodeID = targets[grant.$relation.id], let approving = grant.approvingContext else {
                    continue
                }
                for tag in tags
                where tag.kind == grant.alias.kind && tag.namespace == grant.alias.namespace
                    && tag.normalizedValue == grant.alias.normalizedValue
                {
                    guard let actionID = tag.$action.id else { continue }
                    grants.append(
                        .init(
                            grantID: nil,
                            actionID: actionID,
                            nodeID: nodeID,
                            approvingContext: approving,
                            permission: grant.permission,
                            wakeHandles: nil
                        )
                    )
                }
            }
        }

        return grants.sorted {
            ($0.nodeID.uuidString, $0.actionID.uuidString) < ($1.nodeID.uuidString, $1.actionID.uuidString)
        }
    }

    @KeepTalkingOperation
    private static func mergeOwnedDeviceState(
        _ kt: any KeepTalkingActionContext & KeepTalkingBlobContext,
        _ state: KeepTalkingOwnedDeviceState,
        from senderNodeID: UUID
    ) async throws {
        let database = kt.database
        let selfNodeID = kt.node
        guard state.node.id == senderNodeID, senderNodeID != selfNodeID else { return }

        try await mergeDiscoveredNode(state.node, sealed: true)(kt)

        let mine = state.grants.filter { $0.nodeID == selfNodeID }
        let granted = Set(mine.map(\.actionID))
        try await KeepTalkingActionsActuator.mergeNodeActions(
            state.actions.filter { granted.contains($0.actionID) && $0.ownerNodeID == senderNodeID }
        )(kt)

        let rows = try await KeepTalkingNodeRelation.rows(from: senderNodeID, to: selfNodeID, on: database)
        let reported = state.trustedNodes.first { $0.nodeID == selfNodeID }?.relationship
        var incoming = rows.first
        if let relation = incoming, let reported, reported.isTrustedOrOwner, relation.relationship != reported {
            relation.relationship = reported
            try await relation.save(on: database)
        }
        if incoming == nil, !mine.isEmpty, let reported, reported.isTrustedOrOwner {
            incoming = try await KeepTalkingNodeRelation.firstOrCreate(
                from: senderNodeID,
                to: selfNodeID,
                initial: reported,
                accepting: { $0.isTrustedOrOwner },
                on: database
            )
        }
        if let relation = incoming, relation.relationship.isTrustedOrOwner {
            let relationIDs = Array(Set(rows.compactMap(\.id) + [try relation.requireID()]))
            let hostedBySender = try await KeepTalkingAction.query(on: database)
                .filter(\.$node.$id == senderNodeID)
                .all()
                .compactMap(\.id)
            try await database.transaction { database in
                try await KeepTalkingNodeRelationActionRelation.query(on: database)
                    .filter(\.$relation.$id ~~ relationIDs)
                    .filter(\.$action.$id ~~ hostedBySender)
                    .delete()
                for grant in mine {
                    guard let action = try await KeepTalkingAction.find(grant.actionID, on: database),
                        action.$node.id == senderNodeID
                    else { continue }
                    let link = try KeepTalkingNodeRelationActionRelation(
                        relation: relation,
                        action: action,
                        approvingContext: grant.approvingContext,
                        permission: grant.permission
                    )
                    link.wakeHandles = grant.wakeHandles
                    try await link.create(on: database)
                }
            }
        }

        if let alias = state.alias {
            try await receiveGlobalAlias(alias, from: senderNodeID)(kt)
        }
        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            reason: "owned_device_state node=\(senderNodeID.uuidString.lowercased())"
        )(kt)
    }

    @KeepTalkingOperation
    private static func applyOwnedDeviceCommand(
        _ kt: any KeepTalkingActionContext,
        _ command: KeepTalkingOwnedDeviceCommand
    ) async throws {
        let database = kt.database
        func requireHosted(_ actionID: UUID) async throws {
            guard let action = try await KeepTalkingAction.find(actionID, on: database),
                action.$node.id == kt.node
            else {
                throw KeepTalkingClientError.actionNotHostedLocally(actionID)
            }
        }
        func requireHosted(grant grantID: UUID) async throws {
            guard let row = try await KeepTalkingNodeRelationActionRelation.find(grantID, on: database) else {
                throw KeepTalkingClientError.missingActionGrant(grantID)
            }
            try await requireHosted(row.$action.id)
        }

        switch command {
            case .grant(let actionID, let nodeID, let contextID, let permission):
                try await requireHosted(actionID)
                try await KeepTalkingActionsActuator.grantActionPermission(
                    actionID: actionID,
                    toNodeID: nodeID,
                    scope: contextID.map { .context(KeepTalkingContext(id: $0)) } ?? .all,
                    grantScope: permission
                )(kt)
            case .revoke(let actionID, let nodeID, let contextID):
                try await requireHosted(actionID)
                try await KeepTalkingActionsActuator.revokeActionPermission(
                    actionID: actionID,
                    fromNodeID: nodeID,
                    context: contextID.map { KeepTalkingContext(id: $0) }
                )(kt)
            case .revokeGrant(let grantID, let contextID?):
                try await requireHosted(grant: grantID)
                try await KeepTalkingActionsActuator.revokeContextFromGrant(grantID: grantID, contextID: contextID)(kt)
            case .revokeGrant(let grantID, nil):
                try await requireHosted(grant: grantID)
                try await KeepTalkingActionsActuator.revokeActionPermissionGrant(grantID: grantID)(kt)
            case .setGrantPermission(let grantID, let permission):
                try await requireHosted(grant: grantID)
                try await KeepTalkingActionsActuator.updateGrantPermission(grantID: grantID, grantScope: permission)(kt)
            case .stopExecution(let requestID):
                KeepTalkingActionsActuator.stopActionRun(requestID)(kt)
        }
    }

    static func isOwnedDevice(
        _ nodeID: UUID,
        localNodeID: UUID,
        on database: any Database
    ) async throws -> Bool {
        try await KeepTalkingNodeRelation.rows(from: localNodeID, to: nodeID, on: database)
            .contains { $0.relationship == .owner }
    }
}
