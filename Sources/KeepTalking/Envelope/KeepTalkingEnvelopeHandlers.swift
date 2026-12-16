import Foundation

/// What taking in each envelope kind does, for operations that need `Context`.
struct KeepTalkingEnvelopeHandlers<Context: Sendable>: Sendable {
    private var handlers: [KeepTalkingEnvelopeKind: @Sendable (Context, any KeepTalkingEnvelope) async throws -> Bool] =
        [:]

    mutating func register<Envelope: KeepTalkingEnvelope>(
        _ envelopeType: Envelope.Type,
        _ handler: @escaping @Sendable (Context, Envelope) async throws -> Void
    ) {
        registerReportingApplied(envelopeType) { kt, envelope in
            try await handler(kt, envelope)
            return true
        }
    }

    /// For kinds that can arrive twice (live, and again by sync): the handler
    /// reports whether this copy changed anything, so it's published once.
    mutating func registerReportingApplied<Envelope: KeepTalkingEnvelope>(
        _ envelopeType: Envelope.Type,
        _ handler: @escaping @Sendable (Context, Envelope) async throws -> Bool
    ) {
        handlers[Envelope.kind] = { kt, envelope in
            guard let envelope = envelope as? Envelope else { return true }
            return try await handler(kt, envelope)
        }
    }

    /// Whether to publish the envelope onward; nil for a kind not handled here.
    func handle(_ envelope: any KeepTalkingEnvelope, _ kt: Context) async throws -> Bool? {
        try await handlers[envelope.kind]?(kt, envelope)
    }
}

extension KeepTalkingTransferActuator {
    /// Kinds a conversation takes in with or without a client.
    static let receivingHandlers: KeepTalkingEnvelopeHandlers<any KeepTalkingReceivingContext> = {
        var handlers = KeepTalkingEnvelopeHandlers<any KeepTalkingReceivingContext>()
        handlers.registerReportingApplied(KeepTalkingContextMessage.self) { kt, message in
            try await KeepTalkingMessagingActuator.handleIncomingMessage(message)(kt)
        }
        handlers.registerReportingApplied(KeepTalkingContextAttachmentDTO.self) { kt, attachment in
            try await KeepTalkingMessagingActuator.handleIncomingAttachment(attachment)(kt)
        }
        handlers.register(KeepTalkingNode.self) { kt, node in
            try await KeepTalkingNodesActuator.mergeDiscoveredNode(node)(kt)
        }
        handlers.register(KeepTalkingNodeStatus.self) { kt, status in
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(status)(kt)
        }
        handlers.register(KeepTalkingEncryptedNodeStatusEnvelope.self) { kt, envelope in
            guard envelope.payload.recipientNodeID == kt.config.node else { return }
            let status = try await KeepTalkingNodesActuator.decryptNodeStatusEnvelope(envelope.payload)(kt)
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(status, sealed: true)(kt)
        }
        handlers.register(KeepTalkingContextSyncEnvelope.self) { kt, envelope in
            try await KeepTalkingSyncActuator.handleIncomingContextSyncEnvelope(envelope)(kt)
        }
        handlers.registerReportingApplied(KeepTalkingBlobTransferEnvelope.self) { kt, envelope in
            await KeepTalkingTransferActuator.handleBlobTransferEnvelope(envelope)(kt)
            return false
        }
        handlers.registerReportingApplied(KeepTalkingBlobChunkEnvelope.self) { kt, envelope in
            await KeepTalkingTransferActuator.handleBlobChunk(envelope)(kt)
            return false
        }
        handlers.register(KeepTalkingPeerInviteEnvelope.self) { kt, envelope in
            guard envelope.invite.invitee == kt.config.node, envelope.invite.inviter != kt.config.node,
                envelope.context == kt.config.contextID, !envelope.invite.isExpired
            else { return }
            kt.signals.peerInvites.send(
                KeepTalkingPeerInviteReceived(
                    contextID: envelope.context,
                    invite: envelope.invite,
                    claimingSlot: envelope.claimingSlot
                )
            )
        }
        handlers.register(KeepTalkingVoiceCallStartedPayload.self) { kt, started in
            kt.voiceCallPresence.recordStarted(contextID: started.contextID, nodeID: started.from)
        }
        handlers.register(KeepTalkingVoiceCallEndedPayload.self) { kt, ended in
            kt.voiceCallPresence.recordEnded(contextID: ended.contextID, nodeID: ended.from)
        }
        handlers.registerReportingApplied(KeepTalkingVoiceCallTranscriptLinePayload.self) { kt, line in
            try await KeepTalkingVoiceActuator.handleIncomingVoiceTranscriptLine(line)(kt)
        }
        return handlers
    }()

    /// Kinds only an open client can take in.
    static let clientHandlers: KeepTalkingEnvelopeHandlers<KeepTalkingClient> = {
        var handlers = KeepTalkingEnvelopeHandlers<KeepTalkingClient>()
        handlers.register(KeepTalkingEncryptedAgentTurnContinuationResponseEnvelope.self) { kt, envelope in
            let decrypted = try await KeepTalkingCryptoActuator.decryptTrustedEnvelope(envelope)(kt)
            guard let response = decrypted.agentTurnContinuationResponse else { return }
            await KeepTalkingOrchestrationActuator.handleIncomingAgentTurnContinuationResponse(response)(kt)
        }
        handlers.registerReportingApplied(KeepTalkingWorkspaceDeltaPayload.self) { kt, payload in
            KeepTalkingWorkspaceActuator.handleIncomingWorkspaceDelta(payload)(kt)
        }
        handlers.registerReportingApplied(KeepTalkingWorkspaceStagePayload.self) { kt, payload in
            try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceStage(payload)(kt)
        }
        handlers.register(KeepTalkingWorkspaceViewportPayload.self) { kt, payload in
            KeepTalkingWorkspaceActuator.handleIncomingWorkspaceViewport(payload)(kt)
        }
        handlers.registerReportingApplied(KeepTalkingWorkspaceCatalogPayload.self) { kt, payload in
            try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceCatalog(payload)(kt)
        }
        handlers.registerReportingApplied(KeepTalkingWorkspaceResourcesPayload.self) { kt, payload in
            try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceResources(payload)(kt)
        }
        return handlers
    }()
}
