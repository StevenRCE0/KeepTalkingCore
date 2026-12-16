import Crypto
import FluentKit
import Foundation

extension KeepTalkingNodesActuator {
    @KeepTalkingOperation
    private static func encryptNodeStatusEnvelope(
        _ kt: KeepTalkingClientContext,
        _ status: KeepTalkingNodeStatus,
        recipientNodeID: UUID
    ) async throws -> KeepTalkingAsymmetricCipherEnvelope {
        let encoded = try JSONEncoder().encode(status)

        return try await KeepTalkingCryptoActuator.encryptAsymmetricPayload(
            encoded,
            recipientNodeID: recipientNodeID,
            purpose: "node-status"
        )(kt)
    }

    @KeepTalkingOperation
    private static func decryptNodeStatusEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope
    ) async throws -> KeepTalkingNodeStatus {
        let payload = try await KeepTalkingCryptoActuator.decryptAsymmetricPayload(
            envelope,
            expectedSenderNodeID: envelope.senderNodeID,
            purpose: "node-status"
        )(kt)
        let status = try JSONDecoder().decode(
            KeepTalkingNodeStatus.self,
            from: payload
        )
        guard status.node.id == envelope.senderNodeID else {
            throw KeepTalkingClientError.malformedEncryptedNodeStatus
        }

        return status
    }

    static func qualifiedNodeStatuses(
        _ kt: KeepTalkingClientContext,
        in context: KeepTalkingContext,
        from nodes: [KeepTalkingNode]?
    ) async throws -> [UUID: KeepTalkingNodeStatus] {
        let selfNode = try await requireNode(kt.config.node)(kt)

        var outgoingRelations = try await selfNode.$outgoingNodeRelations.get(
            on: kt.localStore.database
        )
        outgoingRelations = outgoingRelations.filter(\.relationship.isTrustedOrOwner)

        let scopedNodeIDs = Set((nodes ?? []).compactMap(\.id))
        if !scopedNodeIDs.isEmpty {
            outgoingRelations = outgoingRelations.filter { outgoingRelation in
                scopedNodeIDs.contains(outgoingRelation.$to.id)
            }
        }

        let ownedNodeIDs = Set(outgoingRelations.filter { $0.relationship == .owner }.map(\.$to.id))
        let recipientNodeIDs = Set(outgoingRelations.map(\.$to.id))
            .subtracting([kt.config.node])
            .subtracting(ownedNodeIDs)
        var statusesByRecipient: [UUID: KeepTalkingNodeStatus] = [:]
        statusesByRecipient.reserveCapacity(recipientNodeIDs.count)

        for recipientNodeID in recipientNodeIDs {
            let status = try await currentNodeStatus(
                context: context,
                recipientNodeID: recipientNodeID
            )(kt)
            statusesByRecipient[recipientNodeID] = status
        }

        return statusesByRecipient
    }

    @KeepTalkingOperation
    private static func getCurrentNodeInstance(_ kt: KeepTalkingClientContext) async throws -> KeepTalkingNode {
        try await KeepTalkingNode.findOrCreate(
            kt.config.node,
            on: kt.localStore.database
        )
    }

    @KeepTalkingOperation
    private static func requireNode(
        _ kt: KeepTalkingClientContext,
        _ nodeID: UUID
    ) async throws -> KeepTalkingNode {
        guard let node = try await KeepTalkingNode.find(nodeID, on: kt.localStore.database) else {
            throw KeepTalkingClientError.missingNode
        }

        return node
    }

    @KeepTalkingOperation
    private static func persistMyNode(
        _ kt: KeepTalkingClientContext,
        _ explicitNode: KeepTalkingNode? = nil
    ) async throws {
        let node: KeepTalkingNode
        if let explicitNode {
            node = explicitNode
        } else {
            node = try await getCurrentNodeInstance()(kt)
        }

        node.lastSeenAt = Date()

        try await node.save(on: kt.localStore.database)
        _ = try await ensureLocalIdentityRelation(kt)
    }

    /// Wake handles are taken only from a `sealed` status, whose sender is
    /// who it says: a plain node record could carry anyone's id.
    @KeepTalkingOperation
    private static func mergeDiscoveredNode(
        _ kt: KeepTalkingClientContext,
        _ incoming: KeepTalkingNode,
        sealed: Bool = false
    ) async throws {
        guard let incomingNodeID = incoming.id, incomingNodeID != kt.config.node else {
            return
        }

        let node = try await KeepTalkingNode.findOrCreate(
            incomingNodeID,
            on: kt.localStore.database
        )
        node.lastSeenAt = max(node.lastSeenAt, incoming.lastSeenAt)
        if sealed {
            node.contextWakeHandles = incoming.contextWakeHandles
        }
        try await node.save(on: kt.localStore.database)
    }

    @KeepTalkingOperation
    private static func markNodeDiscovered(
        _ kt: KeepTalkingClientContext,
        _ nodeID: UUID
    ) async throws {
        guard nodeID != kt.config.node else {
            return
        }

        let node = try await KeepTalkingNode.findOrCreate(nodeID, on: kt.localStore.database)
        node.lastSeenAt = Date()
        try await node.save(on: kt.localStore.database)
    }

    /// The user's global alias look for each action, by action.
    static func ownActionAppearances(
        _ kt: KeepTalkingClientContext
    ) async throws -> [UUID: KeepTalkingMappingAppearance] {
        let rows = try await KeepTalkingMapping.query(on: kt.localStore.database)
            .filter(\.$kind, .equal, .alias)
            .filter(\.$action.$id, .notEqual, nil)
            .filter(\.$scopeContext.$id, .equal, nil)
            .filter(\.$deletedAt, .equal, nil)
            .all()
        var appearances: [UUID: KeepTalkingMappingAppearance] = [:]
        for row in rows {
            guard let actionID = row.$action.id, let appearance = row.appearance?.withoutAvatar
            else { continue }
            appearances[actionID] = appearance
        }
        return appearances
    }

    static func advertisedAction(
        _ kt: KeepTalkingClientContext,
        from action: KeepTalkingAction,
        appearance: KeepTalkingMappingAppearance? = nil,
        recipient: KeepTalkingNode? = nil,
        context: KeepTalkingContext? = nil
    ) async -> KeepTalkingAdvertisedAction? {
        let database = kt.localStore.database
        guard let recipient,
            let resolved = try? await KeepTalkingActionsActuator.allowedActionScope(
                node: recipient,
                action: action,
                context: context
            )(database)
        else {
            return await advertisedAction(kt, from: action, appearance: appearance, grantScope: nil)
        }
        let everywhere = try? await KeepTalkingActionsActuator.allowedActionScope(
            node: recipient,
            action: action,
            context: nil
        )(database)

        return await advertisedAction(
            kt,
            from: action,
            appearance: appearance,
            grantScope: resolved.isUnrestricted ? nil : resolved,
            grantedEverywhere: everywhere == resolved
        )
    }

    static func advertisedAction(
        _ kt: KeepTalkingClientContext,
        from action: KeepTalkingAction,
        appearance: KeepTalkingMappingAppearance?,
        grantScope: KeepTalkingActionScope?,
        grantedEverywhere: Bool = false
    ) async -> KeepTalkingAdvertisedAction? {
        let payload = action.payload
        guard let actionID = action.id else {
            return nil
        }

        if case .skill(let bundle) = payload, !bundle.toolsAnalysed {
            return nil
        }

        let payloadSummary: KeepTalkingAdvertisedAction.PayloadSummary
        switch payload {
            case .plugin(let bundle):
                payloadSummary = .plugin(
                    name: bundle.name,
                    indexDescription: bundle.indexDescription,
                    catalogID: bundle.catalogID,
                    kindName: bundle.kindName,
                    tool: bundle.tool
                )
            case .mcpBundle(let bundle):
                payloadSummary = .mcpBundle(
                    name: bundle.name,
                    indexDescription: bundle.indexDescription
                )
            case .skill(let bundle):
                payloadSummary = .skill(
                    name: bundle.name,
                    indexDescription: bundle.indexDescription
                )
            case .primitive(let bundle):
                payloadSummary = .primitive(
                    name: bundle.name,
                    indexDescription: bundle.indexDescription,
                    action: bundle.action
                )
            case .semanticRetrieval(let bundle):
                payloadSummary = .semanticRetrieval(
                    name: bundle.name,
                    indexDescription: bundle.indexDescription
                )
            case .actionCreation(let bundle):
                payloadSummary = .actionCreation(
                    name: bundle.name,
                    indexDescription: bundle.indexDescription
                )
            case .filesystem(let bundle):
                payloadSummary = .filesystem(
                    name: bundle.name,
                    indexDescription: bundle.indexDescription
                )
            case .acp(let bundle):
                payloadSummary = .acp(
                    name: bundle.name,
                    indexDescription: bundle.indexDescription
                )
        }

        let isDisabled = action.disabled ?? false
        let availability: KeepTalkingAdvertisedActionAvailability
        var advertisedTools: [String]? = nil

        switch payload {
            case .plugin(let bundle):
                availability =
                    isDisabled ? .disabled : await pluginSessionAvailability(kt, bundle)
            case .mcpBundle:
                if isDisabled {
                    availability = .disabled
                } else {
                    let health = await kt.mcpManager.actionHealth(actionID: actionID)
                    switch health {
                        case .connected(let tools):
                            availability = .available
                            if let allowed = grantScope?.allowedNames(classWildcard: .callTool) {
                                let allowedSet = Set(allowed)
                                advertisedTools = tools.filter { allowedSet.contains($0) }
                            } else {
                                advertisedTools = tools
                            }
                        case .connecting:
                            availability = .connecting
                        case .failed(let reason):
                            availability = .failed(reason: reason)
                        case .disabled:
                            availability = .disabled
                        case .virtualRemote, .notRegistered:
                            availability = .connecting
                    }
                }
            case .skill, .primitive, .filesystem, .semanticRetrieval, .actionCreation, .acp:
                availability = isDisabled ? .disabled : .notApplicable
        }

        return KeepTalkingAdvertisedAction(
            actionID: actionID,
            ownerNodeID: action.$node.id,
            descriptor: action.descriptor,
            payloadSummary: payloadSummary,
            remoteAuthorisable: action.remoteAuthorisable ?? true,
            blockingAuthorisation: action.blockingAuthorisation ?? false,
            grantScope: grantScope,
            grantedEverywhere: grantedEverywhere,
            availability: availability,
            tools: advertisedTools,
            createdAt: action.createdAt,
            lastUsed: action.lastUsed,
            appearance: appearance
        )
    }

    private static func pluginSessionAvailability(
        _ kt: KeepTalkingClientContext,
        _ bundle: KeepTalkingPluginBundle
    ) async -> KeepTalkingAdvertisedActionAvailability {
        #if os(macOS)
        return await kt.companionLink.catalogue.isConnected(bundle.catalogID)
            ? .available : .connecting
        #else
        return .notApplicable
        #endif
    }

    @KeepTalkingOperation(.public)
    private static func broadcastLocalNodeState(
        _ kt: KeepTalkingClientContext,
        reason: String
    ) async {
        kt.runtime.direct?.localStateChanged()
        do {
            let currentContext = try await KeepTalkingContextActuator.requireContext(
                kt.config.contextID
            )(kt.database)

            try await announceCurrentNode()(kt)
            try await broadcastCurrentNodeStatus(in: currentContext)(kt)
            kt.client.debug("node state broadcast complete reason=\(reason)")
        } catch {
            kt.client.debug(
                "node state broadcast failed reason=\(reason) error=\(error.localizedDescription)"
            )
        }
    }

    /// The self→self relation, guaranteed to carry a usable identity keypair.
}
