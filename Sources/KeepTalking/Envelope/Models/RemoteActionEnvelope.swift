import Foundation

public enum KeepTalkingRemoteActionMutation: Codable, Sendable, Equatable {
    case grant(actionID: UUID, nodeID: UUID, contextID: UUID?, permission: KeepTalkingActionScope?)
    case revoke(actionID: UUID, nodeID: UUID, contextID: UUID?)
    case revokeGrant(grantID: UUID, contextID: UUID?)
    case setGrantPermission(grantID: UUID, permission: KeepTalkingActionScope?)
    case setDisabled(actionID: UUID, disabled: Bool)
    case setBlockingAuthorisation(actionID: UUID, blocking: Bool)
    case stopExecution(requestID: UUID)
    case answerApproval(card: UUID, contextID: UUID, answer: KeepTalkingApprovalAnswer)
}

public struct KeepTalkingRemoteActionResult: Codable, Sendable, Equatable {
    public let request: UUID
    public var error: String?
    public var parameters: [String: String]?
}

public enum KeepTalkingRemoteActionEnvelope: Codable, Sendable {
    case mutate(id: UUID, mutation: KeepTalkingRemoteActionMutation)
    case approvalParameters(id: UUID, card: UUID, contextID: UUID)
    case result(KeepTalkingRemoteActionResult)
    case approvalSettled(KeepTalkingApprovalSettlement)
}

extension KeepTalkingRemoteActionEnvelope: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .remoteAction }
}
