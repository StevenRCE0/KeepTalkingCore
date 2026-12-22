#if canImport(IrohLib)
import Crypto
import Foundation

extension KeepTalkingPeerClient {
    struct SettledInvite: Sendable {
        let secret: Data
        let claimant: KeepTalkingPeerInviteHello
        let reply: Task<Data?, Never>
    }

    private enum ClaimDecision: Sendable {
        case connect(KeepTalkingPeerInviteBook.Offer)
        case wait
        case refuse(KeepTalkingPeerInviteReply.Refusal?)
    }

    private static let refusedFrame = Data()
    private static let confirmationPoll: Duration = .seconds(2)
    private static let longestRetry: Duration = .seconds(30)
    private static let settledLifetime: Duration = .seconds(120)

    // MARK: - Inviting

    /// Leave `invitee` out for an invite that whoever holds it may use, once; `confirming` then asks here before
    /// connecting them.
    public func createInvite(
        for invitee: UUID? = nil,
        in contextID: UUID? = nil,
        confirming: Bool = false,
        lifetime: Duration = .seconds(600)
    ) async throws -> KeepTalkingPeerInvite {
        let address = try await openInvites()
        let invite = KeepTalkingPeerInvite(
            id: UUID(),
            inviter: localNodeID,
            inviterName: try await sharedName(in: contextID),
            invitee: invitee,
            endpointID: address.endpointID,
            relayURL: address.relayURL,
            addresses: invitee == nil && address.relayURL != nil ? [] : address.addresses,
            secret: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) },
            expiresAt: .now.addingTimeInterval(TimeInterval(lifetime.components.seconds))
        )
        try await inviteBook.update {
            $0.offers[invite.id] = .init(invite: invite, contextID: contextID, asksFirst: confirming)
        }
        retireWhenExpired(invite)
        log("invited \(invitee.map(Self.short) ?? "whoever holds the link")")

        return invite
    }

    public func withdrawInvite(_ id: UUID) async throws {
        try await inviteBook.update { $0.offers[id] = nil }
        await closeInvitesIfIdle()
    }

    public func answerClaim(of nodeID: UUID, on inviteID: UUID, approve: Bool) async throws {
        try await inviteBook.update { record in
            guard var offer = record.offers[inviteID], let claimant = offer.claimant, claimant.nodeID == nodeID else {
                throw KeepTalkingPeerClientError.inviteExpired
            }
            if approve {
                offer.isApproved = true
            } else {
                offer.declined.append(claimant.publicKey)
                offer.claimant = nil
            }
            record.offers[inviteID] = offer
        }
    }

    // MARK: - Accepting

    /// Returns once the invite is saved. It is then tried until it connects or fails for good, across restarts; the
    /// outcome arrives on `connections` or `inviteFailures`.
    public func acceptInvite(_ invite: KeepTalkingPeerInvite, in contextID: UUID? = nil) async throws {
        guard invite.inviter != localNodeID else { throw KeepTalkingPeerClientError.inviteFromThisDevice }
        guard invite.invitee == nil || invite.invitee == localNodeID else {
            throw KeepTalkingPeerClientError.inviteNotForThisDevice
        }
        guard !invite.isExpired else { throw KeepTalkingPeerClientError.inviteExpired }
        guard try await mayConnect(invite.inviter, through: invite) else {
            throw KeepTalkingPeerClientError.alreadyTrusted
        }
        let acceptance = try await inviteBook.update { record in
            if let known = record.acceptances[invite.id], known.invite == invite { return known }
            let acceptance = KeepTalkingPeerInviteBook.Acceptance(
                invite: invite,
                contextID: contextID,
                privateKey: Data(Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
            )
            record.acceptances[invite.id] = acceptance

            return acceptance
        }
        pursue(acceptance)
    }

    public func abandonInvite(_ id: UUID) async throws {
        state.withLockedValue { $0.acceptances.removeValue(forKey: id) }?.cancel()
        try await inviteBook.update { $0.acceptances[id] = nil }
    }

    func resumeInvites() async {
        do {
            let record = try await inviteBook.load()
            record.acceptances.values.forEach(pursue)
            guard !record.offers.isEmpty else { return }
            _ = try await openInvites()
            for offer in record.offers.values { retireWhenExpired(offer.invite) }
            log("resumed \(record.offers.count) invite(s)")
        } catch {
            log("resuming invites failed: \(error.localizedDescription)")
        }
    }

    private func pursue(_ acceptance: KeepTalkingPeerInviteBook.Acceptance) {
        let id = acceptance.invite.id
        state.withLockedValue { state in
            guard !state.stopped, state.acceptances[id] == nil else { return }
            state.acceptances[id] = Task { [weak self] in
                await self?.connect(through: acceptance)
                guard !Task.isCancelled, let self else { return }
                _ = self.state.withLockedValue { $0.acceptances.removeValue(forKey: id) }
            }
        }
    }

    private func connect(through acceptance: KeepTalkingPeerInviteBook.Acceptance) async {
        let invite = acceptance.invite
        var retry = Self.confirmationPoll
        while !Task.isCancelled {
            do {
                guard !invite.isExpired else { throw KeepTalkingPeerClientError.inviteExpired }
                if try await attempt(acceptance) { return }
                retry = Self.confirmationPoll
            } catch is CancellationError {
                return
            } catch let error as KeepTalkingPeerClientError {
                return await giveUp(on: invite, because: error)
            } catch let error as KeepTalkingPeerInviteCrypto.InviteError {
                return await giveUp(on: invite, because: error)
            } catch {
                log("reaching \(Self.short(invite.inviter)) failed: \(error.localizedDescription)")
                retry = min(retry * 2, Self.longestRetry)
            }
            try? await Task.sleep(for: retry)
        }
    }

    private func giveUp(on invite: KeepTalkingPeerInvite, because error: any Error) async {
        guard !Task.isCancelled else { return }
        await forgetAcceptance(invite.id)
        log("invite from \(Self.short(invite.inviter)) failed: \(error.localizedDescription)")
        signals.inviteFailures.send(.init(invite: invite, reason: error.localizedDescription))
    }

    /// False while the inviter still has to confirm.
    private func attempt(_ acceptance: KeepTalkingPeerInviteBook.Acceptance) async throws -> Bool {
        let invite = acceptance.invite
        guard let host = state.withLockedValue({ $0.host }) else { throw CancellationError() }
        let localKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: acceptance.privateKey)
        let hello = KeepTalkingPeerInviteHello(
            nodeID: localNodeID,
            publicKey: localKey.publicKey.rawRepresentation,
            name: try await sharedName(in: acceptance.contextID)
        )
        let frame = try await host.exchangeInvite(
            at: .init(endpointID: invite.endpointID, relayURL: invite.relayURL, addresses: invite.addresses),
            frame: KeepTalkingPeerInviteCrypto.seal(hello, .hello, invite: invite.id, secret: invite.secret)
        )
        guard !frame.isEmpty else { throw KeepTalkingPeerClientError.inviteRefused }
        guard
            let reply = try? KeepTalkingPeerInviteCrypto.openReply(frame, invite: invite.id, secret: invite.secret)
        else { throw KeepTalkingPeerInviteCrypto.InviteError.malformedFrame }
        guard reply.nodeID == invite.inviter else { throw KeepTalkingPeerInviteCrypto.InviteError.wrongNode }
        switch reply.refusal {
            case .declined: throw KeepTalkingPeerClientError.inviteDeclined
            case .alreadyTrusted: throw KeepTalkingPeerClientError.alreadyTrustedByInviter
            case nil: break
        }
        guard let remotePublicKey = reply.publicKey else {
            try await inviteBook.update { $0.acceptances[invite.id]?.awaitsConfirmation = true }

            return false
        }
        guard try await mayConnect(invite.inviter, through: invite) else {
            throw KeepTalkingPeerClientError.alreadyTrusted
        }
        try await KeepTalkingNodesActuator.connectPeer(
            node: invite.inviter,
            localPrivateKey: localKey,
            remotePublicKey: remotePublicKey,
            localNodeID: localNodeID,
            keychain: keychain
        )(localStore.database)
        await forgetAcceptance(invite.id)
        await connected(
            invite.inviter,
            named: reply.name,
            as: .init(nodeID: invite.inviter, inviteID: invite.id, contextID: acceptance.contextID, asInviter: false)
        )

        return true
    }

    private func forgetAcceptance(_ id: UUID) async {
        do {
            try await inviteBook.update { $0.acceptances[id] = nil }
        } catch {
            log("forgetting invite \(Self.short(id)) failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Answering

    /// Nil drops the connection, so the other side tries again.
    func answerInvite(_ frame: Data) async -> Data? {
        guard let id = KeepTalkingPeerInviteCrypto.inviteID(of: frame) else { return Self.refusedFrame }
        if let settled = state.withLockedValue({ $0.settledInvites[id] }) {
            return await repeatReply(of: settled, to: frame, invite: id)
        }
        do {
            guard let offer = try await inviteBook.load().offers[id], !offer.invite.isExpired,
                let hello = try? KeepTalkingPeerInviteCrypto.openHello(frame, invite: id, secret: offer.invite.secret),
                offer.invite.invitee == nil || offer.invite.invitee == hello.nodeID, hello.nodeID != localNodeID
            else {
                log("refused an invite answer")

                return Self.refusedFrame
            }
            switch try await decide(on: hello, invite: offer.invite) {
                case .connect(let offer):
                    return await settle(offer, with: hello)
                case .wait:
                    return try seal(.init(nodeID: localNodeID), for: offer.invite)
                case .refuse(nil):
                    return Self.refusedFrame
                case .refuse(let refusal):
                    return try seal(.init(nodeID: localNodeID, refusal: refusal), for: offer.invite)
            }
        } catch {
            log("answering an invite failed: \(error.localizedDescription)")

            return nil
        }
    }

    private func decide(
        on hello: KeepTalkingPeerInviteHello,
        invite: KeepTalkingPeerInvite
    ) async throws -> ClaimDecision {
        guard try await mayConnect(hello.nodeID, through: invite) else { return .refuse(.alreadyTrusted) }

        return try await inviteBook.update { record in
            guard var offer = record.offers[invite.id] else { return .refuse(nil) }
            guard !offer.declined.contains(hello.publicKey) else { return .refuse(.declined) }
            if offer.asksFirst {
                guard let claimant = offer.claimant else {
                    offer.claimant = hello
                    record.offers[invite.id] = offer

                    return .wait
                }
                guard offer.isApproved, claimant.isSameClaimant(as: hello) else { return .wait }
            }
            record.offers[invite.id] = nil

            return .connect(offer)
        }
    }

    private func settle(
        _ offer: KeepTalkingPeerInviteBook.Offer,
        with hello: KeepTalkingPeerInviteHello
    ) async -> Data? {
        let id = offer.invite.id
        let reply = Task { await self.welcome(hello, to: offer) }
        state.withLockedValue {
            $0.settledInvites[id] = SettledInvite(secret: offer.invite.secret, claimant: hello, reply: reply)
        }
        spawn { client in
            guard (try? await Task.sleep(for: Self.settledLifetime)) != nil else { return }
            _ = client.state.withLockedValue { $0.settledInvites.removeValue(forKey: id) }
            await client.closeInvitesIfIdle()
        }

        return await reply.value
    }

    private func repeatReply(of settled: SettledInvite, to frame: Data, invite id: UUID) async -> Data? {
        guard let hello = try? KeepTalkingPeerInviteCrypto.openHello(frame, invite: id, secret: settled.secret),
            hello.isSameClaimant(as: settled.claimant)
        else { return Self.refusedFrame }

        return await settled.reply.value
    }

    private func welcome(
        _ hello: KeepTalkingPeerInviteHello,
        to offer: KeepTalkingPeerInviteBook.Offer
    ) async -> Data? {
        let invite = offer.invite
        do {
            let localKey = Curve25519.KeyAgreement.PrivateKey()
            let welcome = try seal(
                .init(
                    nodeID: localNodeID,
                    publicKey: localKey.publicKey.rawRepresentation,
                    name: try await sharedName(in: offer.contextID)
                ),
                for: invite
            )
            try await KeepTalkingNodesActuator.connectPeer(
                node: hello.nodeID,
                localPrivateKey: localKey,
                remotePublicKey: hello.publicKey,
                localNodeID: localNodeID,
                keychain: keychain
            )(localStore.database)
            await connected(
                hello.nodeID,
                named: hello.name,
                as: .init(nodeID: hello.nodeID, inviteID: invite.id, contextID: offer.contextID, asInviter: true)
            )

            return welcome
        } catch {
            log("connecting \(Self.short(hello.nodeID)) failed: \(error.localizedDescription)")
            _ = state.withLockedValue { $0.settledInvites.removeValue(forKey: invite.id) }
            do {
                try await inviteBook.update { $0.offers[invite.id] = offer }
            } catch {
                log("restoring invite \(Self.short(invite.id)) failed: \(error.localizedDescription)")
            }

            return nil
        }
    }

    private func seal(_ reply: KeepTalkingPeerInviteReply, for invite: KeepTalkingPeerInvite) throws -> Data {
        try KeepTalkingPeerInviteCrypto.seal(reply, .welcome, invite: invite.id, secret: invite.secret)
    }

    // MARK: - Both sides

    /// Node IDs in an exchange are only claims, and connecting replaces the keys held for one. An invite may therefore
    /// never stand in for an owned device, and one open to anyone may not stand in for a trusted node either.
    private func mayConnect(_ nodeID: UUID, through invite: KeepTalkingPeerInvite) async throws -> Bool {
        let relationship = try await KeepTalkingNodeRelation.strongest(
            from: localNodeID,
            to: nodeID,
            on: localStore.database
        )?.relationship
        switch relationship {
            case .owner: return false
            case .trusted: return invite.invitee != nil
            case .seen, nil: return true
        }
    }

    /// A conversation has its own say in which names are shared there.
    private func sharedName(in contextID: UUID?) async throws -> String? {
        guard contextID == nil else { return nil }

        return try await KeepTalkingNodesActuator.ownedGlobalAlias(
            localNodeID: localNodeID,
            revision: KeepTalkingNodeStatus.nextRevision()
        )(localStore.database).name
    }

    private func connected(_ nodeID: UUID, named name: String?, as connection: KeepTalkingPeerConnection) async {
        do {
            if name != nil {
                try await KeepTalkingNodesActuator.receiveGlobalAlias(
                    KeepTalkingSharedAlias(contextID: nil, name: name, appearance: nil, revision: 1),
                    from: nodeID
                )(identity)
            }
        } catch {
            log("keeping \(Self.short(nodeID))'s name failed: \(error.localizedDescription)")
        }
        do {
            try await reloadPeers()
        } catch {
            log("reloading peers after connecting failed: \(error.localizedDescription)")
        }
        log("connected \(Self.short(nodeID))")
        signals.connections.send(connection)
    }

    private func openInvites() async throws -> KeepTalkingIrohDirectHost.InviteAddress {
        guard let host = state.withLockedValue({ $0.host }) else { throw KeepTalkingPeerClientError.notStarted }

        return try await host.openInvites(key: try await inviteBook.load().endpointKey) { [weak self] frame in
            await self?.answerInvite(frame)
        }
    }

    private func retireWhenExpired(_ invite: KeepTalkingPeerInvite) {
        spawn { client in
            let remaining = max(0, invite.expiresAt.timeIntervalSinceNow)
            guard (try? await Task.sleep(for: .seconds(remaining))) != nil else { return }
            do {
                try await client.withdrawInvite(invite.id)
            } catch {
                client.log("retiring invite \(Self.short(invite.id)) failed: \(error.localizedDescription)")
            }
        }
    }

    private func closeInvitesIfIdle() async {
        guard let record = try? await inviteBook.load(), record.offers.isEmpty else { return }
        let host = state.withLockedValue { state in state.settledInvites.isEmpty ? state.host : nil }
        await host?.closeInvites()
    }
}
#endif
