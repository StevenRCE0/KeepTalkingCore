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
        await moveCard(kt, response.continuationMessageID, from: [.pending, .fulfilled], to: response.state)
        await kt.agentCoordinator.deliverContinuationResponse(response)
    }

    typealias CardState = KeepTalkingContextMessage.AgentTurnContinuationState

    /// The one way a stored card changes state. Nil when it has already left
    /// `states`, so whoever answers first wins.
    @discardableResult
    static func moveCard(
        _ kt: any KeepTalkingReceivingContext,
        _ cardID: UUID,
        from states: Set<CardState> = [.pending],
        to state: CardState
    ) async -> KeepTalkingContextMessage? {
        let moved = try? await kt.database.transaction { db -> KeepTalkingContextMessage? in
            // Write first: a transaction that reads before it writes can be
            // refused when another one commits in between.
            try await KeepTalkingContextMessage.query(on: db)
                .filter(\.$id == cardID)
                .set(\.$id, to: cardID)
                .update()
            guard
                let card = try await KeepTalkingContextMessage.find(cardID, on: db),
                case .agentTurnContinuation(
                    let toolCallID, let actionID, let targetNodeID, let kind, let payload, let current
                ) = card.type,
                states.contains(current), current != state
            else { return nil }
            card.type = .agentTurnContinuation(
                toolCallID: toolCallID,
                actionID: actionID,
                targetNodeID: targetNodeID,
                kind: kind,
                encryptedPayload: payload,
                state: state
            )
            try await card.save(on: db)
            return card
        }
        guard let card = moved ?? nil else { return nil }
        kt.actionRuns.follow(card)
        kt.signals.envelopes.send(card)
        return card
    }

    /// Moves a card this device decides about, and tells the room.
    @discardableResult
    static func settleCard(
        _ kt: KeepTalkingClient,
        _ cardID: UUID,
        from states: Set<CardState> = [.pending],
        as state: CardState
    ) async -> Bool {
        guard let card = await moveCard(kt, cardID, from: states, to: state) else { return false }
        KeepTalkingActionsActuator.publish(kt, card)
        return true
    }

    // MARK: - Stale continuation invalidation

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

        for message in messages
        where message.$context.id == contextID && message.sender.nodeID == kt.config.node {
            if let cardID = message.id { await settleCard(kt, cardID, as: .cancelled) }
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
                case .agentTurnContinuation(let call, _, let targetNodeID, _, _, .pending) = message.type,
                message.sender.nodeID == kt.config.node,
                let cardID = message.id
            else { continue }

            let isLive =
                targetNodeID == kt.config.node
                ? UUID(uuidString: call).flatMap(kt.actionCallCoordinator.approval) != nil
                : await kt.agentCoordinator.isWaiting(on: cardID)
            if !isLive { await settleCard(kt, cardID, as: .cancelled) }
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

        await settleCard(kt, continuationMessageID, from: [.pending, .fulfilled], as: state)

        let sealed = try await KeepTalkingCryptoActuator.encryptAgentTurnContinuationResponseEnvelope(response)(kt)
        try KeepTalkingTransferActuator.sendEnvelope(
            KeepTalkingEncryptedAgentTurnContinuationResponseEnvelope(sealed)
        )(kt)
    }

    @KeepTalkingOperation(.public)
    private static func fulfilAgentTurnContinuation(
        _ kt: KeepTalkingClient,
        continuationMessageID: UUID,
        allowingRun: Bool = false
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
        guard await settleCard(kt, continuationMessageID, as: .fulfilled) else {
            throw KeepTalkingClientError.invalidContinuationMessage
        }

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

        if allowingRun, let use = ActionCallStateCoordinator.AgentRunUse(request) {
            KeepTalkingActionsActuator.allowRun(kt, use)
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
        await settleCard(kt, continuationID, as: .cancelled)
        let message = try? await KeepTalkingContextMessage.find(continuationID, on: kt.database)
        var state = CardState.cancelled
        if case .agentTurnContinuation(_, _, _, _, _, let current) = message?.type { state = current }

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
        let continuationID = try continuationMessage.requireID()
        await kt.agentCoordinator.expect(continuationID)
        do {
            try await continuationMessage.save(on: kt.database)
            kt.actionRuns.follow(continuationMessage)
            try KeepTalkingTransferActuator.sendEnvelope(continuationMessage)(kt)
        } catch {
            await kt.agentCoordinator.forget(continuationID)
            throw error
        }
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

        let response = try await kt.agentCoordinator.awaitContinuation(continuationID)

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
