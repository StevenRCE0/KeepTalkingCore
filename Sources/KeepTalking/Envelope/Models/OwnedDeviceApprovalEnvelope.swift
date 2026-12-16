import Foundation

public enum KeepTalkingOwnedApprovalRequest: Codable, Sendable, Equatable {
    case answer(card: UUID, contextID: UUID, approve: Bool)
    case details(card: UUID, contextID: UUID)
}

public struct KeepTalkingOwnedApprovalResult: Codable, Sendable, Equatable {
    public let request: UUID
    public let state: KeepTalkingContextMessage.AgentTurnContinuationState?
    public let parameters: [String: String]?
    public let error: String?
}

public struct KeepTalkingApprovalAsk: Codable, Sendable, Hashable {
    public let card: UUID
    public let contextID: UUID
    public let hostNodeID: UUID
    public let callerNodeID: UUID
    public let actionID: UUID
    public let actionDescription: String
    public let parameters: [String: String]
    public let expiry: Date
}

public struct KeepTalkingApprovalSettlement: Codable, Sendable, Hashable {
    public let card: UUID
    public let contextID: UUID
    public let hostNodeID: UUID
    public let state: KeepTalkingContextMessage.AgentTurnContinuationState
    public let decidedBy: UUID?
}

public enum KeepTalkingOwnedApprovalEnvelope: Codable, Sendable {
    case request(id: UUID, request: KeepTalkingOwnedApprovalRequest)
    case result(KeepTalkingOwnedApprovalResult)
    case settled(KeepTalkingApprovalSettlement)
}

extension KeepTalkingOwnedApprovalEnvelope: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .ownedDeviceApproval }
}
