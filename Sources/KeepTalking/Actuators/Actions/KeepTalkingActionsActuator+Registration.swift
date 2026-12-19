import FluentKit
import Foundation

extension KeepTalkingActionsActuator {
    static func deduplicatedAndSortedActions(
        _ actions: [KeepTalkingAction]
    ) -> [KeepTalkingAction] {
        var byID: [UUID: KeepTalkingAction] = [:]
        var withoutID: [KeepTalkingAction] = []

        for action in actions {
            guard let actionID = action.id else {
                withoutID.append(action)
                continue
            }
            byID[actionID] = action
        }

        return byID.values.sorted {
            ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "")
        } + withoutID
    }

    static func deduplicatedAndSortedActions(
        _ actions: [KeepTalkingAdvertisedAction]
    ) -> [KeepTalkingAdvertisedAction] {
        var byID: [UUID: KeepTalkingAdvertisedAction] = [:]

        for action in actions {
            byID[action.actionID] = action
        }

        return byID.values.sorted {
            $0.actionID.uuidString < $1.actionID.uuidString
        }
    }

    @KeepTalkingOperation(.public)
    private static func registerAction(
        _ kt: any KeepTalkingActionContext,
        payload: KeepTalkingAction.Payload,
        descriptor: KeepTalkingActionDescriptor? = nil,
        remoteAuthorisable: Bool = true,
        blockingAuthorisation: Bool = false
    ) async throws -> KeepTalkingAction {
        var finalPayload = payload
        if case .primitive(let bundle) = payload {
            finalPayload = .primitive(bundle.assigningNewID())
        }
        let action = KeepTalkingAction(
            payload: finalPayload,
            remoteAuthorisable: remoteAuthorisable,
            blockingAuthorisation: blockingAuthorisation
        )
        if let descriptor { action.descriptor = descriptor }

        return try await saveConstructedAction(action)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func preflightHTTPMCPAuthentication(
        _ kt: any KeepTalkingActionContext,
        actionID: UUID
    ) async throws {
        guard
            let action = try await KeepTalkingAction.query(on: kt.database)
                .filter(\.$id, .equal, actionID)
                .filter(\.$node.$id, .equal, kt.node)
                .first()
        else {
            throw KeepTalkingClientError.actionNotHostedLocally(actionID)
        }

        guard case .mcpBundle(let bundle) = action.payload, case .http = bundle.service else {
            return
        }

        try await preflightHTTPMCPAuthentication(action: action)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func preflightHTTPMCPAuthentication(
        _ kt: any KeepTalkingActionContext,
        action: KeepTalkingAction
    ) async throws {
        guard case .mcpBundle(let bundle) = action.payload, case .http = bundle.service else {
            return
        }

        try await kt.mcpManager.preflightHTTPAuthentication(action: action)
    }

    private static func relocateHTTPMCPCredentials(
        _ kt: any KeepTalkingActionContext,
        from action: KeepTalkingAction
    ) async throws {
        guard let actionID = action.id,
            case .mcpBundle(var bundle) = action.payload,
            case .http(let url, let payload, let headers, let scope) = bundle.service,
            !headers.isEmpty
        else {
            return
        }
        var merged =
            try await kt.mcpCredentialStore.load(actionID: actionID)
            ?? KeepTalkingMCPCredentials()
        merged.headers = headers
        try await kt.mcpCredentialStore.store(merged, actionID: actionID)
        bundle.service = .http(
            url: url,
            payload: payload,
            headers: [:],
            scope: scope
        )
        action.payload = .mcpBundle(bundle)
    }

    private static func relocateACPEnvironment(
        _ kt: any KeepTalkingActionContext,
        from action: KeepTalkingAction
    ) async throws {
        guard let actionID = action.id,
            case .acp(var bundle) = action.payload,
            !bundle.environment.isEmpty
        else {
            return
        }
        var merged =
            try await kt.acpCredentialStore.load(actionID: actionID)
            ?? KeepTalkingACPCredentials()
        merged.environment = bundle.environment
        try await kt.acpCredentialStore.store(merged, actionID: actionID)
        bundle.environment = [:]
        action.payload = .acp(bundle)
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func saveConstructedAction(
        _ kt: any KeepTalkingActionContext,
        _ action: KeepTalkingAction
    ) async throws -> KeepTalkingAction {
        let payload = action.payload

        if action.id == nil {
            action.id = UUID.v7()
        }
        if action.$node.id == nil {
            let node = try await KeepTalkingNodesActuator.getCurrentNodeInstance()(kt)
            action.$node.id = try node.requireID()
        }
        action.blockingAuthorisation = KeepTalkingActionsActuator.normalizedBlockingAuthorisation(
            action.blockingAuthorisation ?? false
        )
        if KeepTalkingActionsActuator.loadedDescriptor(from: action) == nil {
            action.descriptor = KeepTalkingActionsActuator.defaultDescriptor(for: payload)
        }

        try await relocateHTTPMCPCredentials(kt, from: action)
        try await relocateACPEnvironment(kt, from: action)
        try await action.save(on: kt.database)

        let isDisabledAtSave = action.disabled == true
        switch payload {
            case .mcpBundle:
                try await kt.mcpManager.registerMCPAction(action)
                if isDisabledAtSave, let actionID = action.id {
                    await kt.mcpManager.disableAction(actionID: actionID)
                }
            case .skill:
                try await kt.skillManager.registerSkillAction(action)
            case .primitive:
                try await kt.primitiveActionManager.registerPrimitiveAction(action)
            case .semanticRetrieval:
                try await kt.semanticRetrievalActionManager.registerIfNeeded(action)
            case .actionCreation:
                break
            case .filesystem:
                try await kt.filesystemActionManager.registerFilesystemAction(action)
            case .acp:
                #if os(macOS)
                try await kt.acpManager.registerACPAction(action)
                if isDisabledAtSave, let actionID = action.id {
                    await kt.acpManager.disableAction(actionID: actionID)
                }
                #endif
            case .plugin:
                break
        }
        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            reason: "register_action action=\(action.id?.uuidString.lowercased() ?? "unknown")"
        )(kt)

        return action
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func modifyAction(
        _ kt: any KeepTalkingActionContext,
        actionID: UUID,
        payload: KeepTalkingAction.Payload? = nil,
        descriptor: KeepTalkingActionDescriptor? = nil,
        remoteAuthorisable: Bool? = nil,
        blockingAuthorisation: Bool? = nil,
        disabled: Bool? = nil
    ) async throws -> KeepTalkingAction {
        guard
            let action = try await KeepTalkingAction.query(on: kt.database)
                .filter(\.$id, .equal, actionID)
                .filter(\.$node.$id, .equal, kt.node)
                .first()
        else {
            throw KeepTalkingClientError.actionNotHostedLocally(actionID)
        }

        if let payload {
            action.payload = payload
        }
        if let descriptor {
            action.descriptor = descriptor
        } else if KeepTalkingActionsActuator.loadedDescriptor(from: action) == nil {
            switch action.payload {
                case .mcpBundle, .skill, .primitive, .filesystem, .acp, .plugin:
                    action.descriptor = KeepTalkingActionsActuator.defaultDescriptor(
                        for: action.payload
                    )
                case .semanticRetrieval, .actionCreation:
                    break
            }
        }

        if let remoteAuthorisable {
            action.remoteAuthorisable = remoteAuthorisable
        }
        if let blockingAuthorisation {
            action.blockingAuthorisation =
                KeepTalkingActionsActuator.normalizedBlockingAuthorisation(blockingAuthorisation)
        }
        if let disabled {
            action.disabled = disabled
        }
        if blockingAuthorisation == true || disabled == true {
            kt.actionCallCoordinator.disallow { $0.action == actionID }
        }

        try await relocateHTTPMCPCredentials(kt, from: action)
        try await relocateACPEnvironment(kt, from: action)
        try await action.save(on: kt.database)

        let isDisabledNow = action.disabled == true
        switch action.payload {
            case .mcpBundle:
                if isDisabledNow {
                    await kt.mcpManager.disableAction(actionID: actionID)
                } else {
                    try await kt.mcpManager.refreshMCPAction(action)
                }
            case .skill:
                try await kt.skillManager.refreshSkillAction(action)
            case .primitive:
                try await kt.primitiveActionManager.refreshPrimitiveAction(action)
            case .filesystem:
                try await kt.filesystemActionManager.refreshFilesystemAction(action)
            case .acp:
                #if os(macOS)
                if isDisabledNow {
                    await kt.acpManager.disableAction(actionID: actionID)
                } else {
                    try await kt.acpManager.refreshACPAction(action)
                }
                #endif
            case .plugin, .semanticRetrieval, .actionCreation:
                break
        }

        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            reason: "modify_action action=\(actionID.uuidString.lowercased())"
        )(kt)

        Task {
            KeepTalkingNodesActuator.announceLocalNodeState(
                reason: "modify_action action=\(actionID.uuidString.lowercased())"
            )(kt)
        }

        return action
    }

    @KeepTalkingOperation(.public)
    private static func removeAction(
        _ kt: any KeepTalkingActionContext,
        actionID: UUID
    ) async throws {
        let node = try await KeepTalkingNodesActuator.getCurrentNodeInstance()(kt)
        guard
            let action = try await KeepTalkingAction.query(on: kt.database)
                .filter(\.$id, .equal, actionID)
                .first()
        else {
            throw KeepTalkingClientError.missingAction
        }

        let payload = action.payload
        try await KeepTalkingActionsActuator.removeMCPAction(
            actionID: actionID,
            node: node,
            callbackForUnregisteringAction: { id in
                switch payload {
                    case .mcpBundle:
                        await kt.mcpManager.unregisterAction(actionID: id)
                    case .skill:
                        await kt.skillManager.unregisterAction(actionID: id)
                    case .primitive:
                        await kt.primitiveActionManager.unregisterAction(actionID: id)
                    case .filesystem:
                        await kt.filesystemActionManager.unregisterAction(actionID: id)
                    case .acp:
                        #if os(macOS)
                        await kt.acpManager.unregisterAction(actionID: id)
                        #endif
                    case .semanticRetrieval, .actionCreation, .plugin:
                        break
                }
            }
        )(kt.database)

        switch payload {
            case .mcpBundle:
                try? await kt.mcpCredentialStore.delete(actionID: actionID)
            case .acp:
                try? await kt.acpCredentialStore.delete(actionID: actionID)
            case .skill, .primitive, .filesystem, .semanticRetrieval, .actionCreation, .plugin:
                break
        }

        let idString = actionID.uuidString.lowercased()
        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            reason: "remove_action action=\(idString)"
        )(kt)
        KeepTalkingNodesActuator.announceLocalNodeState(
            reason: "remove_action action=\(idString)"
        )(kt)
    }

    @KeepTalkingOperation(.public)
    private static func removeMCPAction(
        _ kt: any KeepTalkingActionContext,
        actionID: UUID
    ) async throws {
        try await removeAction(actionID: actionID)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func removeSkillAction(
        _ kt: any KeepTalkingActionContext,
        actionID: UUID
    ) async throws {
        try await removeAction(actionID: actionID)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func removePrimitiveAction(
        _ kt: any KeepTalkingActionContext,
        actionID: UUID
    ) async throws {
        try await removeAction(actionID: actionID)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func removeSemanticRetrievalAction(
        _ kt: any KeepTalkingActionContext,
        actionID: UUID
    ) async throws {
        try await removeAction(actionID: actionID)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func removeActionCreationAction(
        _ kt: any KeepTalkingActionContext,
        actionID: UUID
    ) async throws {
        try await removeAction(actionID: actionID)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func removeFilesystemAction(
        _ kt: any KeepTalkingActionContext,
        actionID: UUID
    ) async throws {
        try await removeAction(actionID: actionID)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func removeACPAction(
        _ kt: any KeepTalkingActionContext,
        actionID: UUID
    ) async throws {
        try await removeAction(actionID: actionID)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func forgetRemoteAction(
        _ kt: any KeepTalkingActionContext,
        actionID: UUID
    ) async throws {
        let db = kt.database
        guard let action = try await KeepTalkingAction.find(actionID, on: db) else {
            throw KeepTalkingClientError.missingAction
        }
        guard action.$node.id != kt.node else {
            throw KeepTalkingClientError.notAuthorized
        }

        let relations = try await KeepTalkingNodeRelationActionRelation.query(on: db)
            .filter(\.$action.$id, .equal, actionID)
            .all()
        for relation in relations {
            try await relation.delete(on: db)
        }
        try await action.delete(on: db)

        await KeepTalkingOrchestrationActuator.invalidateActionToolCatalog(
            reason: "forget_remote_action action=\(actionID.uuidString.lowercased())"
        )(kt)
    }
}
