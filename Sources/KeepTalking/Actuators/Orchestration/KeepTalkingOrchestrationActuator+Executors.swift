import AIProxy
import FluentKit
import Foundation
import MCP

extension KeepTalkingOrchestrationActuator {
    @KeepTalkingOperation(.public)
    private static func registerLocalActionsInExecutors(_ kt: KeepTalkingClientContext) async throws {
        await ensureMCPToolChangeObserverInstalled()(kt)

        let selfNode = try await KeepTalkingNodesActuator.requireNode(kt.config.node)(kt)
        let context = try await KeepTalkingContextActuator.requireContext(
            kt.config.contextID
        )(kt.database)
        let localActions = try await selfNode.$actions.query(on: kt.localStore.database)
            .all()
        let grantedLocalActions = try await KeepTalkingActionsActuator.grantedActions(
            localActions,
            for: selfNode,
            context: context
        )(kt)

        let total = grantedLocalActions.count
        for (index, action) in grantedLocalActions.enumerated() {
            let (source, name) = executorSource(for: action)
            kt.signals.executorRegistration.send(
                .registering(source: source, name: name, completed: index, total: total)
            )
            do {
                try await registerLocalExecutor(kt, action)
            } catch is CancellationError {
                kt.signals.executorRegistration.send(.idle)
                throw CancellationError()
            } catch {
                kt.onLog?(
                    "[register] skipped action=\(action.id?.uuidString.lowercased() ?? "unknown") error=\(error.localizedDescription)"
                )
            }
        }

        kt.signals.executorRegistration.send(.finalizing)
        await invalidateActionToolCatalog(
            reason: "register_local_actions_in_executors"
        )(kt)
        kt.signals.executorRegistration.send(.idle)
    }

    static func executorSource(
        for action: KeepTalkingAction
    ) -> (source: String, name: String) {
        switch action.payload {
            case .mcpBundle(let bundle):
                return ("mcp", bundle.name)
            case .skill(let bundle):
                return ("skill", bundle.name)
            case .primitive(let bundle):
                return ("primitive", bundle.name)
            case .semanticRetrieval(let bundle):
                return ("semantic_retrieval", bundle.name)
            case .actionCreation(let bundle):
                return ("action_creation", bundle.name)
            case .filesystem(let bundle):
                return ("filesystem", bundle.name)
            case .acp(let bundle):
                return ("acp", bundle.name)
            case .plugin(let bundle):
                return ("plugin", bundle.name)
        }
    }

    private static func registerLocalExecutor(
        _ kt: KeepTalkingClientContext,
        _ action: KeepTalkingAction
    ) async throws {
        guard let actionID = action.id else {
            throw KeepTalkingClientError.missingAction
        }

        let (source, actionName) = executorSource(for: action)

        do {
            try await patientWait(
                label: "register \(source) executor action=\(actionID.uuidString.lowercased())",
                graceSeconds: 10,
                pollSeconds: 5,
                log: kt.onLog,
                isAlive: { [weak client = kt.client] in
                    guard let client else { return false }
                    guard source == "mcp" else { return true }
                    if case .failed = await client.mcpManager.actionHealth(actionID: actionID) {
                        return false
                    }
                    return true
                },
                onDeath: {
                    KeepTalkingClientError.localExecutorRegistrationFailed(
                        actionID: actionID,
                        source: source,
                        actionName: actionName,
                        message: "executor became unavailable during registration"
                    )
                }
            ) { [kt] in
                switch action.payload {
                    case .mcpBundle:
                        let actionID = action.id?.uuidString.lowercased() ?? "unknown"
                        kt.onLog?("[mcp] registering local action=\(actionID)")
                        try await kt.mcpManager.registerMCPAction(action)
                        kt.onLog?("[mcp] registered local action=\(actionID)")
                    case .skill:
                        let actionID = action.id?.uuidString.lowercased() ?? "unknown"
                        kt.onLog?("[skill] registering local action=\(actionID)")
                        try await kt.skillManager.registerIfNeeded(action)
                        kt.onLog?("[skill] registered local action=\(actionID)")
                    case .primitive:
                        let actionID = action.id?.uuidString.lowercased() ?? "unknown"
                        kt.onLog?("[primitive] registering local action=\(actionID)")
                        try await kt.primitiveActionManager.registerIfNeeded(action)
                        kt.onLog?("[primitive] registered local action=\(actionID)")
                    case .semanticRetrieval:
                        return
                    case .actionCreation:
                        return
                    case .filesystem:
                        let actionID = action.id?.uuidString.lowercased() ?? "unknown"
                        kt.onLog?("[filesystem] registering local action=\(actionID)")
                        try await kt.filesystemActionManager.registerIfNeeded(action)
                        kt.onLog?("[filesystem] registered local action=\(actionID)")
                    case .acp:
                        #if os(macOS)
                        let actionID = action.id?.uuidString.lowercased() ?? "unknown"
                        kt.onLog?("[acp] registering local action=\(actionID)")
                        try await kt.acpManager.registerIfNeeded(action)
                        kt.onLog?("[acp] registered local action=\(actionID)")
                        #endif
                    case .plugin:
                        return
                }
            }
        } catch let error as KeepTalkingClientError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw KeepTalkingClientError.localExecutorRegistrationFailed(
                actionID: actionID,
                source: source,
                actionName: actionName,
                message: error.localizedDescription
            )
        }
    }

    @KeepTalkingOperation
    private static func invalidateActionToolCatalog(
        _ kt: KeepTalkingClientContext,
        contextID: UUID? = nil,
        reason: String
    ) async {
        await KeepTalkingActionCatalogCache.shared.invalidate(
            nodeID: kt.config.node,
            contextID: contextID
        )
        kt.onLog?(
            "[ai] catalog invalidated context=\(contextID?.uuidString.lowercased() ?? "all") reason=\(reason)"
        )
    }

    @KeepTalkingOperation(.public)
    private static func discoverActionToolCatalog(
        _ kt: KeepTalkingClientContext,
        in context: KeepTalkingContext
    ) async throws -> KeepTalkingActionToolCatalog {
        try await resolveActionRuntimeCatalog(in: context)(kt).catalog
    }

    @KeepTalkingOperation(.public)
    private static func makeSkillPlannerACTAgent(
        _ kt: KeepTalkingClientContext,
        contextID: UUID
    ) async throws -> AIOrchestrator.ACTAgent {
        let agent = try await resolveAgentConfiguration(
            .init(contextID: contextID, purpose: .skillPlanner)
        )(kt)
        let connector = agent.act.connector
        let db = kt.localStore.database
        guard let context = try await KeepTalkingContext.find(contextID, on: db) else {
            throw KeepTalkingClientError.aiNotConfigured
        }
        let runtimeCatalog = try await resolveActionRuntimeCatalog(in: context)(kt)

        return AIOrchestrator.ACTAgent(
            canHandle: { $0.name == runActionToolFunctionName },
            execute: { [weak client = kt.client] toolCalls, _ in
                guard let client else { throw KeepTalkingClientError.clientDisconnected }

                return try await withKeepTalkingClient(client.context) { kt in
                    var executions: [AIOrchestrator.ToolExecution] = []
                    for toolCall in toolCalls {
                        let toolCallID =
                            toolCall.id.isEmpty ? UUID().uuidString.lowercased() : toolCall.id
                        executions.append(
                            .init(
                                toolCall: toolCall,
                                messages: try await executeRunActionToolCall(
                                    toolCallID: toolCallID,
                                    rawArguments: toolCall.argumentsJSON,
                                    runtimeCatalog: runtimeCatalog,
                                    context: context,
                                    actConnector: connector,
                                    actModel: agent.act.model,
                                    publisher: { @Sendable _, _, _ in },
                                    agentTurnID: nil
                                )(kt)
                            )
                        )
                    }

                    return executions
                }
            }
        )
    }

    @KeepTalkingOperation
    private static func publishAgentRunFailure(
        _ kt: KeepTalkingClientContext,
        contextID: UUID,
        agentTurnID: UUID?,
        roleName: String,
        model: String,
        message: String
    ) async {
        do {
            try await KeepTalkingMessagingActuator.send(
                "AI error",
                in: contextID,
                sender: .autonomous(name: roleName, node: kt.config.node, model: model),
                type: .haywire(reason: .failed),
                agentTurnID: agentTurnID,
                emitLocalEnvelope: true
            )(kt)
        } catch {
            kt.onLog?(
                "[ai] failed to publish run failure context=\(contextID.uuidString.lowercased()) error=\(error.localizedDescription)"
            )
        }
        kt.onLog?(
            "[ai] run failed context=\(contextID.uuidString.lowercased()) message=\(message)"
        )
    }

    @KeepTalkingOperation
    private static func publishAgentRunCancellation(
        _ kt: KeepTalkingClientContext,
        contextID: UUID,
        agentTurnID: UUID?
    ) async {
        do {
            try await KeepTalkingMessagingActuator.send(
                "Cancelled",
                in: contextID,
                sender: .autonomous(name: "ai", node: kt.config.node, model: ""),
                type: .haywire(reason: .cancelled),
                agentTurnID: agentTurnID,
                emitLocalEnvelope: true
            )(kt)
        } catch {
            kt.onLog?(
                "[ai] failed to publish run cancellation context=\(contextID.uuidString.lowercased()) error=\(error.localizedDescription)"
            )
        }
    }

    @KeepTalkingOperation
    private static func ensureMCPToolChangeObserverInstalled(_ kt: KeepTalkingClientContext) async {
        await kt.mcpManager.setActionToolsChangedHandler { [weak client = kt.client] actionID in
            client?.trackBackgroundTask {
                await invalidateActionToolCatalog(
                    reason: "mcp_tools_list_changed action=\(actionID.uuidString.lowercased())"
                )(kt)
            }
        }
    }

    static func logInjectedAITools(
        _ kt: KeepTalkingClientContext,
        runtimeCatalog: KeepTalkingActionRuntimeCatalog,
        allCompletionTools: [KeepTalkingActionToolDefinition],
        context: KeepTalkingContext,
        model: String
    ) {
        let contextID = context.id ?? kt.config.contextID
        kt.onLog?(
            "[ai/tools] request context=\(contextID.uuidString.lowercased()) model=\(model) total_tools=\(allCompletionTools.count) proxy_tools=\(runtimeCatalog.catalog.definitions.count)"
        )

        if !runtimeCatalog.catalog.definitions.isEmpty {
            let skillNameByActionID = skillNamesByActionID(
                routesByFunctionName: runtimeCatalog.routesByFunctionName
            )
            for definition in runtimeCatalog.catalog.definitions.sorted(by: {
                $0.functionName < $1.functionName
            }) {
                let route = runtimeCatalog.routesByFunctionName[definition.functionName]
                let actionName = actionDisplayName(
                    for: definition,
                    route: route,
                    skillNameByActionID: skillNameByActionID
                )
                let schemaText =
                    (try? JSONEncoder().encode(definition.parameters))
                    .flatMap { String(data: $0, encoding: .utf8) }
                    ?? "<schema-encode-failed>"
                kt.onLog?(
                    "[ai/tools] name=\(definition.functionName) action_name=\(actionName) source=\(definition.source.rawValue) route=\(routeKind(route)) action=\(definition.actionID.uuidString.lowercased()) owner=\(definition.ownerNodeID.uuidString.lowercased()) target=\(definition.targetName ?? "") display=\(definition.displayName ?? "") schema=\(schemaText)"
                )
            }
        }

        let registeredNames = allCompletionTools.map(\.functionName).joined(separator: ",")
        kt.onLog?("[ai/tools] meta_tools=\(runActionToolFunctionName),\(ktSkillMetainfoToolFunctionName)")
        kt.onLog?("[ai/tools] built_ins=\(registeredNames)")
    }
}
