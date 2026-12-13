#if canImport(IrohLib)
import Crypto
import Foundation

extension KeepTalkingPeerClient {
    struct PendingInvite: Sendable {
        let invite: KeepTalkingPeerInvite
        let scope: KeepTalkingNodeTrustScope
        let contextID: UUID?
    }

    public func createInvite(
        for invitee: UUID,
        scope: KeepTalkingNodeTrustScope,
        in contextID: UUID? = nil,
        lifetime: Duration = .seconds(600)
    ) async throws -> KeepTalkingPeerInvite {
        guard let host = state.withLockedValue({ $0.host }) else { throw KeepTalkingPeerClientError.notStarted }
        let address = try await host.openInvites { [weak self] frame in
            await self?.answerInvite(frame)
        }
        let invite = KeepTalkingPeerInvite(
            id: UUID(),
            inviter: localNodeID,
            invitee: invitee,
            endpointID: address.endpointID,
            relayURL: address.relayURL,
            addresses: address.addresses,
            secret: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) },
            expiresAt: .now.addingTimeInterval(TimeInterval(lifetime.components.seconds))
        )
        state.withLockedValue {
            $0.invites[invite.id] = PendingInvite(invite: invite, scope: scope, contextID: contextID)
        }
        spawn { client in
            try? await Task.sleep(for: lifetime)
            await client.retireInvite(invite.id)
        }
        log("invited \(Self.short(invitee))")
        return invite
    }

    public func acceptInvite(
        _ invite: KeepTalkingPeerInvite,
        scope: KeepTalkingNodeTrustScope,
        in contextID: UUID? = nil
    ) async throws {
        guard invite.invitee == localNodeID else { throw KeepTalkingPeerClientError.inviteNotForThisDevice }
        guard !invite.isExpired else { throw KeepTalkingPeerClientError.inviteExpired }
        guard let host = state.withLockedValue({ $0.host }) else { throw KeepTalkingPeerClientError.notStarted }
        let localKey = Curve25519.KeyAgreement.PrivateKey()
        let hello = try KeepTalkingPeerInviteCrypto.seal(
            KeepTalkingPeerInviteHello(nodeID: localNodeID, publicKey: localKey.publicKey.rawRepresentation),
            .hello,
            invite: invite.id,
            secret: invite.secret
        )
        let reply = try await host.exchangeInvite(
            at: .init(endpointID: invite.endpointID, relayURL: invite.relayURL, addresses: invite.addresses),
            frame: hello
        )
        let welcome = try KeepTalkingPeerInviteCrypto.open(reply, .welcome, invite: invite.id, secret: invite.secret)
        guard welcome.nodeID == invite.inviter else { throw KeepTalkingPeerInviteCrypto.InviteError.wrongNode }
        try await KeepTalkingNodesActuator.connectPeer(
            node: invite.inviter,
            scope: scope,
            localPrivateKey: localKey,
            remotePublicKey: welcome.publicKey,
            localNodeID: localNodeID,
            keychain: keychain
        )(localStore.database)
        await connected(invite.inviter, inviteID: invite.id, contextID: contextID, asInviter: false)
    }

    func answerInvite(_ frame: Data) async -> Data? {
        guard let id = KeepTalkingPeerInviteCrypto.inviteID(of: frame),
            let pending = state.withLockedValue({ $0.invites[id] }), !pending.invite.isExpired,
            let hello = try? KeepTalkingPeerInviteCrypto.open(frame, .hello, invite: id, secret: pending.invite.secret),
            hello.nodeID == pending.invite.invitee,
            state.withLockedValue({ $0.invites.removeValue(forKey: id) }) != nil
        else {
            log("refused an invite answer")
            return nil
        }
        do {
            let localKey = Curve25519.KeyAgreement.PrivateKey()
            try await KeepTalkingNodesActuator.connectPeer(
                node: hello.nodeID,
                scope: pending.scope,
                localPrivateKey: localKey,
                remotePublicKey: hello.publicKey,
                localNodeID: localNodeID,
                keychain: keychain
            )(localStore.database)
            let welcome = try KeepTalkingPeerInviteCrypto.seal(
                KeepTalkingPeerInviteHello(nodeID: localNodeID, publicKey: localKey.publicKey.rawRepresentation),
                .welcome,
                invite: id,
                secret: pending.invite.secret
            )
            await connected(hello.nodeID, inviteID: id, contextID: pending.contextID, asInviter: true)
            return welcome
        } catch {
            log("connecting \(Self.short(hello.nodeID)) failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func connected(_ nodeID: UUID, inviteID: UUID, contextID: UUID?, asInviter: Bool) async {
        do {
            try await reloadPeers()
        } catch {
            log("reloading peers after connecting failed: \(error.localizedDescription)")
        }
        log("connected \(Self.short(nodeID))")
        signals.connections.send(
            KeepTalkingPeerConnection(nodeID: nodeID, inviteID: inviteID, contextID: contextID, asInviter: asInviter)
        )
    }

    private func retireInvite(_ id: UUID) async {
        _ = state.withLockedValue { $0.invites.removeValue(forKey: id) }
        await closeInvitesIfIdle()
    }

    private func closeInvitesIfIdle() async {
        let host = state.withLockedValue { state in state.invites.isEmpty ? state.host : nil }
        await host?.closeInvites()
    }
}
#endif
