import FluentKit
import Foundation
import MCP

extension KeepTalkingActionsActuator {
    static func continuationKind(of action: KeepTalkingAction) -> String {
        switch action.payload {
            case .primitive(let bundle): bundle.action.rawValue
            case .mcpBundle: "mcp"
            case .skill: "skill"
            case .filesystem: "filesystem"
            case .semanticRetrieval: "semantic_retrieval"
            case .actionCreation: "action_creation"
            case .acp: "acp"
            case .plugin: "plugin"
        }
    }

    @KeepTalkingOperation
    private static func askOnApprovalCard(
        _ kt: KeepTalkingClient,
        request: KeepTalkingActionCallRequest,
        action: KeepTalkingAction,
        context: KeepTalkingContext
    ) async -> Bool {
        let kind = continuationKind(of: action)
        let sealed = try? await KeepTalkingCryptoActuator.encryptActionCallRequestEnvelope(request)(kt)
        let card: KeepTalkingContextMessage
        do {
            card = KeepTalkingContextMessage(
                context: context,
                sender: .node(node: kt.config.node),
                content: kind,
                type: .agentTurnContinuation(
                    toolCallID: request.id.uuidString.lowercased(),
                    actionID: request.call.action,
                    targetNodeID: kt.config.node,
                    kind: kind,
                    encryptedPayload: sealed?.ciphertext ?? Data(),
                    state: .pending
                )
            )
            kt.actionCallCoordinator.openApproval(
                requestID: request.id,
                parameters: displayStrings(from: request.call.arguments)
            )
            try await card.save(on: kt.database)
            await KeepTalkingExecutionQueueActuator.follow(card: card)(kt)
        } catch {
            kt.actionCallCoordinator.closeApproval(requestID: request.id)
            kt.onLog?(
                "[approval] card failed request=\(request.id.uuidString.lowercased()) error=\(error.localizedDescription)"
            )
            return false
        }
        guard let cardID = card.id, let expiry = card.approvalExpiry else {
            kt.actionCallCoordinator.closeApproval(requestID: request.id)
            return false
        }

        kt.signals.envelopes.send(card)
        publish(kt, card)
        if let contextID = context.id {
            kt.runtime.direct?.approvalAsked(
                KeepTalkingApprovalAsk(
                    card: cardID,
                    contextID: contextID,
                    hostNodeID: kt.config.node,
                    callerNodeID: request.callerNodeID,
                    actionID: request.call.action,
                    actionDescription: action.wakeDescription,
                    parameters: clippedParameters(request.call.arguments),
                    expiry: expiry
                )
            )
        }

        let answer = await kt.actionCallCoordinator.awaitApproval(requestID: request.id, until: expiry)
        await setApprovalCardState(
            kt,
            cardID,
            to: answer.map { $0 ? .fulfilled : .rejected } ?? .cancelled
        )
        if answer == nil {
            announceSettled(kt, card: cardID, in: context.id, state: .cancelled, decidedBy: nil)
        }
        kt.onLog?(
            "[approval] card=\(cardID.uuidString.lowercased()) answer=\(answer.map { $0 ? "allow" : "deny" } ?? "expired")"
        )
        return answer == true
    }

    @KeepTalkingOperation(.public)
    private static func answerApprovalCard(
        _ kt: KeepTalkingClient,
        _ cardID: UUID,
        approve: Bool,
        decidedBy: UUID? = nil
    ) async throws {
        guard
            let card = try await KeepTalkingContextMessage.find(cardID, on: kt.database),
            case .agentTurnContinuation(let toolCallID, _, let targetNodeID, _, _, let state) = card.type,
            targetNodeID == kt.config.node,
            let originNodeID = card.sender.nodeID
        else {
            throw KeepTalkingClientError.invalidContinuationMessage
        }
        guard state == .pending, let expiry = card.approvalExpiry, expiry > Date() else {
            throw KeepTalkingClientError.invalidContinuationMessage
        }
        let isHostCard = originNodeID == kt.config.node
        if let decidedBy, decidedBy != kt.config.node, !isHostCard {
            throw KeepTalkingClientError.invalidContinuationMessage
        }

        if isHostCard {
            let calls = kt.actionCallCoordinator
            guard let requestID = UUID(uuidString: toolCallID) else {
                throw KeepTalkingClientError.invalidContinuationMessage
            }
            guard calls.settleApproval(requestID: requestID, approved: approve) else {
                if !calls.hasSettledApproval(requestID: requestID) {
                    await setApprovalCardState(kt, cardID, to: .cancelled)
                }
                throw KeepTalkingClientError.invalidContinuationMessage
            }
            announceSettled(
                kt,
                card: cardID,
                in: card.$context.id,
                state: approve ? .fulfilled : .rejected,
                decidedBy: decidedBy ?? kt.config.node
            )
            return
        }

        defer {
            Task {
                if let settled = try? await KeepTalkingContextMessage.find(cardID, on: kt.database) {
                    publish(kt, settled)
                }
            }
        }
        if approve {
            try await KeepTalkingOrchestrationActuator.fulfilAgentTurnContinuation(
                continuationMessageID: cardID
            )(kt)
        } else {
            try await KeepTalkingOrchestrationActuator.respondToAgentTurnContinuation(
                continuationMessageID: cardID,
                agentTurnID: card.agentTurnID ?? UUID(),
                originNodeID: originNodeID,
                state: .rejected
            )(kt)
        }
    }

    @KeepTalkingOperation
    private static func setApprovalCardState(
        _ kt: KeepTalkingClient,
        _ cardID: UUID,
        to state: KeepTalkingContextMessage.AgentTurnContinuationState
    ) async {
        guard
            let card = try? await KeepTalkingContextMessage.find(cardID, on: kt.database),
            case .agentTurnContinuation(
                let toolCallID, let actionID, let targetNodeID, let kind, let payload, .pending
            ) = card.type
        else { return }

        card.type = .agentTurnContinuation(
            toolCallID: toolCallID,
            actionID: actionID,
            targetNodeID: targetNodeID,
            kind: kind,
            encryptedPayload: payload,
            state: state
        )
        try? await card.save(on: kt.database)
        await KeepTalkingExecutionQueueActuator.follow(card: card)(kt)
        kt.signals.envelopes.send(card)
        publish(kt, card)
    }

    @KeepTalkingOperation
    private static func hostCardState(
        _ kt: KeepTalkingClient,
        _ cardID: UUID
    ) async -> KeepTalkingContextMessage.AgentTurnContinuationState? {
        guard
            let card = try? await KeepTalkingContextMessage.find(cardID, on: kt.database),
            case .agentTurnContinuation(_, _, let targetNodeID, _, _, let state) = card.type,
            targetNodeID == kt.config.node,
            card.sender.nodeID == kt.config.node
        else { return nil }
        guard state == .pending, let expiry = card.approvalExpiry, expiry <= Date() else { return state }

        return .cancelled
    }

    @KeepTalkingOperation
    private static func approvalCardParameters(
        _ kt: KeepTalkingClient,
        _ cardID: UUID
    ) async -> [String: String]? {
        guard let card = try? await KeepTalkingContextMessage.find(cardID, on: kt.database) else {
            return nil
        }

        return await continuationCallParameters(for: card)(kt)
    }

    /// Cards waiting for an answer this device may give, oldest first: any
    /// about its own actions, and those another of the user's devices posted
    /// about its own.
    @KeepTalkingOperation(.public)
    private static func pendingApprovalCards(
        _ database: any Database,
        localNodeID: UUID,
        now: Date = Date()
    ) async throws -> [KeepTalkingContextMessage] {
        let since = now.addingTimeInterval(-KeepTalkingContextMessage.approvalWindow)
        let recent = try await KeepTalkingContext.query(on: database)
            .filter(\.$updatedAt >= since)
            .all(\.$id)
        var owned: [UUID: Bool] = [localNodeID: true]
        var cards: [KeepTalkingContextMessage] = []
        for contextID in recent {
            let messages = try await KeepTalkingContextMessage.query(on: database)
                .filter(\.$context.$id == contextID)
                .filter(\.$timestamp > since)
                .all()
            for message in messages {
                guard case .agentTurnContinuation(_, _, let host, _, _, .pending) = message.type,
                    host == localNodeID || message.sender.nodeID == host
                else { continue }
                if owned[host] == nil {
                    owned[host] = try await KeepTalkingNodesActuator.isOwnedDevice(
                        host, localNodeID: localNodeID, on: database)
                }
                if owned[host] == true { cards.append(message) }
            }
        }
        return cards.sorted { $0.timestamp < $1.timestamp }
    }

    static func clippedParameters(_ arguments: [String: Value]) -> [String: String] {
        let limit = 200
        return Dictionary(
            uniqueKeysWithValues: ordered(displayStrings(from: arguments)).prefix(6).map { entry in
                (entry.key, entry.value.count > limit ? String(entry.value.prefix(limit)) + "…" : entry.value)
            }
        )
    }

    static func announceSettled(
        _ kt: KeepTalkingClient,
        card: UUID,
        in contextID: UUID?,
        state: KeepTalkingContextMessage.AgentTurnContinuationState,
        decidedBy: UUID?
    ) {
        guard let contextID else { return }
        kt.runtime.direct?.approvalSettled(
            KeepTalkingApprovalSettlement(
                card: card,
                contextID: contextID,
                hostNodeID: kt.config.node,
                state: state,
                decidedBy: decidedBy
            )
        )
    }

    private static func publish(_ kt: KeepTalkingClient, _ card: KeepTalkingContextMessage) {
        do {
            try KeepTalkingTransferActuator.sendEnvelope(card)(kt)
        } catch {
            kt.onLog?(
                "[approval] publish failed card=\(card.id?.uuidString.lowercased() ?? "-") error=\(error.localizedDescription)"
            )
        }
    }
}
