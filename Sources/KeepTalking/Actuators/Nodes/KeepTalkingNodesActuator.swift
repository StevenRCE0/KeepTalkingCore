import Crypto
import FluentKit
import Foundation

public enum KeepTalkingActionPermissionScope: Sendable {
    case all
    case context(KeepTalkingContext)
}

public enum KeepTalkingNodeTrustScope: Sendable {
    case allContexts
    case context(KeepTalkingContext)
}

public struct KeepTalkingActionGrantSummary: Sendable {
    public let toNodeID: UUID
    public let approvingContext: KeepTalkingNodeRelationActionRelation.ApprovingContext?
    public let permission: KeepTalkingActionScope?
}

public struct KeepTalkingActionSummary: Sendable {
    public let actionID: UUID
    public let ownerNodeID: UUID?
    public let isMCP: Bool
    public let isSkill: Bool
    public let isPrimitive: Bool
    public let isFilesystem: Bool
    public let name: String
    public let description: String
    public let hostedLocally: Bool
    public let remoteAuthorisable: Bool
    public let grants: [KeepTalkingActionGrantSummary]
}

/// Live node identity, trust propagation, node status exchange, group secrets, and presence domain.
public enum KeepTalkingNodesActuator {
    /// Publishes the current node identifier to the configured KV service.
    @KeepTalkingOperation(.public)
    private static func registerCurrentNodeID(_ kt: KeepTalkingClientContext) async throws {
        guard let kvService = kt.kvService else {
            throw KeepTalkingClientError.kvServiceNotConfigured
        }
        try await kvService.storeNodeID(kt.config.node)
    }

    /// Loads known node identifiers from the configured KV service.
    @KeepTalkingOperation(.public)
    private static func fetchNodeIDs(
        _ kt: KeepTalkingClientContext,
        for userID: String? = nil
    ) async throws -> [UUID] {
        guard let kvService = kt.kvService else {
            throw KeepTalkingClientError.kvServiceNotConfigured
        }

        return try await kvService.loadNodeIDs()
    }

    /// Replace the current node-trust scope for an existing relation.
    @KeepTalkingOperation(.public)
    private static func updateTrustedContexts(
        _ kt: KeepTalkingClientContext,
        node targetNodeID: UUID,
        allContexts: Bool,
        contextIDs: Set<UUID>
    ) async throws {
        try await KeepTalkingNodesActuator.updateTrustedContexts(
            node: targetNodeID,
            allContexts: allContexts,
            contextIDs: contextIDs,
            localNodeID: kt.config.node
        )(kt.database)
        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            contextID: nil,
            reason: "update_trust_scope target=\(targetNodeID.uuidString.lowercased())"
        )(kt)
    }

    /// Marks a remote node as trusted or owned and returns the local public key for that relation.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func trust(
        _ kt: KeepTalkingClientContext,
        node targetNodeID: UUID,
        scope: KeepTalkingNodeTrustScope = .allContexts,
        own: Bool = false
    ) async throws -> String {
        let localNode = try await getCurrentNodeInstance()(kt)
        let publicKey = try await KeepTalkingNodesActuator.trust(
            node: targetNodeID,
            scope: scope,
            own: own,
            localNode: localNode,
            keychain: kt.keychain
        )(kt.database)
        let contextID: UUID? = {
            switch scope {
                case .allContexts: return nil
                case .context(let ctx): return ctx.id
            }
        }()
        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            contextID: contextID,
            reason: "trust_node target=\(targetNodeID.uuidString.lowercased())"
        )(kt)

        return publicKey
    }

    @KeepTalkingOperation(.public)
    private static func adoptPeerKey(
        _ kt: KeepTalkingClientContext,
        node sourceNodeID: UUID,
        publicKey: String,
        overwrite: Bool = false
    ) async throws {
        try await KeepTalkingNodesActuator.adoptPeerKey(
            node: sourceNodeID,
            publicKey: publicKey,
            localNodeID: kt.config.node,
            overwrite: overwrite
        )(kt.database)
    }

    // MARK: - Group Chat Secrets

    /// Returns the symmetric key for a context, creating one if needed.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func ensureGroupChatSecret(
        _ kt: KeepTalkingClientContext,
        for contextID: UUID
    ) async throws -> Data {
        if let existing = try await kt.keychain.get(.groupSecret(contextID: contextID)) {
            return existing
        }

        _ = try await KeepTalkingContextActuator.requireContext(contextID)(kt.database)
        let key = SymmetricKey(size: .bits256)
        let secret = key.withUnsafeBytes { Data($0) }
        try await kt.keychain.set(.groupSecret(contextID: contextID), value: secret)

        return secret
    }

    /// Replaces the stored symmetric key for a conversation context.
    @KeepTalkingOperation(.public)
    private static func setGroupChatSecret(
        _ kt: KeepTalkingClientContext,
        _ secret: Data,
        for contextID: UUID
    ) async throws {
        guard !secret.isEmpty else {
            throw KeepTalkingKVServiceError.invalidStoredValue
        }

        let previous = try await kt.keychain.get(.groupSecret(contextID: contextID))
        _ = try await KeepTalkingContextActuator.requireContext(contextID)(kt.database)
        try await kt.keychain.set(.groupSecret(contextID: contextID), value: secret)
        if contextID == kt.config.contextID, previous != secret {
            try await kt.connection.reattachIfConnected()
        }
    }

    @KeepTalkingOperation
    private static func loadGroupChatSecret(
        _ kt: KeepTalkingClientContext,
        for contextID: UUID
    ) async throws -> Data? {
        try await kt.keychain.get(.groupSecret(contextID: contextID))
    }

    // MARK: - Node Status & Discovery

    @KeepTalkingOperation
    private static func currentNodeStatus(
        _ kt: KeepTalkingClientContext,
        context: KeepTalkingContext? = nil,
        recipientNodeID: UUID? = nil
    ) async throws -> KeepTalkingNodeStatus {
        let database = kt.localStore.database
        let node = try await requireNode(kt.config.node)(kt)
        let currentContext = try await KeepTalkingContextActuator.requireContext(
            kt.config.contextID
        )(kt.database)

        let localActions = try await KeepTalkingAction.query(on: database)
            .filter(\.$node.$id, .equal, kt.config.node)
            .all()
        let sortedLocalActions = KeepTalkingActionsActuator.deduplicatedAndSortedActions(localActions)
        let actionAppearances = try await ownActionAppearances(kt)

        let relations =
            (try await KeepTalkingNodeRelation.query(on: database)
            .filter(\.$from.$id, .equal, kt.config.node)
            .all())
            .filter { $0.relationship.allows(context: context) }

        var relationStatuses: [KeepTalkingNodeRelationStatus] = []
        relationStatuses.reserveCapacity(relations.count)

        for relation in relations {
            let relatedNodeID = relation.$to.id
            if relatedNodeID == kt.config.node {
                continue
            }
            if let recipientNodeID, relatedNodeID != recipientNodeID {
                continue
            }
            if case .pending = relation.relationship {
                continue
            }

            let relationActions = KeepTalkingActionsActuator.deduplicatedAndSortedActions(
                try await KeepTalkingActionsActuator.grantedActions(
                    sortedLocalActions,
                    for: KeepTalkingNode(id: relatedNodeID),
                    context: currentContext
                )(kt)
            )

            let recipientNode = KeepTalkingNode(id: relatedNodeID)
            var outgoingActions: [KeepTalkingAdvertisedAction] = []
            outgoingActions.reserveCapacity(relationActions.count)
            for action in relationActions {
                if let advertised = await advertisedAction(
                    kt,
                    from: action,
                    appearance: action.id.flatMap { actionAppearances[$0] },
                    recipient: recipientNode,
                    context: currentContext
                ) {
                    outgoingActions.append(advertised)
                }
            }

            var wakeHandlesByActionID: [UUID: [KeepTalkingPushWakeHandle]] = [:]
            if let relationID = relation.id {
                let relationActionLinks =
                    try await KeepTalkingNodeRelationActionRelation
                    .query(on: database)
                    .filter(\.$relation.$id, .equal, relationID)
                    .all()
                for link in relationActionLinks where link.applicable(in: currentContext) {
                    if let wakeHandles = link.wakeHandles, !wakeHandles.isEmpty {
                        wakeHandlesByActionID[link.$action.id] = wakeHandles
                    }
                }
            }
            let actionWakeRoutes: [KeepTalkingActionWakeRoute] =
                outgoingActions.compactMap { action in
                    guard let wakeHandles = wakeHandlesByActionID[action.actionID] else {
                        return nil
                    }

                    return KeepTalkingActionWakeRoute(
                        actionID: action.actionID,
                        wakeHandles: wakeHandles
                    )
                }

            relationStatuses.append(
                KeepTalkingNodeRelationStatus(
                    toNodeID: relatedNodeID,
                    relationship: relation.relationship,
                    actions: outgoingActions,
                    actionWakeRoutes: actionWakeRoutes
                )
            )
        }

        let revision = KeepTalkingNodeStatus.nextRevision()
        var alias: KeepTalkingSharedAlias?
        if let recipientNodeID, relations.contains(where: { $0.$to.id == recipientNodeID }) {
            alias = try await KeepTalkingNodesActuator.outgoingGlobalAlias(
                in: try currentContext.requireID(),
                localNodeID: kt.config.node,
                revision: revision
            )(kt.database)
        }

        return KeepTalkingNodeStatus(
            node: node,
            contextID: try currentContext.requireID(),
            nodeRelations: relationStatuses.sorted {
                $0.toNodeID.uuidString < $1.toNodeID.uuidString
            },
            revision: revision,
            alias: alias
        )
    }

    /// Broadcasts the current node record to connected peers.
    @KeepTalkingOperation(.public)
    private static func announceCurrentNode(_ kt: KeepTalkingClientContext) async throws {
        let node = try await getCurrentNodeInstance()(kt)
        try await node.save(on: kt.localStore.database)
        // Wake handles go only to trusted nodes, in the sealed status.
        node.contextWakeHandles = nil
        try KeepTalkingTransferActuator.sendEnvelope(node)(kt)
    }

    /// Broadcasts a redacted node-status snapshot to the selected peers.
    @KeepTalkingOperation(.public)
    private static func broadcastCurrentNodeStatus(
        _ kt: KeepTalkingClientContext,
        in context: KeepTalkingContext,
        to nodes: [KeepTalkingNode]? = nil
    ) async throws {
        kt.runtime.direct?.localStateChanged()
        let statusesByRecipient = try await qualifiedNodeStatuses(
            kt,
            in: context,
            from: nodes
        )

        let sortedRecipientNodeIDs = statusesByRecipient.keys.sorted {
            $0.uuidString < $1.uuidString
        }
        for recipientNodeID in sortedRecipientNodeIDs {
            guard let status = statusesByRecipient[recipientNodeID] else {
                continue
            }
            do {
                if kt.onLog != nil, let encoded = try? JSONEncoder().encode(status) {
                    kt.client.debug(
                        "[broadcastCurrentNodeStatus] recipient=\(recipientNodeID.uuidString.lowercased()) "
                            + String(decoding: encoded, as: UTF8.self)
                    )
                }
                let encryptedEnvelope = try await encryptNodeStatusEnvelope(
                    status,
                    recipientNodeID: recipientNodeID
                )(kt)
                try KeepTalkingTransferActuator.sendEnvelope(
                    KeepTalkingEncryptedNodeStatusEnvelope(encryptedEnvelope)
                )(kt)
            } catch {
                kt.client.debug(
                    "encrypted node status send failed node=\(recipientNodeID.uuidString.lowercased()) error=\(error.localizedDescription)"
                )
            }
        }
    }

    @KeepTalkingOperation
    private static func handlePeerConnect(
        _ kt: KeepTalkingClientContext,
        nodeID: UUID,
        generation: UInt64
    ) async {
        // Centralized: the node-online task set lives in Maintenance.
        await dispatchMaintenance(
            .nodeOnline(node: nodeID),
            generation: generation
        )(kt)
    }

    /// `sealed`: it came encrypted to us, so its sender is who it says —
    /// only then is the global alias it carries kept.
    @KeepTalkingOperation
    private static func mergeDiscoveredNodeStatus(
        _ kt: KeepTalkingClientContext,
        _ status: KeepTalkingNodeStatus,
        sealed: Bool = false
    ) async throws {
        if let sender = status.node.id,
            try await isOwnedDevice(sender, localNodeID: kt.config.node, on: kt.localStore.database)
        {
            return
        }
        guard kt.nodeStatusWatermarks.admit(status) else {
            kt.client.debug(
                "dropped stale node status node=\(status.node.id?.uuidString.lowercased() ?? "unknown")"
            )

            return
        }
        try await mergeDiscoveredNode(status.node, sealed: sealed)(kt)

        let advertisedActions = KeepTalkingActionsActuator.deduplicatedAndSortedActions(
            status.nodeRelations.flatMap(\.actions)
        )

        try await KeepTalkingActionsActuator.mergeNodeActions(advertisedActions)(kt)
        try await mergeIncomingActionAuthorisations(
            kt,
            from: status,
            sealed: sealed
        )
        if sealed, let alias = status.alias, let sender = status.node.id {
            try await receiveGlobalAlias(alias, from: sender)(kt)
        }
        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            contextID: status.contextID,
            reason:
                "merge_discovered_node_status node=\(status.node.id?.uuidString.lowercased() ?? "unknown")"
        )(kt)
    }

    /// Wake routes are taken only from a `sealed` status: each handle is a
    /// capability to push to the sender's device. An unsealed one keeps the
    /// routes the links had.
    private static func mergeIncomingActionAuthorisations(
        _ kt: KeepTalkingClientContext,
        from status: KeepTalkingNodeStatus,
        sealed: Bool
    ) async throws {
        let database = kt.localStore.database
        guard let remoteNodeID = status.node.id, remoteNodeID != kt.config.node else {
            return
        }

        let statusContext = try await KeepTalkingContextActuator.requireContext(
            status.contextID
        )(database)
        let grantsForLocal = status.nodeRelations.filter {
            $0.toNodeID == kt.config.node && $0.relationship.isTrustedOrOwner
        }
        var desiredActions: [UUID: KeepTalkingAdvertisedAction] = [:]
        var wakeRoutes: [UUID: [KeepTalkingPushWakeHandle]] = [:]
        for relationStatus in grantsForLocal {
            for action in relationStatus.actions {
                desiredActions[action.actionID] = action
            }
            for route in relationStatus.actionWakeRoutes {
                wakeRoutes[route.actionID] = route.wakeHandles
            }
        }

        var incomingRelations = try await KeepTalkingNodeRelation.rows(
            from: remoteNodeID,
            to: kt.config.node,
            on: database
        )

        let incomingRelation: KeepTalkingNodeRelation
        if let existingIncomingRelation = incomingRelations.first(where: {
            $0.relationship.isTrustedOrOwner || $0.relationship == .pending
        }) {
            incomingRelation = existingIncomingRelation
        } else if !desiredActions.isEmpty {
            try await KeepTalkingNode.findOrCreate(remoteNodeID, on: database)
            _ = try await getCurrentNodeInstance()(kt)
            let createdRelation = try await KeepTalkingNodeRelation.firstOrCreate(
                from: remoteNodeID,
                to: kt.config.node,
                initial: .pending,
                accepting: { $0.isTrustedOrOwner || $0 == .pending },
                on: database
            )
            incomingRelation = createdRelation
            incomingRelations.append(createdRelation)
        } else {
            return
        }
        guard incomingRelation.id != nil else {
            return
        }

        if !grantsForLocal.isEmpty {
            switch incomingRelation.relationship {
                case .pending:
                    incomingRelation.relationship = .trusted([statusContext])
                    try await incomingRelation.save(on: database)
                case .trusted(let existingContexts):
                    if !existingContexts.contains(statusContext) {
                        incomingRelation.relationship = .trusted(
                            existingContexts + [statusContext]
                        )
                        try await incomingRelation.save(on: database)
                    }
                case .owner, .trustedInAllContext:
                    break
            }
        }

        let relationIDs = incomingRelations.compactMap(\.id)
        let desiredActionSnapshot = desiredActions
        let wakeRouteSnapshot = wakeRoutes
        try await database.transaction { database in
            let existingLinks =
                try await KeepTalkingNodeRelationActionRelation
                .query(on: database)
                .filter(\.$relation.$id ~~ relationIDs)
                .all()
            let keptWakeRoutes = Dictionary(
                existingLinks.compactMap { link in link.wakeHandles.map { (link.$action.id, $0) } },
                uniquingKeysWith: { first, _ in first }
            )
            for link in existingLinks {
                switch link.approvingContext {
                    case .contexts(let contexts):
                        let remaining = contexts.filter { $0 != statusContext }
                        if remaining.isEmpty {
                            try await link.delete(on: database)
                        } else if remaining.count != contexts.count {
                            link.approvingContext = .contexts(remaining)
                            try await link.update(on: database)
                        }
                    case .all:
                        try await link.delete(on: database)
                    case nil:
                        try await link.delete(on: database)
                }
            }

            for actionID in desiredActionSnapshot.keys.sorted(by: {
                $0.uuidString < $1.uuidString
            }) {
                guard
                    let advertised = desiredActionSnapshot[actionID],
                    let action = try? await KeepTalkingAction.find(
                        actionID,
                        on: database
                    )
                else { continue }
                let link = try KeepTalkingNodeRelationActionRelation(
                    relation: incomingRelation,
                    action: action,
                    approvingContext: .contexts([statusContext]),
                    permission: advertised.grantScope
                )
                link.wakeHandles = sealed ? wakeRouteSnapshot[actionID] : keptWakeRoutes[actionID]
                try await link.create(on: database)
            }
        }
    }
}
