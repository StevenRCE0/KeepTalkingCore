import FluentKit
import Foundation

extension KeepTalkingActionsActuator {
    @KeepTalkingOperation
    private static func mergeNodeActions(
        _ kt: KeepTalkingClientContext,
        _ actions: [KeepTalkingAdvertisedAction]
    ) async throws {
        let advertisedActions = deduplicatedAndSortedActions(actions)

        for incomingAction in advertisedActions {
            let actionID = incomingAction.actionID

            let persistedAction: KeepTalkingAction
            let existingDescriptor: KeepTalkingActionDescriptor?
            let existingPayload: KeepTalkingAction.Payload?

            let fetchedAction: KeepTalkingAction?
            do {
                fetchedAction = try await KeepTalkingAction.query(on: kt.localStore.database)
                    .filter(\.$id, .equal, actionID)
                    .first()
            } catch {
                let log = kt.onLog
                log?(
                    "[node-status] persisted action row unreadable action=\(actionID.uuidString.lowercased()) error=\(error.localizedDescription); sweeping undecodable rows"
                )
                try? await KeepTalkingUndecodableActionSweep.run(
                    on: kt.localStore.database
                ) { log?($0) }
                do {
                    fetchedAction = try await KeepTalkingAction.query(
                        on: kt.localStore.database
                    )
                    .filter(\.$id, .equal, actionID)
                    .first()
                } catch {
                    log?(
                        "[node-status] skipping advertised action \(actionID.uuidString.lowercased()): row still unreadable"
                    )
                    continue
                }
            }

            if let existingAction = fetchedAction {
                persistedAction = existingAction
                existingDescriptor = existingAction.descriptor
                existingPayload = existingAction.payload
            } else {
                let newAction = KeepTalkingAction()
                newAction.id = actionID
                persistedAction = newAction
                existingDescriptor = nil
                existingPayload = nil
            }

            if let existingOwnerID = persistedAction.$node.id,
                let advertisedOwnerID = incomingAction.ownerNodeID,
                existingOwnerID != advertisedOwnerID
            {
                continue
            }

            let isLocallyHosted = persistedAction.$node.id == kt.config.node

            let fallbackDescription = Self.fallbackDescription(for: incomingAction)
            let advertisedDescriptor = Self.advertisedDescriptor(for: incomingAction)
            let resolvedDescriptor =
                isLocallyHosted
                ? existingDescriptor ?? advertisedDescriptor
                : advertisedDescriptor
            let resolvedPayload: KeepTalkingAction.Payload =
                existingPayload
                ?? .mcpBundle(
                    virtualRemoteMCPBundle(
                        actionID: actionID,
                        name:
                            "remote_\(actionID.uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))",
                        description: fallbackDescription
                    )
                )
            let materializedPayload = materializedRemotePayload(
                from: incomingAction,
                fallbackDescription: fallbackDescription
            )

            if let advertisedOwnerID = incomingAction.ownerNodeID,
                persistedAction.$node.id == nil
                    || persistedAction.$node.id == advertisedOwnerID
            {
                persistedAction.$node.id = advertisedOwnerID
            }
            persistedAction.descriptor = resolvedDescriptor
            persistedAction.payload =
                isLocallyHosted
                ? existingPayload ?? materializedPayload ?? resolvedPayload
                : materializedPayload ?? existingPayload ?? resolvedPayload
            persistedAction.remoteAuthorisable = incomingAction.remoteAuthorisable
            persistedAction.blockingAuthorisation = incomingAction.blockingAuthorisation
            if !isLocallyHosted {
                persistedAction.disabled = incomingAction.availability == .disabled
                persistedAction.appearance = incomingAction.appearance?.withoutAvatar
            }
            persistedAction.createdAt =
                incomingAction.createdAt ?? persistedAction.createdAt ?? .now
            persistedAction.lastUsed = incomingAction.lastUsed ?? persistedAction.lastUsed

            try await persistedAction.save(on: kt.localStore.database)

            if persistedAction.$node.id == kt.config.node,
                case .mcpBundle = persistedAction.payload
            {
                try await kt.mcpManager.refreshMCPAction(persistedAction)
            } else if persistedAction.$node.id == kt.config.node,
                case .skill = persistedAction.payload
            {
                try await kt.skillManager.refreshSkillAction(persistedAction)
            } else if persistedAction.$node.id == kt.config.node,
                case .primitive = persistedAction.payload
            {
                try await kt.primitiveActionManager.refreshPrimitiveAction(persistedAction)
            }
        }

        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            reason: "merge_node_actions"
        )(kt)
    }

    private static func fallbackDescription(for advertised: KeepTalkingAdvertisedAction) -> String {
        let indexDescription: String
        switch advertised.payloadSummary {
            case .mcpBundle(_, let description),
                .skill(_, let description),
                .semanticRetrieval(_, let description),
                .actionCreation(_, let description),
                .filesystem(_, let description),
                .acp(_, let description),
                .primitive(_, let description, _),
                .plugin(_, let description, _, _, _):
                indexDescription = description
        }

        return advertised.descriptor?.action?.description
            ?? (indexDescription.isEmpty
                ? "Virtual remote action \(advertised.actionID.uuidString.lowercased())"
                : indexDescription)
    }

    private static func advertisedDescriptor(for advertised: KeepTalkingAdvertisedAction) -> KeepTalkingActionDescriptor
    {
        advertised.descriptor
            ?? KeepTalkingActionDescriptor(
                subject: nil,
                action: KeepTalkingActionWithDescription(description: fallbackDescription(for: advertised)),
                object: nil
            )
    }

    public static func displayAction(for advertised: KeepTalkingAdvertisedAction) -> KeepTalkingAction {
        let action = KeepTalkingAction()
        let description = fallbackDescription(for: advertised)
        action.id = advertised.actionID
        action.$node.id = advertised.ownerNodeID
        action.descriptor = advertisedDescriptor(for: advertised)
        action.payload =
            materializedRemotePayload(from: advertised, fallbackDescription: description)
            ?? .mcpBundle(
                virtualRemoteMCPBundle(
                    actionID: advertised.actionID,
                    name:
                        "remote_\(advertised.actionID.uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))",
                    description: description
                )
            )
        action.remoteAuthorisable = advertised.remoteAuthorisable
        action.blockingAuthorisation = advertised.blockingAuthorisation
        action.disabled = advertised.availability == .disabled
        action.appearance = advertised.appearance?.withoutAvatar
        action.createdAt = advertised.createdAt
        action.lastUsed = advertised.lastUsed

        return action
    }

    private static func virtualRemoteMCPBundle(
        actionID: UUID,
        name: String,
        description: String,
        tools: [String]? = nil
    ) -> KeepTalkingMCPBundle {
        KeepTalkingMCPBundle(
            id: actionID,
            name: name,
            indexDescription: description,
            service: .stdio(
                arguments: [
                    "__kt_virtual_remote_action__",
                    actionID.uuidString.lowercased(),
                ],
                environment: [:]
            ),
            cachedTools: tools
        )
    }

    private static func virtualRemoteSkillBundle(
        actionID: UUID,
        name: String,
        description: String
    ) -> KeepTalkingSkillBundle {
        KeepTalkingSkillBundle(
            id: actionID,
            name: name,
            indexDescription: description,
            directory: URL(
                fileURLWithPath: "/__kt_remote_skill__/\(actionID.uuidString.lowercased())"
            ),
            toolsAnalysed: true
        )
    }

    private static func materializedRemotePayload(
        from action: KeepTalkingAdvertisedAction,
        fallbackDescription: String
    ) -> KeepTalkingAction.Payload? {
        switch action.payloadSummary {
            case .plugin(
                let name, let indexDescription, let catalogID, let kindName, let tool
            ):
                return .plugin(
                    KeepTalkingPluginBundle(
                        id: action.actionID,
                        name: name,
                        indexDescription: indexDescription.isEmpty
                            ? fallbackDescription
                            : indexDescription,
                        catalogID: catalogID,
                        kindName: kindName,
                        scope: nil,
                        tool: tool,
                        blockingAuthorisation: action.blockingAuthorisation
                    )
                )
            case .mcpBundle(let name, let indexDescription):
                return .mcpBundle(
                    virtualRemoteMCPBundle(
                        actionID: action.actionID,
                        name: name,
                        description: indexDescription.isEmpty
                            ? fallbackDescription
                            : indexDescription,
                        tools: action.tools
                    )
                )
            case .skill(let name, let indexDescription):
                return .skill(
                    virtualRemoteSkillBundle(
                        actionID: action.actionID,
                        name: name,
                        description: indexDescription.isEmpty
                            ? fallbackDescription
                            : indexDescription
                    )
                )
            case .primitive(let name, let indexDescription, let primitiveKind):
                return .primitive(
                    .init(
                        id: action.actionID,
                        name: name,
                        indexDescription: indexDescription.isEmpty
                            ? fallbackDescription
                            : indexDescription,
                        action: primitiveKind
                    )
                )
            case .semanticRetrieval(let name, let indexDescription):
                return .semanticRetrieval(
                    .init(
                        id: action.actionID,
                        name: name,
                        indexDescription: indexDescription,
                        contextIDs: []
                    )
                )
            case .actionCreation(let name, let indexDescription):
                return .actionCreation(
                    .init(
                        id: action.actionID,
                        name: name,
                        indexDescription: indexDescription,
                        contextIDs: []
                    )
                )
            case .filesystem(let name, let indexDescription):
                return .filesystem(
                    KeepTalkingFilesystemBundle(
                        id: action.actionID,
                        name: name,
                        indexDescription: indexDescription,
                        rootPath: ""
                    )
                )
            case .acp(let name, let indexDescription):
                return .acp(
                    KeepTalkingACPBundle(
                        id: action.actionID,
                        name: name,
                        indexDescription: indexDescription,
                        cwd: URL(fileURLWithPath: "/")
                    )
                )
        }
    }
}
