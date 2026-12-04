import AIProxy
import FluentKit
import Foundation
import MCP

private struct KeepTalkingQueuedPromptPreparationError: LocalizedError, Sendable {
    let message: String

    var errorDescription: String? { message }
}

/// AI prompt queueing, orchestration loop execution, local executor registration, tool catalog discovery, and continuations domain.
public enum KeepTalkingOrchestrationActuator {
    static let ktSkillMetainfoToolFunctionName = "kt_skill_metainfo"
    static let pluginResourcesToolFunctionName = "kt_plugin_resources"
    static let contextAttachmentListingToolFunctionName = "kt_list_context_attachments"
    static let resourceReadToolFunctionName = "kt_get_resource"
    static let markTurningPointToolFunctionName = "kt_mark_turning_point"
    static let markChitterChatterToolFunctionName = "kt_mark_chitter_chatter"
    static let contextAttachmentUpdateMetadataToolFunctionName =
        "kt_update_context_attachment_metadata"
    static let searchThreadsToolFunctionName = "kt_search_threads"
    static let createActionToolFunctionName = "kt_create_action"
    static let evaluateJSToolFunctionName = "kt_evaluate_js"
    static let updateSideNoteToolFunctionName = "kt_update_side_note"
    static let archiveSideNoteToolFunctionName = "kt_archive_side_note"
    static let sendFileToolFunctionName = "kt_send_file"
    static let webSearchFunctionName = "web_search"
    static let workspaceSnapshotToolFunctionName = "kt_workspace_snapshot"
    static let workspaceMutateToolFunctionName = "kt_workspace_mutate"
    static let webFetchFunctionName = "web_fetch"
    static let promptToolNames = AIPromptToolNames([
        .runAction: runActionToolFunctionName,
        .skillMetainfo: ktSkillMetainfoToolFunctionName,
        .attachmentListing: contextAttachmentListingToolFunctionName,
        .attachmentReader: resourceReadToolFunctionName,
        .searchThreads: searchThreadsToolFunctionName,
        .markTurningPoint: markTurningPointToolFunctionName,
        .markChitterChatter: markChitterChatterToolFunctionName,
        .workspaceSnapshot: workspaceSnapshotToolFunctionName,
        .workspaceMutate: workspaceMutateToolFunctionName,
    ])
    static let maxAgentTurns = 32
    static let maxAINativeAttachmentBytes = 8 * 1024 * 1024
    static let maxAINativeImageSourceBytes = 64 * 1024 * 1024

    static func maxAINativeSourceBytes(forMIMEType mimeType: String) -> Int {
        mimeType.hasPrefix("image/") ? maxAINativeImageSourceBytes : maxAINativeAttachmentBytes
    }

    // MARK: - Queued entry point

    /// Enqueues an AI prompt for `contextID` and returns the stable run ID.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func enqueueAIPrompt(
        _ kt: KeepTalkingClientContext,
        _ prompt: String,
        attachments: [KeepTalkingLocalAttachmentInput] = [],
        in contextID: UUID,
        agent: KeepTalkingAgentConfiguration,
        roleName: String = "ai"
    ) async throws -> UUID {
        let context = KeepTalkingContext(id: contextID)
        let preview = String(prompt.prefix(120))
        let preparedAttachmentsResult: Result<[KeepTalkingPreparedAttachment], KeepTalkingQueuedPromptPreparationError>
        do {
            preparedAttachmentsResult = .success(
                try await KeepTalkingMessagingActuator.prepareLocalAttachments(attachments)(kt)
            )
        } catch {
            preparedAttachmentsResult = .failure(
                KeepTalkingQueuedPromptPreparationError(message: error.localizedDescription)
            )
        }

        let agentTurnID = UUID()

        let runAIClosure: @Sendable () async throws -> Void = {
            [weak client = kt.client, preparedAttachmentsResult] in
            try Task.checkCancellation()
            let preparedAttachments = try preparedAttachmentsResult.get()
            try Task.checkCancellation()
            guard let client else { throw KeepTalkingClientError.clientDisconnected }

            try await withKeepTalkingClient(client.context) { kt in
                _ = try await runAgentTurn(
                    kt,
                    prompt: prompt,
                    in: context,
                    agent: agent,
                    roleName: roleName,
                    preparedPromptAttachments: preparedAttachments,
                    agentTurnID: agentTurnID
                )
            }
        }

        let work: @Sendable () async throws -> Void = {
            [weak client = kt.client, preparedAttachmentsResult] in
            try Task.checkCancellation()
            let preparedAttachments = try preparedAttachmentsResult.get()
            try Task.checkCancellation()
            guard let client else { throw KeepTalkingClientError.clientDisconnected }

            try await withKeepTalkingClient(client.context) { kt in
                try await KeepTalkingMessagingActuator.persistAndBroadcastMessage(
                    prompt,
                    preparedAttachments: preparedAttachments,
                    in: context,
                    agentTurnID: agentTurnID
                )(kt)
                try await runAIClosure()
            }
        }

        return await kt.agentCoordinator.enqueue(
            contextID: contextID,
            agentTurnID: agentTurnID,
            promptPreview: preview,
            work: work,
            retryWork: runAIClosure,
            onCompleted: { [weak client = kt.client, agentRunCompletions = kt.signals.agentRunCompletions] error in
                if let client {
                    if let error {
                        let errorMessage = error.localizedDescription
                        client.trackBackgroundTask {
                            guard !Task.isCancelled else { return }

                            await publishAgentRunFailure(
                                contextID: contextID,
                                agentTurnID: agentTurnID,
                                roleName: roleName,
                                model: agent.main.model,
                                message: errorMessage
                            )(kt)
                        }
                    }
                    client.trackBackgroundTask {
                        guard !Task.isCancelled else { return }

                        await cancelStaleContinuations(
                            agentTurnID: agentTurnID,
                            in: contextID
                        )(kt)
                    }
                }
                agentRunCompletions.send(
                    .init(contextID: contextID, errorDescription: error?.localizedDescription)
                )
            }
        )
    }

    @KeepTalkingOperation(.public)
    private static func cancelAgentRun(
        _ kt: KeepTalkingClientContext,
        _ runID: UUID
    ) {
        let coordinator = kt.agentCoordinator
        kt.client.trackBackgroundTask { [coordinator] in
            let snapshot = await coordinator.currentSnapshots.first { $0.id == runID }
            await coordinator.cancel(runID: runID)
            guard !Task.isCancelled, let snapshot else { return }

            await publishAgentRunCancellation(
                contextID: snapshot.contextID,
                agentTurnID: snapshot.agentTurnID
            )(kt)
        }
    }

    @KeepTalkingOperation(.public)
    private static func retryAgentRun(
        _ kt: KeepTalkingClientContext,
        _ runID: UUID
    ) {
        let coordinator = kt.agentCoordinator
        Task { await coordinator.retry(runID: runID) }
    }

    @KeepTalkingOperation(.public)
    private static func dismissAgentRun(
        _ kt: KeepTalkingClientContext,
        _ runID: UUID
    ) {
        let coordinator = kt.agentCoordinator
        Task { await coordinator.dismiss(runID: runID) }
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func runDequeuedAIPrompt(
        _ kt: KeepTalkingClientContext,
        _ prompt: String,
        attachments: [KeepTalkingLocalAttachmentInput] = [],
        in contextID: UUID,
        agent: KeepTalkingAgentConfiguration,
        roleName: String = "ai",
        sendPromptMessage: Bool = true,
        promptType: KeepTalkingContextMessage.MessageType = .message,
        agentTurnID: UUID = UUID(),
        onPromptMessageSent: (@Sendable () async -> Void)? = nil,
        checkpoint: AIAgentCheckpoint? = nil,
        onCheckpoint: (@Sendable (AIAgentCheckpoint) async throws -> Void)? = nil
    ) async throws -> String {
        let context = KeepTalkingContext(id: contextID)
        let preparedAttachments = try await KeepTalkingMessagingActuator.prepareLocalAttachments(
            attachments
        )(kt)
        try Task.checkCancellation()
        if sendPromptMessage {
            try await KeepTalkingMessagingActuator.persistAndBroadcastMessage(
                prompt,
                preparedAttachments: preparedAttachments,
                in: context,
                type: promptType,
                agentTurnID: agentTurnID
            )(kt)
            await onPromptMessageSent?()
        }
        try Task.checkCancellation()
        let result = try await runAgentTurn(
            kt,
            prompt: prompt,
            in: context,
            agent: agent,
            roleName: roleName,
            preparedPromptAttachments: preparedAttachments,
            agentTurnID: agentTurnID,
            checkpoint: checkpoint,
            onCheckpoint: onCheckpoint
        )
        await cancelStaleContinuations(agentTurnID: agentTurnID, in: contextID)(kt)

        return result
    }

    // MARK: - Direct execution (CLI / internal)

    @KeepTalkingOperation(.public)
    private static func runAI(
        _ kt: KeepTalkingClientContext,
        prompt: String,
        in context: KeepTalkingContext,
        agent: KeepTalkingAgentConfiguration? = nil,
        roleName: String = "ai",
        currentPromptAttachments: [KeepTalkingLocalAttachmentInput] = []
    ) async throws -> String {
        let resolvedAgent: KeepTalkingAgentConfiguration
        if let agent {
            resolvedAgent = agent
        } else {
            resolvedAgent = try await resolveAgentConfiguration(
                .init(contextID: try context.requireID(), purpose: .conversation)
            )(kt)
        }
        let preparedPromptAttachments = try await KeepTalkingMessagingActuator.prepareLocalAttachments(
            currentPromptAttachments
        )(kt)

        return try await runAgentTurn(
            kt,
            prompt: prompt,
            in: context,
            agent: resolvedAgent,
            roleName: roleName,
            preparedPromptAttachments: preparedPromptAttachments
        )
    }

    private static func runAgentTurn(
        _ kt: KeepTalkingClientContext,
        prompt: String,
        in context: KeepTalkingContext,
        agent: KeepTalkingAgentConfiguration,
        roleName: String,
        preparedPromptAttachments: [KeepTalkingPreparedAttachment],
        agentTurnID: UUID = UUID(),
        checkpoint: AIAgentCheckpoint? = nil,
        onCheckpoint: ((AIAgentCheckpoint) async throws -> Void)? = nil
    ) async throws -> String {
        let aiConnector = agent.main.connector
        let model = agent.main.model
        let actConnector = agent.act.connector

        await ensureMCPToolChangeObserverInstalled()(kt)

        let modelProfile = agent.main.profile
        let modelTakesTools = modelProfile?.supportsToolCalling ?? true
        let modelTakesAttachments = modelProfile?.supportsAttachments ?? true
        let modelTakesImages = modelProfile?.acceptsImages ?? true
        if let modelProfile {
            kt.onLog?(
                "[ai] model \(model): tools=\(modelTakesTools) attachments=\(modelTakesAttachments) images=\(modelTakesImages) window=\(modelProfile.contextWindow.map(String.init) ?? "?")"
            )
        }

        let persistedContext = try await KeepTalkingContextActuator.requireContext(
            try context.requireID()
        )(kt.localStore.database)

        let taggedPromptMessageID: UUID? = try? await KeepTalkingContextMessage
            .query(on: kt.localStore.database)
            .filter(\.$context.$id == (try persistedContext.requireID()))
            .filter(\.$agentTurnID, .equal, agentTurnID)
            .sort(\.$timestamp, .ascending)
            .first()?.id
        let latestMessageID: UUID? = try? await KeepTalkingContextMessage
            .query(on: kt.localStore.database)
            .filter(\.$context.$id == (try persistedContext.requireID()))
            .sort(\.$timestamp, .descending)
            .first()?.id
        let promptMessageID = taggedPromptMessageID ?? latestMessageID

        let runtimeCatalog = try await resolveActionRuntimeCatalog(in: persistedContext)(kt)
        kt.onLog?(
            "[ai] catalog has \(runtimeCatalog.catalog.definitions.count) tool proxy definition(s)"
        )

        let allTools = registeredTools(
            runtimeCatalog: runtimeCatalog,
            supportsToolCalling: modelTakesTools
        )(kt)
        let skillNameByActionID = skillNamesByActionID(
            routesByFunctionName: runtimeCatalog.routesByFunctionName
        )
        let aliasLookup = try await KeepTalkingNodesActuator.aliasLookup()(kt.localStore.database)
            .scoped(to: try persistedContext.requireID())
        let hasCurrentPromptAttachments =
            !preparedPromptAttachments.isEmpty && modelTakesAttachments
        let allowAutomaticToolUse = shouldAllowAutomaticToolUse(
            prompt: prompt,
            hasCurrentPromptAttachments: hasCurrentPromptAttachments
        )
        let userMessage = try await currentPromptUserMessage(
            prompt: prompt,
            attachments: preparedPromptAttachments,
            includeAttachmentContents: modelTakesAttachments
        )(kt)

        logInjectedAITools(
            kt,
            runtimeCatalog: runtimeCatalog,
            allCompletionTools: allTools,
            context: persistedContext,
            model: model
        )

        let currentDate = KeepTalkingEnvironmentContext.localDateTimeDescription()
        let platform = KeepTalkingEnvironmentContext.platform

        let effectiveEffort =
            modelProfile.map { $0.resolvedEffort(agent.reasoningEffort) } ?? agent.reasoningEffort
        let turnConfiguration = AITurnConfiguration(
            reasoning: effectiveEffort.map { AIReasoning(effort: $0) }
        )

        let assistantPublisher: AIOrchestrator.AssistantPublisher = { [weak client = kt.client] payload in
            guard let client else { throw KeepTalkingClientError.clientDisconnected }
            let (assistantText, messageType, speaker) = payload
            try await KeepTalkingMessagingActuator.send(
                assistantText,
                in: persistedContext,
                sender: .autonomous(
                    name: speaker ?? roleName,
                    node: client.config.node,
                    model: speaker == nil ? model : nil
                ),
                type: messageType,
                agentTurnID: agentTurnID,
                emitLocalEnvelope: true
            )(client.context)
        }

        let toolHintPublisher: AIOrchestrator.ToolHintPublisher = { name, messageType, parameters in
            var sealedType = messageType
            if case .intermediate(let hint, let targetNodeID, let actionID, let actionName, _) =
                messageType,
                let parameters,
                !parameters.isEmpty
            {
                sealedType = .intermediate(
                    hint: hint,
                    targetNodeID: targetNodeID,
                    actionID: actionID,
                    actionName: actionName,
                    sealedParameters: await KeepTalkingActionsActuator.sealCallParameters(
                        parameters,
                        for: targetNodeID
                    )(kt)
                )
            }
            try await assistantPublisher((name, sealedType, nil))
        }

        let actAgent = AIOrchestrator.ACTAgent(
            canHandle: { $0.name == runActionToolFunctionName },
            execute: { toolCalls, _ in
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
                                context: persistedContext,
                                actConnector: actConnector,
                                actModel: agent.act.model,
                                publisher: toolHintPublisher,
                                agentTurnID: agentTurnID,
                                assistantPublisher: assistantPublisher,
                                toolHintPublisher: toolHintPublisher
                            )(kt)
                        )
                    )
                }
                return executions
            }
        )

        let workspaces = await KeepTalkingWorkspaceActuator.workspaceSections()(kt)
        let turn = OrchestrationTurn(
            agent: agent,
            prompt: prompt,
            userMessage: userMessage,
            promptMessageID: promptMessageID,
            agentTurnID: agentTurnID,
            resumingCheckpoint: checkpoint != nil,
            tools: allTools,
            turnConfiguration: turnConfiguration,
            actionStubs: runtimeCatalog.actionStubs,
            remoteActionCreationActions: runtimeCatalog.remoteActionCreationActions,
            aliasLookup: aliasLookup,
            hasCurrentPromptAttachments: hasCurrentPromptAttachments,
            allowAutomaticToolUse: allowAutomaticToolUse,
            currentDate: currentDate,
            platform: platform,
            workspaces: workspaces
        )
        return try await withOrchestrationTranscript(
            kt,
            persistedContext,
            providerProfile: modelProfile,
            alternativeStrategy: agent.orchestrationStrategy,
            turn: turn
        ) { transcript in
            let orchestrator = AIOrchestrator(
                dependencies: .init(
                    aiConnector: aiConnector,
                    turnRunner: {
                        [weak client = kt.client, aiConnector, role = transcript.role]
                        messages, tools, model, toolChoice, stage, configuration, nativeExecutor in
                        let messages =
                            modelTakesImages
                            ? messages
                            : messages.map {
                                $0.replacingImageParts(with: unreadableImagePlaceholder)
                            }
                        var configuration = configuration ?? AITurnConfiguration()
                        if configuration.telemetry == nil {
                            configuration.telemetry = AITurnTelemetry(
                                role: role,
                                agentTurnID: agentTurnID
                            )
                        }
                        let result = try await aiConnector.completeTurn(
                            messages: messages,
                            tools: tools,
                            model: model,
                            toolChoice: toolChoice,
                            stage: stage,
                            configuration: configuration,
                            toolExecutor: nativeExecutor
                        )
                        if let usage = result.usage {
                            client?.onLog?(
                                "[ai.usage] turn=\(agentTurnID.uuidString.prefix(8)) role=\(configuration.telemetry?.role.rawValue ?? "main") \(usage.logDescription)"
                            )
                        }
                        return result
                    },
                    assistantMessageBuilder: { turn in
                        assistantMessage(from: turn)
                    },
                    toolExecutor: { toolCalls in
                        try await executeAgentToolCalls(
                            toolCalls,
                            runtimeCatalog: runtimeCatalog,
                            promptMessageID: promptMessageID,
                            context: persistedContext,
                            agentTurnID: agentTurnID,
                            agentIntention: prompt,
                            assistantPublisher: assistantPublisher,
                            toolHintPublisher: toolHintPublisher,
                            threadSearch: transcript.search
                        )(kt)
                    },
                    toolTranscriptAdapter: { executions in

                        return await KeepTalkingIOManager(client: kt.client)
                            .transcriptMessagesForProducedResources(from: executions, context: persistedContext)
                    },
                    actAgent: actAgent,
                    assistantPublisher: assistantPublisher,
                    toolHintPublisher: toolHintPublisher,
                    toolNameResolver: { toolCall in
                        publishedToolName(
                            for: toolCall,
                            runtimeCatalog: runtimeCatalog,
                            skillNameByActionID: skillNameByActionID,
                            aliasLookup: aliasLookup
                        )
                    },
                    toolHintResolver: { toolCall, stage in
                        guard var ctx = publishedToolHint(for: toolCall, stage: stage) else {
                            return nil
                        }
                        if let actionID = ctx.actionID,
                            let stub = runtimeCatalog.actionStubs.first(where: {
                                $0.actionID == actionID
                            })
                        {
                            ctx = .init(
                                hint: ctx.hint,
                                targetNodeID: ctx.targetNodeID ?? stub.ownerNodeID,
                                actionID: ctx.actionID,
                                actionName: stub.name,
                                parameters: ctx.parameters
                            )
                        }
                        return ctx
                    }
                ),
                configuration: .init(maxTurns: maxAgentTurns)
            )

            return try await orchestrator.run(
                messages: transcript.messages,
                tools: allTools,
                model: model,
                toolChoice: .auto,
                turnConfiguration: transcript.turnConfiguration,
                checkpoint: checkpoint,
                onCheckpoint: onCheckpoint
            )
        }
    }
}
