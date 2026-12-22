#if canImport(IrohLib)
import Foundation

/// The invites this device made and accepted, kept in the keychain because each one carries a secret.
actor KeepTalkingPeerInviteBook {
    struct Offer: Codable, Sendable, Equatable {
        let invite: KeepTalkingPeerInvite
        let contextID: UUID?
        let asksFirst: Bool
        var claimant: KeepTalkingPeerInviteHello?
        var isApproved = false
        var declined: [Data] = []
    }

    struct Acceptance: Codable, Sendable, Equatable {
        let invite: KeepTalkingPeerInvite
        let contextID: UUID?
        let privateKey: Data
        var awaitsConfirmation = false
    }

    struct Record: Codable, Sendable, Equatable {
        var endpointKey = KeepTalkingIrohDirectHost.makeInviteKey()
        var offers: [UUID: Offer] = [:]
        var acceptances: [UUID: Acceptance] = [:]

        mutating func dropExpired() {
            offers = offers.filter { !$0.value.invite.isExpired }
            acceptances = acceptances.filter { !$0.value.invite.isExpired }
        }

        var published: KeepTalkingPeerInviteState {
            KeepTalkingPeerInviteState(
                offers: offers.values
                    .sorted { $0.invite.expiresAt < $1.invite.expiresAt }
                    .map { .init(invite: $0.invite, isConfirming: $0.asksFirst) },
                claims: offers.values
                    .filter { !$0.isApproved }
                    .sorted { $0.invite.expiresAt < $1.invite.expiresAt }
                    .compactMap { offer in
                        offer.claimant.map {
                            KeepTalkingPeerInviteClaim(inviteID: offer.invite.id, nodeID: $0.nodeID, name: $0.name)
                        }
                    },
                acceptances: acceptances.values
                    .sorted { $0.invite.expiresAt < $1.invite.expiresAt }
                    .map { .init(invite: $0.invite, awaitsConfirmation: $0.awaitsConfirmation) }
            )
        }
    }

    private let key: KeepTalkingKeychainKey
    private let keychain: any KeepTalkingKeychainStore
    private let publish: @Sendable (KeepTalkingPeerInviteState) -> Void
    private var record: Record?
    private var saving: Task<Void, any Error>?

    init(
        nodeID: UUID,
        keychain: any KeepTalkingKeychainStore,
        publish: @escaping @Sendable (KeepTalkingPeerInviteState) -> Void
    ) {
        key = .peerInvites(nodeID: nodeID)
        self.keychain = keychain
        self.publish = publish
    }

    func load() async throws -> Record {
        if let record { return record }
        let stored = try await keychain.get(key)
        if let record { return record }
        var loaded = try stored.map { try JSONDecoder().decode(Record.self, from: $0) } ?? Record()
        loaded.dropExpired()
        record = loaded
        publish(loaded.published)

        return loaded
    }

    func update<Result: Sendable>(_ change: @Sendable (inout Record) throws -> Result) async throws -> Result {
        let loaded = try await load()
        var next = record ?? loaded
        let result = try change(&next)
        guard next != record else { return result }
        let data = try JSONEncoder().encode(next)
        record = next
        publish(next.published)
        let save = Task { [saving, keychain, key] in
            _ = await saving?.result
            try await keychain.set(key, value: data)
        }
        saving = save
        try await save.value

        return result
    }
}
#endif
