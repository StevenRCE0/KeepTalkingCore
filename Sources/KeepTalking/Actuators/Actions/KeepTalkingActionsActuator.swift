import FluentKit
import Foundation
import MCP

/// Action catalog, authorization grants, remote/local execution, cancellation, and sealed call parameters domain.
public enum KeepTalkingActionsActuator {
    static let actionCallResultGraceSeconds: TimeInterval = 10
    static let actionCallResultPollSeconds: TimeInterval = 5
    static let actionCallAckTimeoutSeconds: TimeInterval = 4
    static let actionCallAckRetryLimit = 2

    @KeepTalkingOperation(.public)
    private static func deliveryNodeID(
        _ kt: KeepTalkingClientContext,
        forRemoteOwnerNodeID ownerNodeID: UUID
    ) async throws -> UUID {
        ownerNodeID
    }

    @KeepTalkingOperation(.public)
    private static func deliveryNodeID(
        _ kt: KeepTalkingClientContext,
        for action: KeepTalkingAction
    ) async throws -> UUID? {
        guard let ownerNodeID = action.$node.id else {
            return nil
        }

        return try await Self.deliveryNodeID(forRemoteOwnerNodeID: ownerNodeID)(kt)
    }

    @KeepTalkingOperation(.public)
    private static func isActionReachable(
        _ kt: KeepTalkingClientContext,
        _ action: KeepTalkingAction
    ) async -> Bool {
        guard let deliveryNodeID = try? await Self.deliveryNodeID(for: action)(kt) else {
            return false
        }
        if deliveryNodeID == kt.config.node {
            return true
        }

        return kt.client.isNodeOnline(deliveryNodeID)
    }

    /// Live MCP runtime health for a locally-owned action.
    @KeepTalkingOperation(.public)
    private static func mcpHealth(
        _ kt: KeepTalkingClientContext,
        for actionID: UUID
    ) async throws -> MCPActionHealth {
        await kt.mcpManager.actionHealth(actionID: actionID)
    }

    @KeepTalkingOperation
    private static func enqueueIncomingActionCallRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingActionCallRequest
    ) {
        guard request.targetNodeID == kt.config.node else {
            return
        }
        Task { [weak client = kt.client] in
            guard let client else { return }

            await withKeepTalkingClient(client.context) { kt in
                do {
                    try await handleIncomingActionCallRequest(request)(kt)
                } catch {
                    kt.onLog?(
                        "[action-call/request] failed request=\(request.id.uuidString.lowercased()) action=\(request.call.action.uuidString.lowercased()) error=\(error.localizedDescription)"
                    )
                }
            }
        }
    }

    @KeepTalkingOperation
    private static func executeActionCallRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingActionCallRequest,
        context: KeepTalkingContext?,
        approvedByContinuation: Bool = false,
        onAcknowledgement:
            (@Sendable (KeepTalkingRequestAckState, String?) async -> Void)? = nil,
        assistantPublisher: AIOrchestrator.AssistantPublisher? = nil,
        toolHintPublisher: AIOrchestrator.ToolHintPublisher? = nil
    ) async -> KeepTalkingActionCallResult {
        #if os(macOS)
        if request.call.action == KeepTalkingTransferActuator.stageFileActionID {
            if let onAcknowledgement {
                await onAcknowledgement(.accepted, "Staging file.")
            }

            return await KeepTalkingTransferActuator.handleStageFilePreflight(request)(kt)
        }
        #endif
        if request.call.action == cancelActionID {
            if let onAcknowledgement {
                await onAcknowledgement(.accepted, "Cancellation received.")
            }

            return handleIncomingCancelRequest(request)(kt)
        }

        return await withActionCallActivity(kt, for: request) {
            await performActionCallRequest(
                kt,
                request,
                context: context,
                approvedByContinuation: approvedByContinuation,
                onAcknowledgement: onAcknowledgement,
                assistantPublisher: assistantPublisher,
                toolHintPublisher: toolHintPublisher
            )
        }
    }

    private static func performActionCallRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingActionCallRequest,
        context: KeepTalkingContext?,
        approvedByContinuation: Bool,
        onAcknowledgement:
            (@Sendable (KeepTalkingRequestAckState, String?) async -> Void)?,
        assistantPublisher: AIOrchestrator.AssistantPublisher?,
        toolHintPublisher: AIOrchestrator.ToolHintPublisher?
    ) async -> KeepTalkingActionCallResult {
        let action: KeepTalkingAction
        let grant: KeepTalkingActionScope
        do {
            (action, grant) = try await prepareActionCallExecution(
                kt,
                request,
                context: context,
                approvedByContinuation: approvedByContinuation
            )
        } catch {
            if let onAcknowledgement {
                await onAcknowledgement(.rejected, error.localizedDescription)
            }
            return actionCallErrorResult(request, error: error)
        }

        await stampActionUse(kt, action)

        if let onAcknowledgement {
            await onAcknowledgement(.accepted, "Accepted by target node.")
        }

        do {
            let callResult: (content: [Tool.Content], isError: Bool?)
            var outputTransfers: [KeepTalkingOneTimeBlobRef]? = nil
            var producedResources: [KTResourceManifest.AgentResource] = []
            func absorb(_ delivered: KeepTalkingIOManager.DeliveredOutputs) {
                producedResources.append(contentsOf: delivered.resources)
                if !delivered.transfers.isEmpty {
                    outputTransfers = (outputTransfers ?? []) + delivered.transfers
                }
            }
            var elucidations: [String]? = nil
            switch action.payload {
                case .plugin:
                    #if os(macOS)
                    await KeepTalkingNodesActuator.refreshPluginInstanceDescriptorIfStale(action)(kt)
                    let (pluginOutput, produced) = try await KeepTalkingIOManager(client: kt.client)
                        .withActionRun(action: action, request: request, grant: grant) { run in
                            try await kt.companionLink.callActionDetailed(
                                action: action,
                                call: request.call,
                                scope: grant,
                                node: kt.config.node,
                                callerNodeID: request.callerNodeID,
                                contextID: request.contextID,
                                manifest: run.manifest,
                                runDirectory: run.workspaceDirectory,
                                actTurn: { [weak client = kt.client] turn, call in
                                    guard let client else { throw KTPPHostError.companionUnavailable }

                                    return try await withKeepTalkingClient(client.context) { kt in
                                        try await KeepTalkingNodesActuator.performPluginACTTurn(turn, boundTo: call)(kt)
                                    }
                                }
                            )
                        }
                    callResult = (content: pluginOutput.content, isError: pluginOutput.isError)
                    if !pluginOutput.elucidations.isEmpty {
                        elucidations = pluginOutput.elucidations
                    }
                    absorb(produced)
                    #else
                    callResult = (content: [], isError: true)
                    #endif
                case .mcpBundle:
                    callResult = try await kt.mcpManager.callAction(
                        action: action,
                        call: request.call,
                        scope: grant
                    )
                case .skill:
                    #if os(macOS)
                    let agent = try await KeepTalkingOrchestrationActuator.resolveAgentConfiguration(
                        .init(
                            contextID: request.contextID,
                            purpose: .delegatedAction(callerNodeID: request.callerNodeID)
                        )
                    )(kt)
                    let (skillResult, produced) = try await KeepTalkingIOManager(client: kt.client)
                        .withActionRun(action: action, request: request, grant: grant) { run in
                            try await kt.skillManager.callAction(
                                action: action,
                                call: request.call,
                                sandboxPolicy: run.sandboxPolicy,
                                connector: agent.act.connector,
                                model: agent.act.model,
                                attachmentsDir: run.attachmentsDir,
                                manifest: run.manifest,
                                workspaceDirectory: run.workspaceDirectory
                            )
                        }
                    callResult = skillResult
                    absorb(produced)
                    #else
                    callResult = (content: [], isError: true)
                    #endif
                case .primitive:
                    var call = request.call
                    call.metadata.fields["caller_id"] = .string(
                        request.callerNodeID.uuidString.lowercased()
                    )
                    let primitiveResult = try await KeepTalkingIOManager(client: kt.client)
                        .withPrimitiveRun(action: action, request: request) { manifest in
                            try await kt.primitiveActionManager.callAction(
                                action: action,
                                call: call,
                                scope: grant,
                                manifest: manifest
                            )
                        }
                    callResult = (
                        content: primitiveResult.content, isError: primitiveResult.isError
                    )
                    if !primitiveResult.outputFiles.isEmpty {
                        let persistence = request.call.outputHandles?.first?.persistence ?? .otb
                        let delivered = await KeepTalkingIOManager(client: kt.client)
                            .deliverProducedOutputFiles(
                                primitiveResult.outputFiles,
                                persistence: persistence,
                                in: request.contextID,
                                to: request.callerNodeID
                            )
                        absorb(delivered)
                        kt.onLog?(
                            "[io/primitive-output] action=\(request.call.action.uuidString.prefix(8)) files=\(primitiveResult.outputFiles.count) persistence=\(persistence.rawValue) produced=\(delivered.resources.count)"
                        )
                    }
                case .filesystem:
                    let isLocalExecution = request.callerNodeID == kt.config.node
                    let inputStagingDir = URL(
                        fileURLWithPath: NSTemporaryDirectory(),
                        isDirectory: true
                    ).appendingPathComponent(
                        "kt-otb-fsin-\(request.id.uuidString.lowercased())",
                        isDirectory: true
                    )
                    defer { try? FileManager.default.removeItem(at: inputStagingDir) }
                    var inputFiles: [URL] = []
                    let fsOp = KeepTalkingTransferActuator.filesystemOpAndArguments(request.call).op
                    if fsOp == KeepTalkingFilesystemOperation.putFile.rawValue {
                        for ref in request.call.inputTransfers ?? [] {
                            inputFiles.append(
                                try await KeepTalkingTransferActuator.materializeOneTimeBlob(
                                    ref,
                                    from: request.callerNodeID,
                                    into: inputStagingDir
                                )(kt.context)
                            )
                        }
                    }
                    let fsResult = try await kt.filesystemActionManager.callAction(
                        action: action,
                        call: request.call,
                        scope: grant,
                        contextID: request.contextID,
                        callerNodeID: request.callerNodeID,
                        isLocalExecution: isLocalExecution,
                        inputFiles: inputFiles
                    )
                    callResult = (content: fsResult.content, isError: fsResult.isError)
                    outputTransfers =
                        fsResult.outputTransfers.isEmpty ? nil : fsResult.outputTransfers
                    if !fsResult.producedFiles.isEmpty {
                        let persistence = request.call.outputHandles?.first?.persistence ?? .otb
                        let delivered = await KeepTalkingIOManager(client: kt.client)
                            .deliverProducedOutputFiles(
                                fsResult.producedFiles,
                                persistence: persistence,
                                in: request.contextID,
                                to: request.callerNodeID
                            )
                        absorb(delivered)
                        kt.onLog?(
                            "[io/filesystem-output] action=\(request.call.action.uuidString.prefix(8)) files=\(fsResult.producedFiles.count) persistence=\(persistence.rawValue) produced=\(delivered.resources.count)"
                        )
                    }
                case .semanticRetrieval:
                    callResult = try await kt.semanticRetrievalActionManager.callAction(
                        action: action,
                        call: request.call,
                        contextID: request.contextID
                    )
                case .actionCreation:
                    callResult = await KeepTalkingOrchestrationActuator.executeActionCreationActionCall(
                        action: action,
                        request: request
                    )(kt)
                case .acp:
                    #if os(macOS)
                    let agentName = action.actionLabel
                    let acpActionID = action.id
                    var onACPUpdate: (@Sendable (KeepTalkingACPUpdate) async -> Void)?
                    if assistantPublisher != nil || toolHintPublisher != nil {
                        onACPUpdate = { update in
                            switch update.kind {
                                case .toolCall, .toolFailure:
                                    try? await toolHintPublisher?(
                                        agentName,
                                        .intermediate(
                                            hint: update.text,
                                            targetNodeID: nil,
                                            actionID: acpActionID,
                                            actionName: agentName
                                        ),
                                        update.parameters.isEmpty ? nil : update.parameters
                                    )
                                case .thought, .plan:
                                    try? await assistantPublisher?(
                                        (update.text, .message, agentName)
                                    )
                            }
                        }
                    }
                    callResult = try await kt.acpManager.callAction(
                        action: action,
                        call: request.call,
                        scope: grant,
                        callerIsRemote: request.callerNodeID != kt.config.node,
                        onUpdate: onACPUpdate
                    )
                    #else
                    callResult = (content: [], isError: true)
                    #endif
            }
            let content = callResult.content.clippedText(
                toUTF8Bytes: ToolOutputBudget.toolCallBytes
            )

            let actionID = request.call.action.uuidString.lowercased()
            let source = {
                switch action.payload {
                    case .mcpBundle: return "mcp"
                    case .skill: return "skill"
                    case .primitive: return "primitive"
                    case .filesystem: return "filesystem"
                    case .semanticRetrieval: return "semantic_retrieval"
                    case .actionCreation: return "action_creation"
                    case .acp: return "acp"
                    case .plugin: return "plugin"
                }
            }()
            let rendered = content.map { renderToolContentForDebug($0) }.joined(separator: " | ")
            let loggedContent =
                source == "skill"
                ? "<skill-result-redacted>"
                : truncatedActionCallDebug(rendered)
            kt.onLog?(
                "[action-call/result] action=\(actionID) source=\(source) is_error=\(callResult.isError ?? false) content=\(loggedContent)"
            )

            return KeepTalkingActionCallResult(
                requestID: request.id,
                contextID: request.contextID,
                callerNodeID: request.callerNodeID,
                targetNodeID: request.targetNodeID,
                actionID: request.call.action,
                content: content,
                isError: callResult.isError ?? false,
                errorMessage: nil,
                outputTransfers: outputTransfers,
                producedResources: producedResources.isEmpty ? nil : producedResources,
                elucidations: elucidations
            )
        } catch {
            return actionCallErrorResult(request, error: error)
        }
    }

    private static func stampActionUse(
        _ kt: KeepTalkingClientContext,
        _ action: KeepTalkingAction
    ) async {
        action.lastUsed = .now
        do {
            try await action.save(on: kt.localStore.database)
        } catch {
            kt.onLog?(
                "[action-call/last-used] stamp failed action=\(action.id?.uuidString.lowercased() ?? "?") error=\(error.localizedDescription)"
            )
        }
    }

    private static func prepareActionCallExecution(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingActionCallRequest,
        context: KeepTalkingContext?,
        approvedByContinuation: Bool = false
    ) async throws -> (KeepTalkingAction, KeepTalkingActionScope) {
        let action = try await resolveLocalActionForExecution(
            actionID: request.call.action
        )(kt)
        let callerNode = try await KeepTalkingNode.findOrCreate(
            request.callerNodeID,
            on: kt.localStore.database
        )

        if action.disabled == true {
            throw KeepTalkingClientError.actionCallNotAuthorized(
                action: request.call.action,
                caller: request.callerNodeID,
                context: request.contextID
            )
        }

        guard
            let grant = try await KeepTalkingActionsActuator.allowedActionScope(
                node: callerNode,
                action: action,
                context: context
            )(kt.database)
        else {
            throw KeepTalkingClientError.actionCallNotAuthorized(
                action: request.call.action,
                caller: request.callerNodeID,
                context: request.contextID
            )
        }

        if grant.isDenied {
            throw KeepTalkingClientError.actionCallNotAuthorized(
                action: request.call.action,
                caller: request.callerNodeID,
                context: request.contextID
            )
        }

        if action.blockingAuthorisation == true, !approvedByContinuation {
            guard let context, let actionApprovalHandler = kt.actionApprovalHandler else {
                throw KeepTalkingClientError.actionCallNotAuthorized(
                    action: request.call.action,
                    caller: request.callerNodeID,
                    context: request.contextID
                )
            }
            let approved = await actionApprovalHandler(request, action, context)
            guard approved else {
                throw KeepTalkingClientError.actionCallNotAuthorized(
                    action: request.call.action,
                    caller: request.callerNodeID,
                    context: request.contextID
                )
            }
        }

        return (action, grant)
    }
}
