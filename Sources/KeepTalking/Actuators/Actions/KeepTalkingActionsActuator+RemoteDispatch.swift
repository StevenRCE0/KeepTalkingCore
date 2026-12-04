import FluentKit
import Foundation
import MCP

extension KeepTalkingActionsActuator {
    static func dispatchRemoteActionCall(
        _ kt: KeepTalkingClientContext,
        actionOwner: UUID,
        request: KeepTalkingActionCallRequest,
        context: KeepTalkingContext,
        agentTurnID: UUID?
    ) async throws -> KeepTalkingActionCallResult {
        let call = request.call
        let deliveryNodeID = request.targetNodeID
        let requestID = request.id.uuidString.lowercased()
        let actionID = call.action.uuidString.lowercased()

        if await shouldUseWakeAssistedDelivery(kt, for: call.action), let agentTurnID {
            return try await dispatchBlockingActionCallViaContinuation(
                kt,
                request: request,
                context: context,
                agentTurnID: agentTurnID
            )
        }

        kt.onLog?(
            "[action-call/request] dispatching remote request=\(requestID) action=\(actionID) owner=\(actionOwner.uuidString.lowercased()) target=\(deliveryNodeID.uuidString.lowercased()) context=\(request.contextID.uuidString.lowercased())"
        )

        try await sendRemoteActionCallRequest(request, deliveryDescription: "room")(kt)

        return try await withTaskCancellationHandler {
            try await waitForActionCallResult(
                requestID: request.id,
                targetNodeID: deliveryNodeID
            )(kt)
        } onCancel: { [weak client = kt.client] in
            client?.trackBackgroundTask { [weak client] in
                guard let client else { return }
                sendCancelFireAndForget(
                    requestID: request.id,
                    targetNodeID: deliveryNodeID,
                    contextID: request.contextID
                )(client.context)
            }
        }
    }

    static func withActionCallActivity(
        _ kt: KeepTalkingClientContext,
        for request: KeepTalkingActionCallRequest,
        operation: () async throws -> KeepTalkingActionCallResult
    ) async rethrows -> KeepTalkingActionCallResult {
        kt.signals.actionCallActivities.send(.init(request: request, phase: .began))
        do {
            let result = try await operation()
            kt.signals.actionCallActivities.send(
                .init(
                    request: request,
                    phase: .ended(result.isError ? .failure : .success)
                )
            )
            return result
        } catch {
            kt.signals.actionCallActivities.send(.init(request: request, phase: .ended(.failure)))
            throw error
        }
    }

    private static func dispatchBlockingActionCallViaContinuation(
        _ kt: KeepTalkingClientContext,
        request: KeepTalkingActionCallRequest,
        context: KeepTalkingContext,
        agentTurnID: UUID
    ) async throws -> KeepTalkingActionCallResult {
        let call = request.call
        let actionID = call.action.uuidString.lowercased()
        let targetNodeID = request.targetNodeID
        kt.onLog?(
            "[action-call/continuation] suspending agentTurnID=\(agentTurnID.uuidString.lowercased()) action=\(actionID) target=\(targetNodeID.uuidString.lowercased())"
        )

        let encryptedRequest = try await KeepTalkingCryptoActuator.encryptActionCallRequestEnvelope(
            request
        )(kt.context)

        let kind: String
        if let action = try? await KeepTalkingAction.find(call.action, on: kt.localStore.database) {
            kind =
                switch action.payload {
                    case .primitive(let b): b.action.rawValue
                    case .mcpBundle: "mcp"
                    case .skill: "skill"
                    case .filesystem: "filesystem"
                    case .semanticRetrieval: "semantic_retrieval"
                    case .actionCreation: "action_creation"
                    case .acp: "acp"
                    case .plugin: "plugin"
                }
        } else {
            kind = actionID
        }

        let selfNode = try await KeepTalkingNodesActuator.getCurrentNodeInstance()(kt)
        let selfNodeID = try selfNode.requireID()
        let sender = KeepTalkingContextMessage.Sender.node(node: selfNodeID)

        await KeepTalkingTransferActuator.sendActionWakeIfNeeded(
            actionOwner: targetNodeID,
            call: call,
            context: context
        )(kt.context)

        let continuationResult = try await KeepTalkingOrchestrationActuator.suspendAgentTurnForContinuation(
            agentTurnID: agentTurnID,
            toolCallID: request.id.uuidString.lowercased(),
            actionID: call.action,
            targetNodeID: targetNodeID,
            kind: kind,
            encryptedPayload: encryptedRequest.ciphertext,
            context: context,
            sender: sender
        )(kt.context)

        return KeepTalkingActionCallResult(
            requestID: request.id,
            contextID: request.contextID,
            callerNodeID: kt.config.node,
            targetNodeID: targetNodeID,
            actionID: call.action,
            content: continuationResult.content,
            isError: continuationResult.content.isEmpty,
            outputTransfers: continuationResult.outputTransfers,
            producedResources: continuationResult.producedResources
        )
    }

    @KeepTalkingOperation
    private static func sendRemoteActionCallRequest(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingActionCallRequest,
        deliveryDescription: String
    ) async throws {
        let requestID = request.id.uuidString.lowercased()
        let actionID = request.call.action.uuidString.lowercased()

        for attempt in 1...actionCallAckRetryLimit {
            kt.onLog?(
                "[action-call/request] sending request=\(requestID) action=\(actionID) attempt=\(attempt) delivery=\(deliveryDescription)"
            )
            try await KeepTalkingTransferActuator.sendTrustedEnvelope(
                request,
                cryptorSource: KeepTalkingCryptoActuator.trustedEnvelopeCryptorSource()(kt)
            )(kt)

            let acknowledgement = try await waitForActionCallAcknowledgement(
                requestID: request.id,
                timeoutSeconds: actionCallAckTimeoutSeconds
            )(kt)
            if acknowledgement != nil {
                return
            }
            if cachedReceivedActionCallResult(kt, for: request.id) != nil {
                kt.onLog?(
                    "[action-call/ack] missing request=\(requestID) action=\(actionID) but result already arrived"
                )

                return
            }
            guard attempt < actionCallAckRetryLimit else {
                kt.onLog?(
                    "[action-call/ack] missing request=\(requestID) action=\(actionID) after=\(Int(actionCallAckTimeoutSeconds))s"
                )

                return
            }

            kt.onLog?(
                "[action-call/ack] missing request=\(requestID) action=\(actionID) after=\(Int(actionCallAckTimeoutSeconds))s; retrying"
            )
        }
    }

    @KeepTalkingOperation
    private static func waitForActionCallAcknowledgement(
        _ kt: KeepTalkingClientContext,
        requestID: UUID,
        timeoutSeconds: TimeInterval
    ) async throws -> KeepTalkingRequestAck? {
        if let acknowledgement = consumeReceivedActionCallAcknowledgement(kt, for: requestID) {
            return acknowledgement
        }

        return try await withThrowingTaskGroup(of: KeepTalkingRequestAck?.self) { group in
            group.addTask { [weak client = kt.client] in
                guard let client else {
                    return nil
                }

                return try await withTaskCancellationHandler(
                    operation: {
                        try await withCheckedThrowingContinuation {
                            (continuation: CheckedContinuation<KeepTalkingRequestAck, Error>) in
                            client.actionCallCoordinator.registerAcknowledgementWaiter(
                                requestID: requestID,
                                continuation: continuation
                            )
                        }
                    },
                    onCancel: { [weak client = kt.client] in
                        guard let client else { return }

                        cancelPendingActionCallAcknowledgement(client.context, requestID: requestID)
                    }
                )
            }

            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))

                return nil
            }

            let first = try await group.next()
            group.cancelAll()

            return first ?? nil
        }
    }

    @KeepTalkingOperation
    private static func waitForActionCallResult(
        _ kt: KeepTalkingClientContext,
        requestID: UUID,
        targetNodeID: UUID
    ) async throws -> KeepTalkingActionCallResult {
        if let cachedResult = consumeReceivedActionCallResult(kt, for: requestID) {
            return cachedResult
        }

        return try await patientWait(
            label: "action-call result request=\(requestID.uuidString.lowercased())",
            graceSeconds: actionCallResultGraceSeconds,
            pollSeconds: actionCallResultPollSeconds,
            log: kt.onLog,
            isAlive: { [weak client = kt.client] in
                guard let client else { return false }
                if targetNodeID == client.config.node { return true }

                return client.isNodeOnline(targetNodeID)
            },
            onDeath: {
                KeepTalkingClientError.actionCallTargetOffline(
                    requestID: requestID,
                    targetNodeID: targetNodeID
                )
            }
        ) { [weak client = kt.client] in
            guard let client else {
                throw KeepTalkingClientError.clientDisconnected
            }

            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<KeepTalkingActionCallResult, Error>) in
                    client.actionCallCoordinator.registerResultWaiter(
                        requestID: requestID,
                        continuation: continuation
                    )
                }
            } onCancel: { [weak client = kt.client] in
                client?.actionCallCoordinator.failCall(requestID: requestID, error: CancellationError())
            }
        }
    }

    @KeepTalkingOperation
    private static func resolvePendingActionCall(
        _ kt: KeepTalkingClientContext,
        _ result: KeepTalkingActionCallResult
    ) -> Bool {

        return kt.actionCallCoordinator.resolveResult(result)
    }

    @KeepTalkingOperation
    private static func resolvePendingActionCallAcknowledgement(
        _ kt: KeepTalkingClientContext,
        _ acknowledgement: KeepTalkingRequestAck
    ) -> Bool {

        return kt.actionCallCoordinator.resolveAcknowledgement(acknowledgement)
    }

    private static func shouldUseWakeAssistedDelivery(
        _ kt: KeepTalkingClientContext,
        for actionID: UUID
    ) async -> Bool {
        guard
            let action = try? await KeepTalkingAction.query(on: kt.localStore.database)
                .filter(\.$id, .equal, actionID)
                .first()
        else {
            return false
        }
        if case .filesystem = action.payload { return false }

        return action.blockingAuthorisation == true
    }

    @KeepTalkingOperation
    private static func failPendingActionCall(
        _ kt: KeepTalkingClientContext,
        requestID: UUID,
        error: Error
    ) {
        kt.actionCallCoordinator.failCall(requestID: requestID, error: error)
    }

    @KeepTalkingOperation
    private static func failAllPendingActionCalls(
        _ kt: KeepTalkingClientContext,
        error: Error
    ) {
        kt.actionCallCoordinator.failAllPending(error: error)
    }

    private static func consumeReceivedActionCallAcknowledgement(
        _ kt: KeepTalkingClientContext,
        for requestID: UUID
    ) -> KeepTalkingRequestAck? {
        kt.actionCallCoordinator.consumeReceivedAcknowledgement(for: requestID)
    }

    private static func cancelPendingActionCallAcknowledgement(
        _ kt: KeepTalkingClientContext,
        requestID: UUID
    ) {
        kt.actionCallCoordinator.cancelPendingAcknowledgement(requestID: requestID)
    }

    private static func consumeReceivedActionCallResult(
        _ kt: KeepTalkingClientContext,
        for requestID: UUID
    ) -> KeepTalkingActionCallResult? {
        kt.actionCallCoordinator.consumeReceivedResult(for: requestID)
    }

    private static func cachedReceivedActionCallResult(
        _ kt: KeepTalkingClientContext,
        for requestID: UUID
    ) -> KeepTalkingActionCallResult? {
        kt.actionCallCoordinator.cachedReceivedResult(for: requestID)
    }

    static func acknowledgementLogMessageSuffix(_ message: String?) -> String {
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else {
            return ""
        }
        return " message=\(trimmed)"
    }

    @KeepTalkingOperation
    private static func runPrimitiveActionPostResultHookIfNeeded(
        _ kt: KeepTalkingClientContext,
        actionID: UUID,
        call: KeepTalkingActionCall,
        result: KeepTalkingActionCallResult
    ) async {
        guard
            !result.isError,
            let action = try? await resolveLocalActionForExecution(actionID: actionID)(kt),
            case .primitive(let primitive) = action.payload
        else {
            return
        }
        kt.primitiveActionPostResultHandler?(primitive, call)
    }
}
