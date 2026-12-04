import Crypto
import Foundation

// MARK: - Internal pending-session state

enum KeepTalkingPendingTrustRole: Sendable {
    case initiator
    case responder
}

struct KeepTalkingPendingTrustSession: @unchecked Sendable {
    let sessionID: UUID
    let role: KeepTalkingPendingTrustRole
    let peerNodeID: UUID
    let contextID: UUID
    var scope: KeepTalkingNodeTrustScope?
    var scopeWire: KeepTalkingTrustScopeWire?
    let localEphemeralPriv: Curve25519.KeyAgreement.PrivateKey
    let localEphemeralPub: Data
    let peerEphemeralPub: Data?
    let createdAt: Date
    let continuation: CheckedContinuation<KeepTalkingTrustOutcome, Error>?
    let timeoutTask: Task<Void, Never>?
}

extension KeepTalkingTrustActuator {
    @KeepTalkingOperation
    private static func handleIncomingTrustEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: any KeepTalkingEnvelope
    ) async {
        do {
            switch envelope.kind {
                case .trustRequest:
                    if let payload = envelope as? KeepTalkingTrustRequestPayload {
                        try await onTrustRequest(kt, payload)
                    }
                case .trustAccept:
                    if let payload = envelope as? KeepTalkingTrustAcceptPayload {
                        try await onTrustAccept(kt, payload)
                    }
                case .trustComplete:
                    if let payload = envelope as? KeepTalkingTrustCompletePayload {
                        try await onTrustComplete(kt, payload)
                    }
                case .trustReject:
                    if let payload = envelope as? KeepTalkingTrustRejectPayload {
                        onTrustReject(kt, payload)
                    }
                default:
                    break
            }
        } catch {
            kt.onLog?(
                "[trust] failed handling \(envelope.kind.rawValue) error=\(error.localizedDescription)"
            )
        }
    }

    private static func onTrustRequest(
        _ kt: KeepTalkingClientContext,
        _ payload: KeepTalkingTrustRequestPayload
    ) async throws {
        guard payload.to == kt.config.node else { return }
        guard payload.from != kt.config.node else { return }

        _ = try await KeepTalkingContextActuator.requireContext(payload.contextID)(kt.database)
        guard let contextSecret = try await KeepTalkingNodesActuator.loadGroupChatSecret(for: payload.contextID)(kt)
        else {
            throw KeepTalkingTrustError.contextSecretMissing(payload.contextID)
        }

        let coordinator = kt.trustCoordinator
        guard let handler = coordinator.incomingHandler() else {
            try? KeepTalkingTransferActuator.sendEnvelope(
                KeepTalkingTrustRejectPayload(
                    sessionID: payload.sessionID,
                    from: kt.config.node,
                    to: payload.from,
                    contextID: payload.contextID
                )
            )(kt)
            throw KeepTalkingTrustError.noIncomingHandler
        }

        let claimed = coordinator.claimIncomingRequest(sessionID: payload.sessionID)
        guard claimed else {
            kt.client.debug(
                "duplicate trust request ignored session=\(payload.sessionID.uuidString.prefix(8))"
            )
            return
        }
        var settled = false
        defer {
            if !settled {
                coordinator.releaseIncomingRequestClaim(sessionID: payload.sessionID)
            }
        }

        let request = KeepTalkingIncomingTrustRequest(
            sessionID: payload.sessionID,
            fromNodeID: payload.from,
            contextID: payload.contextID,
            slotID: payload.slot
        )

        let decision = await handler(request)

        switch decision {
            case .decline:
                try KeepTalkingTransferActuator.sendEnvelope(
                    KeepTalkingTrustRejectPayload(
                        sessionID: payload.sessionID,
                        from: kt.config.node,
                        to: payload.from,
                        contextID: payload.contextID
                    )
                )(kt)
                settled = true
            case .accept(let scope):
                try await acceptTrustRequest(
                    kt,
                    payload: payload,
                    contextSecret: contextSecret,
                    scope: scope
                )
                settled = true
        }
    }

    private static func acceptTrustRequest(
        _ kt: KeepTalkingClientContext,
        payload: KeepTalkingTrustRequestPayload,
        contextSecret: Data,
        scope: KeepTalkingNodeTrustScope
    ) async throws {
        let myLongTermPubKey = try await KeepTalkingNodesActuator.trust(
            node: payload.from,
            scope: scope
        )(kt)

        let ephemeral = TrustHandshakeCrypto.generateEphemeral()
        let scopeWire = wireScope(from: scope)
        let transcript = TrustHandshakeCrypto.transcript(
            sessionID: payload.sessionID,
            contextID: payload.contextID,
            initiatorNodeID: payload.from,
            responderNodeID: kt.config.node,
            initiatorEphemeralPub: payload.initiatorEphemeralPub,
            responderEphemeralPub: ephemeral.publicKeyBytes,
            scopeTag: scopeWire.rawValue
        )

        let sessionKey = try TrustHandshakeCrypto.deriveSessionKey(
            localPrivate: ephemeral.privateKey,
            remotePublicBytes: payload.initiatorEphemeralPub,
            contextSecret: contextSecret,
            transcript: transcript
        )

        let inner = KeepTalkingTrustIdentityInner(
            nodeID: kt.config.node,
            identityPublicKey: myLongTermPubKey
        )
        let sealedIdentity = try TrustHandshakeCrypto.seal(
            try JSONEncoder().encode(inner),
            with: sessionKey
        )

        let coordinator = kt.trustCoordinator
        let session = KeepTalkingPendingTrustSession(
            sessionID: payload.sessionID,
            role: .responder,
            peerNodeID: payload.from,
            contextID: payload.contextID,
            scope: scope,
            scopeWire: scopeWire,
            localEphemeralPriv: ephemeral.privateKey,
            localEphemeralPub: ephemeral.publicKeyBytes,
            peerEphemeralPub: payload.initiatorEphemeralPub,
            createdAt: Date(),
            continuation: nil,
            timeoutTask: coordinator.makeTimeoutTask(sessionID: payload.sessionID)
        )
        coordinator.insertPendingSession(session)

        let acceptEnvelope = KeepTalkingTrustAcceptPayload(
            sessionID: payload.sessionID,
            from: kt.config.node,
            to: payload.from,
            contextID: payload.contextID,
            scope: scopeWire,
            responderEphemeralPub: ephemeral.publicKeyBytes,
            sealedIdentity: sealedIdentity
        )
        try KeepTalkingTransferActuator.sendEnvelope(acceptEnvelope)(kt)
    }

    private static func onTrustAccept(
        _ kt: KeepTalkingClientContext,
        _ payload: KeepTalkingTrustAcceptPayload
    ) async throws {
        guard payload.to == kt.config.node else { return }

        let coordinator = kt.trustCoordinator
        guard let session = coordinator.pendingSession(for: payload.sessionID) else {
            throw KeepTalkingTrustError.sessionNotFound(payload.sessionID)
        }
        guard session.role == .initiator else {
            throw KeepTalkingTrustError.unexpectedRole
        }
        guard let contextSecret = try await KeepTalkingNodesActuator.loadGroupChatSecret(for: payload.contextID)(kt)
        else {
            throw KeepTalkingTrustError.contextSecretMissing(payload.contextID)
        }

        let context = try await KeepTalkingContextActuator.requireContext(payload.contextID)(kt.database)
        let scope = modelScope(from: payload.scope, context: context)
        let stillPending = coordinator.updatePendingSessionScope(
            sessionID: payload.sessionID,
            scope: scope,
            scopeWire: payload.scope
        )
        guard stillPending else {
            throw KeepTalkingTrustError.alreadySettled
        }

        let transcript = TrustHandshakeCrypto.transcript(
            sessionID: session.sessionID,
            contextID: session.contextID,
            initiatorNodeID: kt.config.node,
            responderNodeID: session.peerNodeID,
            initiatorEphemeralPub: session.localEphemeralPub,
            responderEphemeralPub: payload.responderEphemeralPub,
            scopeTag: payload.scope.rawValue
        )

        let sessionKey = try TrustHandshakeCrypto.deriveSessionKey(
            localPrivate: session.localEphemeralPriv,
            remotePublicBytes: payload.responderEphemeralPub,
            contextSecret: contextSecret,
            transcript: transcript
        )

        let openedBytes = try TrustHandshakeCrypto.open(
            payload.sealedIdentity,
            with: sessionKey
        )
        let inner = try JSONDecoder().decode(
            KeepTalkingTrustIdentityInner.self,
            from: openedBytes
        )
        guard inner.nodeID == session.peerNodeID else {
            throw KeepTalkingTrustError.identityVerificationFailed
        }

        let myLongTermPubKey = try await KeepTalkingNodesActuator.trust(
            node: session.peerNodeID,
            scope: scope
        )(kt)
        try await KeepTalkingNodesActuator.lure(
            node: session.peerNodeID,
            publicKey: inner.identityPublicKey,
            overwrite: true
        )(kt)
        let myInner = KeepTalkingTrustIdentityInner(
            nodeID: kt.config.node,
            identityPublicKey: myLongTermPubKey
        )
        let mySealed = try TrustHandshakeCrypto.seal(
            try JSONEncoder().encode(myInner),
            with: sessionKey
        )

        let complete = KeepTalkingTrustCompletePayload(
            sessionID: session.sessionID,
            from: kt.config.node,
            to: session.peerNodeID,
            contextID: session.contextID,
            sealedIdentity: mySealed
        )
        try KeepTalkingTransferActuator.sendEnvelope(complete)(kt)

        coordinator.settleSession(
            sessionID: session.sessionID,
            outcome: .established(
                peerNodeID: session.peerNodeID,
                peerPublicKey: inner.identityPublicKey
            )
        )
        kt.signals.trustEstablishments.send(
            .init(peerNodeID: session.peerNodeID, contextID: session.contextID)
        )
    }

    private static func onTrustComplete(
        _ kt: KeepTalkingClientContext,
        _ payload: KeepTalkingTrustCompletePayload
    ) async throws {
        guard payload.to == kt.config.node else { return }

        let coordinator = kt.trustCoordinator
        guard let session = coordinator.pendingSession(for: payload.sessionID) else {
            throw KeepTalkingTrustError.sessionNotFound(payload.sessionID)
        }
        guard session.role == .responder else {
            throw KeepTalkingTrustError.unexpectedRole
        }
        guard let peerEphemeralPub = session.peerEphemeralPub else {
            throw KeepTalkingTrustError.alreadySettled
        }
        guard let contextSecret = try await KeepTalkingNodesActuator.loadGroupChatSecret(for: payload.contextID)(kt)
        else {
            throw KeepTalkingTrustError.contextSecretMissing(payload.contextID)
        }

        guard let scopeWire = session.scopeWire else {
            throw KeepTalkingTrustError.alreadySettled
        }
        let transcript = TrustHandshakeCrypto.transcript(
            sessionID: session.sessionID,
            contextID: session.contextID,
            initiatorNodeID: session.peerNodeID,
            responderNodeID: kt.config.node,
            initiatorEphemeralPub: peerEphemeralPub,
            responderEphemeralPub: session.localEphemeralPub,
            scopeTag: scopeWire.rawValue
        )

        let sessionKey = try TrustHandshakeCrypto.deriveSessionKey(
            localPrivate: session.localEphemeralPriv,
            remotePublicBytes: peerEphemeralPub,
            contextSecret: contextSecret,
            transcript: transcript
        )

        let openedBytes = try TrustHandshakeCrypto.open(
            payload.sealedIdentity,
            with: sessionKey
        )
        let inner = try JSONDecoder().decode(
            KeepTalkingTrustIdentityInner.self,
            from: openedBytes
        )
        guard inner.nodeID == session.peerNodeID else {
            throw KeepTalkingTrustError.identityVerificationFailed
        }

        try await KeepTalkingNodesActuator.lure(
            node: session.peerNodeID,
            publicKey: inner.identityPublicKey,
            overwrite: true
        )(kt)

        coordinator.settleSession(
            sessionID: session.sessionID,
            outcome: .established(
                peerNodeID: session.peerNodeID,
                peerPublicKey: inner.identityPublicKey
            )
        )
        kt.signals.trustEstablishments.send(
            .init(peerNodeID: session.peerNodeID, contextID: session.contextID)
        )
    }

    private static func onTrustReject(
        _ kt: KeepTalkingClientContext,
        _ payload: KeepTalkingTrustRejectPayload
    ) {
        guard payload.to == kt.config.node else { return }
        kt.trustCoordinator.settleSession(sessionID: payload.sessionID, outcome: .declined)
    }

    static func wireScope(from scope: KeepTalkingNodeTrustScope) -> KeepTalkingTrustScopeWire {
        switch scope {
            case .allContexts: return .allContexts
            case .context: return .thisContext
        }
    }

    static func modelScope(
        from wire: KeepTalkingTrustScopeWire,
        context: KeepTalkingContext
    ) -> KeepTalkingNodeTrustScope {
        switch wire {
            case .allContexts: return .allContexts
            case .thisContext: return .context(context)
        }
    }
}
