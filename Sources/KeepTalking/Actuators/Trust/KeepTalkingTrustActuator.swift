import Crypto
import FluentKit
import Foundation

// MARK: - Public API surface

public struct KeepTalkingIncomingTrustRequest: Sendable {
    public let sessionID: UUID
    public let fromNodeID: UUID
    public let contextID: UUID
    public let slotID: UUID?

    public init(
        sessionID: UUID,
        fromNodeID: UUID,
        contextID: UUID,
        slotID: UUID? = nil
    ) {
        self.sessionID = sessionID
        self.fromNodeID = fromNodeID
        self.contextID = contextID
        self.slotID = slotID
    }
}

/// The responder's verdict on an incoming trust request.
public enum KeepTalkingTrustDecision: Sendable {
    case accept(scope: KeepTalkingNodeTrustScope)
    case decline
}

public enum KeepTalkingTrustOutcome: Sendable {
    case established(peerNodeID: UUID, peerPublicKey: String)
    case declined
    case timedOut
}

public typealias KeepTalkingIncomingTrustHandler =
    @Sendable (KeepTalkingIncomingTrustRequest) async -> KeepTalkingTrustDecision

public enum KeepTalkingTrustError: LocalizedError {
    case contextSecretMissing(UUID)
    case sessionNotFound(UUID)
    case unexpectedRole
    case alreadySettled
    case identityVerificationFailed
    case noIncomingHandler

    public var errorDescription: String? {
        switch self {
            case .contextSecretMissing(let id):
                return "Trust handshake: missing group secret for context \(id.uuidString.lowercased())."
            case .sessionNotFound(let id):
                return "Trust handshake: no pending session \(id.uuidString.lowercased())."
            case .unexpectedRole:
                return "Trust handshake: envelope received in wrong role."
            case .alreadySettled:
                return "Trust handshake: session already settled."
            case .identityVerificationFailed:
                return "Trust handshake: peer identity payload failed to verify."
            case .noIncomingHandler:
                return "Trust handshake: no incoming-request handler registered."
        }
    }
}

/// Interactive bidirectional trust handshake domain.
public enum KeepTalkingTrustActuator {
    static let trustSessionTTLSeconds: UInt64 = 60

    /// Initiate a bidirectional trust handshake with `peerNodeID` over the
    /// shared `contextID`'s room (control lane).
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func requestTrust(
        _ kt: KeepTalkingClientContext,
        with peerNodeID: UUID,
        in contextID: UUID,
        claimingSlot slotID: UUID? = nil
    ) async throws -> KeepTalkingTrustOutcome {
        _ = try await KeepTalkingContextActuator.requireContext(contextID)(kt.database)
        guard try await KeepTalkingNodesActuator.loadGroupChatSecret(for: contextID)(kt) != nil else {
            throw KeepTalkingTrustError.contextSecretMissing(contextID)
        }

        let ephemeral = TrustHandshakeCrypto.generateEphemeral()
        let sessionID = UUID()
        let coordinator = kt.trustCoordinator

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<KeepTalkingTrustOutcome, Error>) in
                let registered = coordinator.registerInitiatorSession(
                    sessionID: sessionID,
                    peerNodeID: peerNodeID,
                    contextID: contextID,
                    localEphemeralPriv: ephemeral.privateKey,
                    localEphemeralPub: ephemeral.publicKeyBytes,
                    continuation: continuation,
                    timeoutTask: coordinator.makeTimeoutTask(sessionID: sessionID)
                )
                guard registered else {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let payload = KeepTalkingTrustRequestPayload(
                    sessionID: sessionID,
                    from: kt.config.node,
                    to: peerNodeID,
                    contextID: contextID,
                    initiatorEphemeralPub: ephemeral.publicKeyBytes,
                    slot: slotID
                )

                do {
                    try KeepTalkingTransferActuator.sendEnvelope(payload)(kt)
                } catch {
                    coordinator.failSession(sessionID: sessionID, error: error)
                }
            }
        } onCancel: { [coordinator] in
            coordinator.failSession(sessionID: sessionID, error: CancellationError())
        }
    }
}

extension KeepTalkingTrustActuator {
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func upsertTrustInvitation(
        _ database: any Database,
        contextID: UUID,
        inviterNodeID: UUID,
        recipientNodeID: UUID,
        direction: KeepTalkingTrustInvitationDirection,
        status: KeepTalkingTrustInvitationStatus = .pending,
        lastError: String? = nil
    ) async throws -> KeepTalkingTrustInvitation {
        let context = try await KeepTalkingContextActuator.requireContext(contextID)(database)
        let now = Date.now

        if let existing = try await KeepTalkingTrustInvitation.query(on: database)
            .filter(\.$context.$id, .equal, contextID)
            .filter(\.$inviterNodeID, .equal, inviterNodeID)
            .filter(\.$recipientNodeID, .equal, recipientNodeID)
            .filter(\.$direction, .equal, direction)
            .first()
        {
            existing.status = status
            existing.updatedAt = now
            existing.lastError = lastError
            existing.resolvedAt = status.isTerminal ? now : nil
            try await existing.save(on: database)
            try await applyTrustInvitationRelationSideEffects(
                database,
                context: context,
                inviterNodeID: inviterNodeID,
                recipientNodeID: recipientNodeID,
                direction: direction,
                status: status
            )
            return existing
        }

        let invitation = try KeepTalkingTrustInvitation(
            context: context,
            inviterNodeID: inviterNodeID,
            recipientNodeID: recipientNodeID,
            direction: direction,
            status: status,
            createdAt: now,
            updatedAt: now,
            resolvedAt: status.isTerminal ? now : nil,
            lastError: lastError
        )
        try await invitation.save(on: database)
        try await applyTrustInvitationRelationSideEffects(
            database,
            context: context,
            inviterNodeID: inviterNodeID,
            recipientNodeID: recipientNodeID,
            direction: direction,
            status: status
        )
        return invitation
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func markTrustInvitation(
        _ database: any Database,
        _ invitationID: UUID,
        status: KeepTalkingTrustInvitationStatus,
        lastError: String? = nil
    ) async throws -> KeepTalkingTrustInvitation? {
        guard
            let invitation = try await KeepTalkingTrustInvitation.find(
                invitationID,
                on: database
            )
        else {
            return nil
        }
        invitation.status = status
        invitation.updatedAt = Date.now
        invitation.resolvedAt = status.isTerminal ? invitation.updatedAt : nil
        invitation.lastError = lastError
        try await invitation.save(on: database)
        let context = try await KeepTalkingContextActuator.requireContext(
            invitation.$context.id
        )(database)
        try await applyTrustInvitationRelationSideEffects(
            database,
            context: context,
            inviterNodeID: invitation.inviterNodeID,
            recipientNodeID: invitation.recipientNodeID,
            direction: invitation.direction,
            status: status
        )
        return invitation
    }

    /// Re-establishes the invariant that a pending outgoing invitation exists
    /// only while the invitee still holds at least one grant in that context.
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func reconcilePendingTrustInvitations(
        _ database: any Database,
        from inviterNodeID: UUID,
        to recipientNodeID: UUID,
        in context: KeepTalkingContext?
    ) async throws -> Int {
        return try await withDatabaseLane(.background) {
            guard inviterNodeID != recipientNodeID else { return 0 }

            var query = KeepTalkingTrustInvitation.query(on: database)
                .filter(\.$inviterNodeID, .equal, inviterNodeID)
                .filter(\.$recipientNodeID, .equal, recipientNodeID)
                .filter(\.$direction, .equal, .outgoing)
                .filter(\.$status, .equal, .pending)
            if let contextID = context?.id {
                query = query.filter(\.$context.$id, .equal, contextID)
            }

            var removed = 0
            for invitation in try await query.all() {
                let invitationContext = KeepTalkingContext(id: invitation.$context.id)
                if try await KeepTalkingActionsActuator.holdsAnyGrant(
                    from: inviterNodeID,
                    to: recipientNodeID,
                    in: invitationContext
                )(database) {
                    continue
                }

                try await invitation.delete(on: database)
                try await removePreTrustedContext(
                    database,
                    from: inviterNodeID,
                    to: recipientNodeID,
                    context: invitationContext
                )
                removed += 1
            }
            return removed
        }
    }

    /// Drops every invitation anchored to `nodeID` in either role.
    @KeepTalkingOperation(.public)
    private static func deleteTrustInvitations(
        _ database: any Database,
        involving nodeID: UUID
    ) async throws {
        try await KeepTalkingTrustInvitation.query(on: database)
            .group(.or) { group in
                group.filter(\.$inviterNodeID, .equal, nodeID)
                group.filter(\.$recipientNodeID, .equal, nodeID)
            }
            .delete()
    }

    /// Withdraws the pending outgoing invitation for a pair, leaving any grants
    /// they hold alone.
    @KeepTalkingOperation(.public)
    private static func deletePendingOutgoingTrustInvitations(
        _ database: any Database,
        from inviterNodeID: UUID,
        to recipientNodeID: UUID,
        in context: KeepTalkingContext? = nil
    ) async throws {
        var query = KeepTalkingTrustInvitation.query(on: database)
            .filter(\.$inviterNodeID, .equal, inviterNodeID)
            .filter(\.$recipientNodeID, .equal, recipientNodeID)
            .filter(\.$direction, .equal, .outgoing)
            .filter(\.$status, .equal, .pending)
        if let contextID = context?.id {
            query = query.filter(\.$context.$id, .equal, contextID)
        }
        try await query.delete()
    }

    @KeepTalkingOperation(.public)
    private static func pendingOutgoingTrustInvitation(
        _ database: any Database,
        from inviterNodeID: UUID,
        to recipientNodeID: UUID,
        in contextID: UUID
    ) async throws -> KeepTalkingTrustInvitation? {
        return try await KeepTalkingTrustInvitation.query(on: database)
            .filter(\.$context.$id, .equal, contextID)
            .filter(\.$inviterNodeID, .equal, inviterNodeID)
            .filter(\.$recipientNodeID, .equal, recipientNodeID)
            .filter(\.$direction, .equal, .outgoing)
            .filter(\.$status, .equal, .pending)
            .first()
    }

    @KeepTalkingOperation(.public)
    private static func trustAlreadyCovers(
        _ database: any Database,
        from fromNodeID: UUID,
        to toNodeID: UUID,
        contextID: UUID
    ) async throws -> Bool {
        let context = try await KeepTalkingContextActuator.requireContext(contextID)(database)
        return try await KeepTalkingActionsActuator.preferredTrustedRelation(
            from: fromNodeID,
            to: toNodeID,
            allowing: context
        )(database) != nil
    }

    private static func applyTrustInvitationRelationSideEffects(
        _ database: any Database,
        context: KeepTalkingContext,
        inviterNodeID: UUID,
        recipientNodeID: UUID,
        direction: KeepTalkingTrustInvitationDirection,
        status: KeepTalkingTrustInvitationStatus
    ) async throws {
        guard direction == .outgoing, inviterNodeID != recipientNodeID else {
            return
        }

        switch status {
            case .pending:
                try await ensurePreTrustedRelation(
                    database,
                    from: inviterNodeID,
                    to: recipientNodeID,
                    in: context
                )
            case .declined, .failed:
                try await removePreTrustedContext(
                    database,
                    from: inviterNodeID,
                    to: recipientNodeID,
                    context: context
                )
            case .accepted, .skipped, .established:
                break
        }
    }

    private static func ensurePreTrustedRelation(
        _ database: any Database,
        from fromNodeID: UUID,
        to toNodeID: UUID,
        in context: KeepTalkingContext
    ) async throws {
        let relations = try await KeepTalkingNodeRelation.rows(
            from: fromNodeID,
            to: toNodeID,
            on: database
        )
        if relations.contains(where: { $0.relationship.isTrustedOrOwner }) {
            return
        }

        try await KeepTalkingNode.findOrCreate(fromNodeID, on: database)
        try await KeepTalkingNode.findOrCreate(toNodeID, on: database)
        let relation = try await KeepTalkingNodeRelation.firstOrCreate(
            from: fromNodeID,
            to: toNodeID,
            initial: .preTrusted([context]),
            accepting: { !$0.isTrustedOrOwner },
            on: database
        )
        switch relation.relationship {
            case .preTrusted(let contexts):
                let merged = contexts.merging(context).sortedByID()
                if merged != contexts {
                    relation.relationship = .preTrusted(merged)
                    try await relation.save(on: database)
                }
            case .pending:
                relation.relationship = .preTrusted([context])
                try await relation.save(on: database)
            case .owner, .trusted, .trustedInAllContext:
                return
        }
    }

    private static func removePreTrustedContext(
        _ database: any Database,
        from fromNodeID: UUID,
        to toNodeID: UUID,
        context: KeepTalkingContext
    ) async throws {
        let relations = try await KeepTalkingNodeRelation.rows(
            from: fromNodeID,
            to: toNodeID,
            on: database
        )

        for relation in relations {
            guard case .preTrusted(let contexts) = relation.relationship else {
                continue
            }

            let remaining = contexts.filter { $0 != context }.sortedByID()
            if remaining.isEmpty {
                try await retireEmptyPreTrustedRelation(database, relation)
            } else {
                relation.relationship = .preTrusted(remaining)
                try await relation.save(on: database)
            }
        }
    }

    private static func retireEmptyPreTrustedRelation(
        _ database: any Database,
        _ relation: KeepTalkingNodeRelation
    ) async throws {
        let hasActionRelations =
            try await relation.$actionRelations.query(
                on: database
            ).first() != nil
        let hasAliasRelations =
            try await relation.$aliases.$pivots.query(
                on: database
            ).first() != nil
        let hasIdentityKeys =
            try await relation.$identityKeys.query(
                on: database
            ).first() != nil

        if hasActionRelations || hasAliasRelations || hasIdentityKeys {
            relation.relationship = .pending
            try await relation.save(on: database)
        } else {
            try await relation.delete(on: database)
        }
    }
}

extension Array where Element == KeepTalkingContext {
    fileprivate func merging(_ context: KeepTalkingContext) -> [KeepTalkingContext] {
        contains(context) ? self : self + [context]
    }

    fileprivate func sortedByID() -> [KeepTalkingContext] {
        sorted { lhs, rhs in
            (lhs.id?.uuidString ?? "") < (rhs.id?.uuidString ?? "")
        }
    }
}

extension KeepTalkingTrustInvitationStatus {
    fileprivate var isTerminal: Bool {
        switch self {
            case .pending, .accepted:
                return false
            case .skipped, .declined, .established, .failed:
                return true
        }
    }
}
