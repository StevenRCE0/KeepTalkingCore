import FluentKit
import Foundation
import MCP

extension KeepTalkingActionsActuator {
    @KeepTalkingOperation
    private static func handleIncomingActionCallRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingActionCallRequest
    ) async throws {
        let requestID = request.id.uuidString.lowercased()
        let actionID = request.call.action.uuidString.lowercased()

        guard request.callerNodeID != kt.config.node else {
            kt.onLog?(
                "[action-call/request] refused request=\(requestID) action=\(actionID): caller claims this node's own identity"
            )

            return
        }

        await sendActionCallAcknowledgementBestEffort(
            kt,
            request,
            state: .received,
            message: "Received by target node."
        )

        if request.call.action == cancelActionID {
            let cancelResult = handleIncomingCancelRequest(request)(kt)
            try await sendIncomingActionCallResult(
                kt,
                cancelResult,
                requestID: requestID,
                actionID: actionID
            )

            return
        }

        let decision = kt.actionCallCoordinator.beginOrJoinIncoming(request: request) {
            Task<KeepTalkingActionCallResult, Never> { [weak client = kt.client] in
                guard let client else {
                    return actionCallErrorResult(
                        request,
                        error: KeepTalkingClientError.actionCallTimeout(request.id)
                    )
                }

                return await withKeepTalkingClient(client.context) { kt in
                    do {
                        let context = try await KeepTalkingContextActuator.requireContext(
                            request.contextID
                        )(kt.database)
                        let execute: @Sendable () async -> KeepTalkingActionCallResult = { [weak client = kt.client] in
                            guard let client else {
                                return actionCallErrorResult(
                                    request,
                                    error: KeepTalkingClientError.actionCallTimeout(request.id)
                                )
                            }

                            return await withKeepTalkingClient(client.context) { kt in
                                await executeActionCallRequest(
                                    request,
                                    context: context,
                                    onAcknowledgement: { [weak client = kt.client] state, message in
                                        guard let client else { return }

                                        await sendActionCallAcknowledgementBestEffort(
                                            client.context,
                                            request,
                                            state: state,
                                            message: message
                                        )
                                    }
                                )(kt)
                            }
                        }
                        if request.callerNodeID != kt.config.node,
                            await isSkillAction(kt, request.call.action)
                        {
                            do {
                                return try await kt.delegationCoordinator.runDelegatedSync(
                                    contextID: request.contextID,
                                    label: "delegated action \(actionID)",
                                    work: execute
                                )
                            } catch is CancellationError {
                                return actionCallCancelledResult(request)
                            }
                        }

                        return await execute()
                    } catch {
                        await sendActionCallAcknowledgementBestEffort(
                            kt,
                            request,
                            state: .rejected,
                            message: error.localizedDescription
                        )

                        return actionCallErrorResult(request, error: error)
                    }
                }
            }
        }

        switch decision {
            case .cancelledBeforeArrival:
                kt.onLog?(
                    "[action-call/cancel] request=\(requestID) cancelled before arrival; short-circuiting"
                )
                let cancelled = actionCallCancelledResult(request)
                finalizeIncomingActionCall(kt, requestID: request.id, result: cancelled)
                try await sendIncomingActionCallResult(
                    kt,
                    cancelled,
                    requestID: requestID,
                    actionID: actionID
                )
            case .cached(let cachedResult):
                kt.onLog?(
                    "[action-call/request] duplicate completed request=\(requestID) action=\(actionID) resending cached result"
                )
                try await sendIncomingActionCallResult(
                    kt,
                    cachedResult,
                    requestID: requestID,
                    actionID: actionID
                )
            case .join(let existingTask):
                kt.onLog?(
                    "[action-call/request] duplicate in-flight request=\(requestID) action=\(actionID) joining existing execution"
                )
                await sendActionCallAcknowledgementBestEffort(
                    kt,
                    request,
                    state: .accepted,
                    message: "Request is already running on target node."
                )
                let result = await existingTask.value
                try await sendIncomingActionCallResult(
                    kt,
                    result,
                    requestID: requestID,
                    actionID: actionID
                )
            case .started(let createdTask):
                kt.onLog?(
                    "[action-call/request] handling request=\(requestID) action=\(actionID) caller=\(request.callerNodeID.uuidString.lowercased()) context=\(request.contextID.uuidString.lowercased())"
                )
                let result = await createdTask.value
                finalizeIncomingActionCall(kt, requestID: request.id, result: result)
                try await sendIncomingActionCallResult(
                    kt,
                    result,
                    requestID: requestID,
                    actionID: actionID
                )
                await runPrimitiveActionPostResultHookIfNeeded(
                    actionID: request.call.action,
                    call: request.call,
                    result: result
                )(kt)
        }
    }

    private static func isSkillAction(
        _ kt: KeepTalkingClientContext,
        _ actionID: UUID
    ) async -> Bool {
        guard
            let action = try? await KeepTalkingAction.find(
                actionID,
                on: kt.localStore.database
            ),
            case .skill = action.payload
        else { return false }
        return true
    }

    static func actionCallErrorResult(
        _ request: KeepTalkingActionCallRequest,
        error: Error
    ) -> KeepTalkingActionCallResult {
        KeepTalkingActionCallResult(
            requestID: request.id,
            contextID: request.contextID,
            callerNodeID: request.callerNodeID,
            targetNodeID: request.targetNodeID,
            actionID: request.call.action,
            content: [],
            isError: true,
            errorMessage: error.localizedDescription
        )
    }

    private static func sendIncomingActionCallResult(
        _ kt: KeepTalkingClientContext,
        _ result: KeepTalkingActionCallResult,
        requestID: String,
        actionID: String
    ) async throws {
        kt.onLog?(
            "[action-call/result] returning request=\(requestID) action=\(actionID) is_error=\(result.isError)"
        )

        try await KeepTalkingTransferActuator.sendTrustedEnvelope(
            result,
            cryptorSource: KeepTalkingCryptoActuator.trustedEnvelopeCryptorSource()(kt.context)
        )(kt.context)
    }

    private static func sendActionCallAcknowledgementBestEffort(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingActionCallRequest,
        state: KeepTalkingRequestAckState,
        message: String?
    ) async {
        let acknowledgement = KeepTalkingRequestAck(
            requestID: request.id,
            contextID: request.contextID,
            callerNodeID: request.callerNodeID,
            targetNodeID: request.targetNodeID,
            kind: .actionCall,
            state: state,
            actionID: request.call.action,
            message: message
        )
        let requestID = request.id.uuidString.lowercased()
        let actionID = request.call.action.uuidString.lowercased()
        let messageSuffix = acknowledgementLogMessageSuffix(message)
        kt.onLog?(
            "[action-call/ack] sending request=\(requestID) action=\(actionID) state=\(state.rawValue)\(messageSuffix)"
        )

        do {
            try await KeepTalkingTransferActuator.sendTrustedEnvelope(
                acknowledgement,
                cryptorSource: KeepTalkingCryptoActuator.trustedEnvelopeCryptorSource()(kt.context)
            )(kt.context)
        } catch {
            kt.onLog?(
                "[action-call/ack] failed request=\(requestID) action=\(actionID) state=\(state.rawValue) error=\(error.localizedDescription)"
            )
        }
    }

    @KeepTalkingOperation
    private static func handleIncomingRequestAck(
        _ kt: KeepTalkingClientContext,
        _ acknowledgement: KeepTalkingRequestAck
    ) {
        guard acknowledgement.kind == .actionCall else {
            return
        }
        let requestID = acknowledgement.requestID.uuidString.lowercased()
        let actionID = acknowledgement.actionID?.uuidString.lowercased() ?? ""
        kt.onLog?(
            "[action-call/ack] received request=\(requestID) action=\(actionID) state=\(acknowledgement.state.rawValue)\(acknowledgementLogMessageSuffix(acknowledgement.message))"
        )
        _ = resolvePendingActionCallAcknowledgement(acknowledgement)(kt)
    }

    private static func finalizeIncomingActionCall(
        _ kt: KeepTalkingClientContext,
        requestID: UUID,
        result: KeepTalkingActionCallResult
    ) {
        kt.actionCallCoordinator.finalizeIncoming(requestID: requestID, result: result)
    }

    @KeepTalkingOperation
    private static func dispatchActionCall(
        _ kt: KeepTalkingClientContext,
        actionOwner: UUID,
        call: KeepTalkingActionCall,
        context: KeepTalkingContext,
        agentTurnID: UUID? = nil,
        assistantPublisher: AIOrchestrator.AssistantPublisher? = nil,
        toolHintPublisher: AIOrchestrator.ToolHintPublisher? = nil
    ) async throws -> KeepTalkingActionCallResult {
        let deliveryNodeID = try await Self.deliveryNodeID(forRemoteOwnerNodeID: actionOwner)(kt)

        let request = KeepTalkingActionCallRequest(
            contextID: try context.requireID(),
            callerNodeID: kt.config.node,
            targetNodeID: deliveryNodeID,
            call: call
        )
        let requestID = request.id.uuidString.lowercased()
        let actionID = call.action.uuidString.lowercased()

        if deliveryNodeID == kt.config.node {
            kt.onLog?(
                "[action-call/request] executing locally request=\(requestID) action=\(actionID)"
            )
            let result = await executeActionCallRequest(
                request,
                context: context,
                assistantPublisher: assistantPublisher,
                toolHintPublisher: toolHintPublisher
            )(kt)
            await runPrimitiveActionPostResultHookIfNeeded(
                actionID: call.action,
                call: call,
                result: result
            )(kt)

            return result
        }

        return try await withActionCallActivity(kt, for: request) {
            try await KeepTalkingTransferActuator.withStagingResources(kt, for: request) { stagedRequest in
                try await dispatchRemoteActionCall(
                    kt,
                    actionOwner: actionOwner,
                    request: stagedRequest,
                    context: context,
                    agentTurnID: agentTurnID
                )
            }
        }
    }
}
