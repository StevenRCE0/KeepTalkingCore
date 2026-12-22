import Foundation

public struct KeepTalkingPeerInvite: Codable, Sendable, Equatable {
    public let id: UUID
    public let inviter: UUID
    public var inviterName: String? = nil
    public var invitee: UUID? = nil
    public let endpointID: Data
    public let relayURL: String?
    public let addresses: [String]
    public let secret: Data
    public let expiresAt: Date

    public var isExpired: Bool { expiresAt <= .now }
}

public struct KeepTalkingPeerInviteOffer: Sendable, Equatable, Identifiable {
    public let invite: KeepTalkingPeerInvite
    public let isConfirming: Bool

    public var id: UUID { invite.id }
}

public struct KeepTalkingPeerInviteClaim: Codable, Sendable, Equatable, Identifiable {
    public let inviteID: UUID
    public let nodeID: UUID
    public let name: String?

    public var id: UUID { inviteID }
}

public struct KeepTalkingPeerInviteAcceptance: Sendable, Equatable, Identifiable {
    public let invite: KeepTalkingPeerInvite
    public let awaitsConfirmation: Bool

    public var id: UUID { invite.id }
}

public struct KeepTalkingPeerInviteState: Sendable, Equatable {
    public static let empty = KeepTalkingPeerInviteState()

    public var offers: [KeepTalkingPeerInviteOffer] = []
    public var claims: [KeepTalkingPeerInviteClaim] = []
    public var acceptances: [KeepTalkingPeerInviteAcceptance] = []
}

public struct KeepTalkingPeerInviteFailure: Sendable, Equatable {
    public let invite: KeepTalkingPeerInvite
    public let reason: String
}

public struct KeepTalkingPeerInviteEnvelope: Codable, Sendable, Equatable {
    public let context: UUID
    public let invite: KeepTalkingPeerInvite
    public var claimingSlot: UUID? = nil
}

public struct KeepTalkingPeerInviteReceived: Sendable, Equatable {
    public let contextID: UUID
    public let invite: KeepTalkingPeerInvite
    public let claimingSlot: UUID?
}

extension KeepTalkingPeerInviteEnvelope: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .peerInvite }
    public var targetPeerNodeID: UUID? { invite.invitee }
    public var transportContextID: UUID? { context }
}
