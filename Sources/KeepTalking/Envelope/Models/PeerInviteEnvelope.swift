import Foundation

public struct KeepTalkingPeerInvite: Codable, Sendable, Equatable {
    public let id: UUID
    public let inviter: UUID
    public let invitee: UUID
    public let endpointID: Data
    public let relayURL: String?
    public let addresses: [String]
    public let secret: Data
    public let expiresAt: Date

    public var isExpired: Bool { expiresAt <= .now }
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
