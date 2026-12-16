import FluentKit
import Foundation
import MCP

/// The result ferried back through a continuation response.
struct KeepTalkingContinuationResult: Codable, Sendable {
    let content: [Tool.Content]
    let producedResources: [KTResourceManifest.AgentResource]?
    let outputTransfers: [KeepTalkingOneTimeBlobRef]?
}

/// Emitted the moment an agent turn suspends to wait on an out-of-band continuation.
public struct KeepTalkingAgentTurnSuspension: Sendable {
    public let agentTurnID: UUID
    public let agentStepID: UUID
    public let contextID: UUID
    public let kind: String
    public let targetNodeID: UUID

    public init(
        agentTurnID: UUID,
        agentStepID: UUID,
        contextID: UUID,
        kind: String,
        targetNodeID: UUID
    ) {
        self.agentTurnID = agentTurnID
        self.agentStepID = agentStepID
        self.contextID = contextID
        self.kind = kind
        self.targetNodeID = targetNodeID
    }
}

extension KeepTalkingOrchestrationActuator {
    // MARK: - Incoming (A receives response from B)

    @KeepTalkingOperation
    private static func handleIncomingAgentTurnContinuationResponse(
        _ kt: KeepTalkingClient,
        _ response: KeepTalkingAgentTurnContinuationResponse
    ) async {
        guard response.originNodeID == kt.config.node else { return }
        kt.onLog?(
            "[continuation] received agentTurnID=\(response.agentTurnID.uuidString.lowercased()) state=\(response.state.rawValue) responder=\(response.responderNodeID.uuidString.lowercased())"
        )
        await updateContinuationMessageState(
            kt,
            continuationMessageID: response.continuationMessageID,
            state: response.state
        )
        await kt.agentCoordinator.deliverContinuationResponse(response)
    }

    private static func updateContinuationMessageState(
        _ kt: KeepTalkingClient,
        continuationMessageID: UUID,
        state: KeepTalkingContextMessage.AgentTurnContinuationState,
        tellRoom: Bool = false
    ) async {
        guard
            let message = try? await KeepTalkingContextMessage.query(on: kt.database)
                .filter(\.$id, .equal, continuationMessageID)
                .first(),
            case .agentTurnContinuation(
                let toolCallID, let actionID, let targetNodeID, let kind, let encryptedPayload, _
            ) = message.type
        else { return }
        message.type = .agentTurnContinuation(
            toolCallID: toolCallID,
            actionID: actionID,
            targetNodeID: targetNodeID,
            kind: kind,
            encryptedPayload: encryptedPayload,
            state: state
        )
        try? await message.save(on: kt.database)
        await KeepTalkingExecutionQueueActuator.follow(card: message)(kt)
        kt.signals.envelopes.send(message)
        if tellRoom { try? KeepTalkingTransferActuator.sendEnvelope(message)(kt) }
    }

    // MARK: - Stale continuation invalidation

    private static func isAgentTurnLive(_ kt: KeepTalkingClient, _ agentTurnID: UUID, card: UUID?) async -> Bool {
        if let card, await kt.agentCoordinator.isWaiting(on: card) { return true }
        let rows = try? await KeepTalkingAIQueueEntry.query(on: kt.database)
            .filter(\.$agentTurnID == agentTurnID)
            .filter(\.$state ~~ [.running, .parked])
            .count()
        return rows != 0
    }

    @KeepTalkingOperation
    private static func cancelStaleContinuations(
        _ kt: KeepTalkingClient,
        agentTurnID: UUID,
        in contextID: UUID
    ) async {
        guard
            let messages = try? await KeepTalkingContextMessage.query(
                on: kt.database
            )
            .filter(\.$agentTurnID, .equal, agentTurnID)
            .all()
        else { return }

        for message in messages {
            guard message.$context.id == contextID else { continue }
            guard
                case .agentTurnContinuation(
                    let toolCallID, let actionID, let targetNodeID, let kind,
                    let encryptedPayload, let state
                ) = message.type, state == .pending
            else { continue }

            message.type = .agentTurnContinuation(
                toolCallID: toolCallID,
                actionID: actionID,
                targetNodeID: targetNodeID,
                kind: kind,
                encryptedPayload: encryptedPayload,
                state: .cancelled
            )
            try? await message.save(on: kt.database)
            try? KeepTalkingTransferActuator.sendEnvelope(message)(kt)
        }
    }

    @KeepTalkingOperation(.public)
    private static func reconcileStaleContinuations(_ kt: KeepTalkingClient) async {
        guard
            let messages = try? await KeepTalkingContextMessage.query(on: kt.database)
                .filter(\.$context.$id == kt.contextID)
                .filter(\.$timestamp >= Date(timeIntervalSinceNow: -KeepTalkingContextMessage.approvalWindow))
                .all()
        else { return }

        for message in messages {
            guard
                case .agentTurnContinuation(
                    let toolCallID, let actionID, let targetNodeID, let kind,
                    let encryptedPayload, let state
                ) = message.type,
                state == .pending,
                case .node(let senderID) = message.sender,
                senderID == kt.config.node
            else { continue }

            let isLive: Bool
            if targetNodeID == kt.config.node {
                isLive =
                    UUID(uuidString: toolCallID).map {
                        kt.actionCallCoordinator.isAwaitingApproval(requestID: $0)
                    } ?? false
            } else if let turnID = message.agentTurnID {
                isLive = await isAgentTurnLive(kt, turnID, card: message.id)
            } else {
                continue
            }
            guard !isLive else { continue }

            message.type = .agentTurnContinuation(
                toolCallID: toolCallID,
                actionID: actionID,
                targetNodeID: targetNodeID,
                kind: kind,
                encryptedPayload: encryptedPayload,
                state: .cancelled
            )
            try? await message.save(on: kt.database)
            try? KeepTalkingTransferActuator.sendEnvelope(message)(kt)
        }
    }

    // MARK: - Outgoing (B responds to A)

    @KeepTalkingOperation(.public)
    private static func respondToAgentTurnContinuation(
        _ kt: KeepTalkingClient,
        continuationMessageID: UUID,
        agentTurnID: UUID,
        originNodeID: UUID,
        state: KeepTalkingContextMessage.AgentTurnContinuationState,
        resultContent: [Tool.Content] = [],
        producedResources: [KTResourceManifest.AgentResource]? = nil,
        outputTransfers: [KeepTalkingOneTimeBlobRef]? = nil
    ) async throws {
        let encodedContent = try JSONEncoder().encode(
            KeepTalkingContinuationResult(
                content: resultContent,
                producedResources: producedResources,
                outputTransfers: outputTransfers
            )
        )
        let encryptedContent = try await KeepTalkingCryptoActuator.encryptAsymmetricPayload(
            encodedContent,
            recipientNodeID: originNodeID,
            purpose: "agent-turn-continuation-result"
        )(kt)

        let response = KeepTalkingAgentTurnContinuationResponse(
            continuationMessageID: continuationMessageID,
            agentTurnID: agentTurnID,
            contextID: kt.config.contextID,
            responderNodeID: kt.config.node,
            originNodeID: originNodeID,
            state: state,
            encryptedPayload: encryptedContent.ciphertext
        )

        kt.onLog?(
            "[continuation] sending response agentTurnID=\(agentTurnID.uuidString.lowercased()) state=\(state.rawValue) origin=\(originNodeID.uuidString.lowercased())"
        )

        await updateContinuationMessageState(
            kt,
            continuationMessageID: continuationMessageID,
            state: state
        )

        try await KeepTalkingTransferActuator.sendTrustedEnvelope(
            response,
            cryptorSource: KeepTalkingCryptoActuator.trustedEnvelopeCryptorSource()(kt)
        )(kt)
    }

    @KeepTalkingOperation(.public)
    private static func fulfilAgentTurnContinuation(
        _ kt: KeepTalkingClient,
        continuationMessageID: UUID
    ) async throws {
        guard
            let message = try await KeepTalkingContextMessage.query(
                on: kt.database
            )
            .filter(\.$id, .equal, continuationMessageID)
            .first(),
            case .agentTurnContinuation(
                _, let expectedActionID, let targetNodeID,
                _, let encryptedPayload, let state
            ) = message.type,
            state == .pending
        else {
            throw KeepTalkingClientError.invalidContinuationMessage
        }

        let selfNodeID = kt.config.node
        guard targetNodeID == selfNodeID, let originNodeID = message.sender.nodeID else {
            throw KeepTalkingClientError.notAuthorized
        }

        // Told before the run, so the caller's time limit covers only the decision.
        await updateContinuationMessageState(
            kt,
            continuationMessageID: continuationMessageID,
            state: .fulfilled,
            tellRoom: true
        )

        let cipher = KeepTalkingAsymmetricCipherEnvelope(
            senderNodeID: originNodeID,
            recipientNodeID: selfNodeID,
            ciphertext: encryptedPayload
        )
        let request = try await KeepTalkingCryptoActuator.decryptActionCallRequestEnvelope(
            cipher
        )(kt)
        guard request.callerNodeID == originNodeID,
            request.targetNodeID == selfNodeID,
            request.call.action == expectedActionID,
            request.contextID == message.$context.id
        else {
            throw KeepTalkingClientError.actionCallNotAuthorized(
                action: request.call.action,
                caller: request.callerNodeID,
                context: request.contextID
            )
        }

        let contextID = request.contextID
        let context = try await KeepTalkingContextActuator.requireContext(
            contextID
        )(kt.database)
        let result = await KeepTalkingActionsActuator.executeActionCallRequest(
            request,
            context: context,
            approvedByContinuation: true
        )(kt)
        await KeepTalkingActionsActuator.runPrimitiveActionPostResultHookIfNeeded(
            actionID: request.call.action,
            call: request.call,
            result: result
        )(kt)

        try await respondToAgentTurnContinuation(
            continuationMessageID: continuationMessageID,
            agentTurnID: message.agentTurnID ?? UUID(),
            originNodeID: originNodeID,
            state: result.isError ? .rejected : .fulfilled,
            resultContent: result.content,
            producedResources: result.producedResources,
            outputTransfers: result.outputTransfers
        )(kt)
    }

    /// How long an approved call's host may be unreachable before its turn ends.
    static let approvedHostGrace: Duration = .seconds(60)

    /// Ends the wait once the card's time is up: nobody answered, or something
    /// else closed it. An approved call keeps its turn while its host is there.
    static func expireContinuation(
        _ kt: KeepTalkingClient,
        continuationID: UUID,
        agentTurnID: UUID,
        contextID: UUID,
        targetNodeID: UUID,
        hostGrace: Duration = approvedHostGrace
    ) async {
        let message = try? await KeepTalkingContextMessage.find(continuationID, on: kt.database)
        var state = KeepTalkingContextMessage.AgentTurnContinuationState.cancelled
        if case .agentTurnContinuation(_, _, _, _, _, let current) = message?.type { state = current }

        if state == .pending {
            await updateContinuationMessageState(
                kt, continuationMessageID: continuationID, state: .cancelled, tellRoom: true)
        }
        if state == .fulfilled {
            await waitWhileReachable(kt, targetNodeID, grace: hostGrace)
            guard !Task.isCancelled else { return }
        }
        kt.onLog?("[continuation] expired agentTurnID=\(agentTurnID.uuidString.lowercased()) card=\(state.rawValue)")
        await kt.agentCoordinator.deliverContinuationResponse(
            KeepTalkingAgentTurnContinuationResponse(
                continuationMessageID: continuationID,
                agentTurnID: agentTurnID,
                contextID: contextID,
                responderNodeID: targetNodeID,
                originNodeID: kt.config.node,
                state: state == .rejected ? .rejected : .cancelled,
                encryptedPayload: Data()
            )
        )
    }

    /// Returns once `node` has been unreachable for `grace`, or on cancellation.
    private static func waitWhileReachable(_ kt: KeepTalkingClient, _ node: UUID, grace: Duration) async {
        let clock = ContinuousClock()
        var lastSeen = clock.now
        while clock.now - lastSeen < grace {
            if kt.isNodeReachable(node) { lastSeen = clock.now }
            do { try await Task.sleep(for: min(.seconds(2), grace / 4)) } catch { return }
        }
    }

    // MARK: - Suspension helper (called from dispatchActionCall)

    @KeepTalkingOperation
    private static func suspendAgentTurnForContinuation(
        _ kt: KeepTalkingClient,
        agentTurnID: UUID,
        toolCallID: String,
        actionID: UUID,
        targetNodeID: UUID,
        kind: String,
        encryptedPayload: Data,
        context: KeepTalkingContext,
        sender: KeepTalkingContextMessage.Sender
    ) async throws -> KeepTalkingContinuationResult {
        let contextID = try context.requireID()

        let continuationMessage = KeepTalkingContextMessage(
            context: context,
            sender: sender,
            content: kind,
            type: .agentTurnContinuation(
                toolCallID: toolCallID,
                actionID: actionID,
                targetNodeID: targetNodeID,
                kind: kind,
                encryptedPayload: encryptedPayload,
                state: .pending
            ),
            agentTurnID: agentTurnID
        )
        try await continuationMessage.save(on: kt.database)
        await KeepTalkingExecutionQueueActuator.follow(card: continuationMessage)(kt)
        let continuationID = try continuationMessage.requireID()
        try KeepTalkingTransferActuator.sendEnvelope(continuationMessage)(kt)
        Task {
            await KeepTalkingTransferActuator.wakeHost(targetNodeID, for: continuationMessage, actionID: actionID)(kt)
        }

        kt.onLog?(
            "[continuation] suspended agentTurnID=\(agentTurnID.uuidString.lowercased()) action=\(actionID.uuidString.lowercased()) target=\(targetNodeID.uuidString.lowercased()) context=\(contextID.uuidString.lowercased())"
        )

        await kt.queues.aiRunner.park(
            KeepTalkingAgentTurnSuspension(
                agentTurnID: agentTurnID,
                agentStepID: continuationID,
                contextID: contextID,
                kind: kind,
                targetNodeID: targetNodeID
            ),
            in: kt
        )

        let expiry = continuationMessage.approvalExpiry ?? Date()
        let expiryTimer = Task {
            try? await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            await expireContinuation(
                kt,
                continuationID: continuationID,
                agentTurnID: agentTurnID,
                contextID: contextID,
                targetNodeID: targetNodeID
            )
        }
        defer { expiryTimer.cancel() }

        let response = try await kt.agentCoordinator.awaitContinuation(
            continuationID: continuationID,
            agentTurnID: agentTurnID
        )

        await kt.queues.aiRunner.resume(agentTurnID: agentTurnID, in: kt)

        guard response.state == .fulfilled else {
            return KeepTalkingContinuationResult(
                content: [],
                producedResources: nil,
                outputTransfers: nil
            )
        }

        let cipher = KeepTalkingAsymmetricCipherEnvelope(
            senderNodeID: response.responderNodeID,
            recipientNodeID: kt.config.node,
            ciphertext: response.encryptedPayload
        )
        let decryptedData = try await KeepTalkingCryptoActuator.decryptAsymmetricPayload(
            cipher,
            expectedSenderNodeID: response.responderNodeID,
            purpose: "agent-turn-continuation-result"
        )(kt)
        return try JSONDecoder().decode(
            KeepTalkingContinuationResult.self,
            from: decryptedData
        )
    }
}
