import FluentKit
import Foundation
import MCP

extension KeepTalkingActionsActuator {
    @KeepTalkingOperation
    private static func resolveLocalActionForExecution(
        _ kt: KeepTalkingClientContext,
        actionID: UUID
    ) async throws -> KeepTalkingAction {
        guard
            let action = try await KeepTalkingAction.query(on: kt.localStore.database)
                .filter(\.$id, .equal, actionID)
                .filter(\.$node.$id, .equal, kt.config.node)
                .first()
        else {
            throw KeepTalkingClientError.actionNotHostedLocally(actionID)
        }

        return action
    }

    @KeepTalkingOperation(.public)
    private static func isActionGrantedToNode(
        _ kt: KeepTalkingClientContext,
        node: KeepTalkingNode,
        action: KeepTalkingAction,
        context: KeepTalkingContext?
    ) async throws -> Bool {
        try await KeepTalkingActionsActuator.isActionGrantedToNode(
            node: node,
            action: action,
            context: context,
            selfNode: try await KeepTalkingNodesActuator.getCurrentNodeInstance()(kt)
        )(kt.database)
    }

    @KeepTalkingOperation(.public)
    private static func isNodeAuthorizedToGrantAction(
        _ kt: KeepTalkingClientContext,
        node: KeepTalkingNode,
        context: KeepTalkingContext?
    ) async throws -> Bool {
        let nodeID = try node.requireID()
        if nodeID == kt.config.node {
            return true
        }

        let selfNode = try await KeepTalkingNodesActuator.getCurrentNodeInstance()(kt)
        let relations = try await selfNode.$outgoingNodeRelations
            .query(on: kt.localStore.database)
            .filter(\.$to.$id == nodeID)
            .all()

        return relations.contains { relation in
            relation.allows(context: context)
        }
    }

    @KeepTalkingOperation
    private static func grantedActions(
        _ kt: KeepTalkingClientContext,
        _ actions: [KeepTalkingAction],
        for node: KeepTalkingNode,
        context: KeepTalkingContext?
    ) async throws -> [KeepTalkingAction] {
        var allowed: [KeepTalkingAction] = []
        allowed.reserveCapacity(actions.count)

        for action in actions {
            if action.disabled == true { continue }
            guard
                try await isActionGrantedToNode(
                    node: node,
                    action: action,
                    context: context
                )(kt)
            else {
                continue
            }
            allowed.append(action)
        }

        return allowed
    }

    static func renderToolContentForDebug(_ content: Tool.Content) -> String {
        switch content {
            case .text(let text, let annotations, let metadata):
                return """
                    text: \(text)
                    annotations: \(annotations.debugDescription)
                    metadata: \(metadata.debugDescription)
                    """
            default:
                if let data = try? JSONEncoder().encode(content),
                    let json = String(data: data, encoding: .utf8)
                {
                    return json
                }
                return "<non-text content>"
        }
    }

    static func truncatedActionCallDebug(_ payload: String) -> String {
        let maxCharacters = 2_000
        guard payload.count > maxCharacters else {
            return payload
        }
        return String(payload.prefix(maxCharacters)) + "...[truncated]"
    }
}

extension KeepTalkingActionsActuator {
    static func normalizedBlockingAuthorisation(_ value: Bool) -> Bool {
        #if os(iOS)
        true
        #else
        value
        #endif
    }

    static func loadedDescriptor(
        from action: KeepTalkingAction
    ) -> KeepTalkingActionDescriptor? {
        action.$descriptor.value ?? nil
    }

    @KeepTalkingOperation(.public)
    private static func registerAction(
        _ database: any Database,
        payload: KeepTalkingAction.Payload,
        descriptor: KeepTalkingActionDescriptor? = nil,
        remoteAuthorisable: Bool = true,
        blockingAuthorisation: Bool = false,
        node: KeepTalkingNode
    ) async throws -> KeepTalkingAction {
        var finalPayload = payload
        if case .primitive(let bundle) = payload {
            finalPayload = .primitive(bundle.assigningNewID())
        }
        let action = KeepTalkingAction(
            payload: finalPayload,
            remoteAuthorisable: remoteAuthorisable,
            blockingAuthorisation: normalizedBlockingAuthorisation(blockingAuthorisation)
        )
        action.$node.id = try node.requireID()
        if let descriptor {
            action.descriptor = descriptor
        } else {
            action.descriptor = defaultDescriptor(for: finalPayload)
        }
        try await action.save(on: database)
        return action
    }

    @KeepTalkingOperation(.public)
    private static func removeMCPAction(
        _ database: any Database,
        actionID: UUID,
        node: KeepTalkingNode,
        callbackForUnregisteringAction: (@Sendable (UUID) async -> Void)? = nil
    ) async throws {
        guard
            let action = try await KeepTalkingAction.query(on: database)
                .filter(\.$id, .equal, actionID)
                .first()
        else {
            throw KeepTalkingClientError.missingAction
        }

        if let nodeID = node.id, action.$node.id != nodeID {
            throw KeepTalkingClientError.actionNotHostedLocally(actionID)
        }

        let relations =
            try await KeepTalkingNodeRelationActionRelation
            .query(on: database)
            .filter(\.$action.$id, .equal, actionID)
            .all()
        for relation in relations {
            try await relation.delete(on: database)
        }

        try await action.delete(on: database)
        await callbackForUnregisteringAction?(actionID)
    }

    static func defaultDescriptor(
        for payload: KeepTalkingAction.Payload
    ) -> KeepTalkingActionDescriptor {
        switch payload {
            case .mcpBundle(let b): defaultDescriptor(for: b)
            case .skill(let b): defaultDescriptor(for: b)
            case .primitive(let b): defaultDescriptor(for: b)
            case .semanticRetrieval(let b): defaultDescriptor(for: b)
            case .actionCreation(let b): defaultDescriptor(for: b)
            case .filesystem(let b): defaultDescriptor(for: b)
            case .acp(let b): defaultDescriptor(for: b)
            case .plugin(let b): defaultDescriptor(for: b)
        }
    }

    static func defaultDescriptor(for bundle: KeepTalkingMCPBundle) -> KeepTalkingActionDescriptor {
        KeepTalkingActionDescriptor(
            subject: nil,
            action: KeepTalkingActionWithDescription(description: bundle.indexDescription),
            object: nil
        )
    }

    static func defaultDescriptor(for bundle: KeepTalkingSkillBundle) -> KeepTalkingActionDescriptor {
        KeepTalkingActionDescriptor(
            subject: nil,
            action: KeepTalkingActionWithDescription(description: bundle.indexDescription),
            object: nil
        )
    }

    static func defaultDescriptor(
        for bundle: KeepTalkingPrimitiveBundle
    ) -> KeepTalkingActionDescriptor {
        let inputFiles = bundle.action.inputFileObjects
        return KeepTalkingActionDescriptor(
            subject: nil,
            action: KeepTalkingActionWithDescription(description: bundle.indexDescription),
            object: nil,
            objects: inputFiles.isEmpty ? nil : inputFiles
        )
    }

    static func defaultDescriptor(
        for bundle: KeepTalkingSemanticRetrievalBundle
    ) -> KeepTalkingActionDescriptor {
        KeepTalkingActionDescriptor(
            subject: nil,
            action: KeepTalkingActionWithDescription(description: bundle.indexDescription),
            object: nil
        )
    }

    static func defaultDescriptor(
        for bundle: KeepTalkingActionCreationBundle
    ) -> KeepTalkingActionDescriptor {
        KeepTalkingActionDescriptor(
            subject: nil,
            action: KeepTalkingActionWithDescription(description: bundle.indexDescription),
            object: nil
        )
    }

    static func defaultDescriptor(
        for bundle: KeepTalkingFilesystemBundle
    ) -> KeepTalkingActionDescriptor {
        KeepTalkingActionDescriptor(
            subject: nil,
            action: KeepTalkingActionWithDescription(description: bundle.indexDescription),
            object: nil
        )
    }

    static func defaultDescriptor(for bundle: KeepTalkingACPBundle) -> KeepTalkingActionDescriptor {
        KeepTalkingActionDescriptor(
            subject: nil,
            action: KeepTalkingActionWithDescription(description: bundle.indexDescription),
            object: nil
        )
    }

    static func defaultDescriptor(
        for bundle: KeepTalkingPluginBundle
    ) -> KeepTalkingActionDescriptor {
        KeepTalkingActionDescriptor(
            subject: nil,
            action: KeepTalkingActionWithDescription(
                description: bundle.indexDescription,
                verbs: [.callTool]
            ),
            object: nil
        )
    }
}
