import Foundation

/// A seat on someone's AI plan, offered over the direct link. `endpoint` is
/// the plan service that minted it; any service implementing the sharing
/// routes can, so nothing here names one.
public struct KeepTalkingPlanShareOffer: Codable, Sendable, Equatable, Identifiable {
    public let endpoint: URL
    public let inviteID: UUID
    public let secret: String
    public let tier: String
    public let monthlyCap: Int64?
    public let expiresAt: Date

    public var id: UUID { inviteID }
    public var isExpired: Bool { expiresAt <= .now }

    public init(endpoint: URL, inviteID: UUID, secret: String, tier: String, monthlyCap: Int64?, expiresAt: Date) {
        self.endpoint = endpoint
        self.inviteID = inviteID
        self.secret = secret
        self.tier = tier
        self.monthlyCap = monthlyCap
        self.expiresAt = expiresAt
    }
}

public enum KeepTalkingPlanShareEnvelope: Codable, Sendable, Equatable {
    case offer(KeepTalkingPlanShareOffer)
    case response(inviteID: UUID, accepted: Bool)
    case revoke(inviteID: UUID)
    /// Advisory: a share between the two changed at `endpoint`; refresh it.
    case membershipChanged(endpoint: URL)
}

public struct KeepTalkingPlanShareDelivery: Sendable, Equatable {
    public let nodeID: UUID
    public let envelope: KeepTalkingPlanShareEnvelope

    public init(nodeID: UUID, envelope: KeepTalkingPlanShareEnvelope) {
        self.nodeID = nodeID
        self.envelope = envelope
    }
}

extension KeepTalkingPlanShareEnvelope: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .planShare }
}
