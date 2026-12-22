import Foundation

public enum KeepTalkingApprovalAnswer: String, Codable, Sendable {
    case deny
    /// Covers the caller's later calls of the action in the same agent run too.
    case approve
    /// Covers this one call.
    case approveStep

    public var approves: Bool { self != .deny }

    var cardState: KeepTalkingContextMessage.AgentTurnContinuationState { approves ? .fulfilled : .rejected }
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
    public let offersRun: Bool?
}

public struct KeepTalkingApprovalSettlement: Codable, Sendable, Hashable {
    public let card: UUID
    public let contextID: UUID
    public let hostNodeID: UUID
    public let state: KeepTalkingContextMessage.AgentTurnContinuationState
    public let decidedBy: UUID?
}
