import Foundation

public enum KeepTalkingOwnedDeviceCommand: Codable, Sendable, Equatable {
    case grant(actionID: UUID, nodeID: UUID, contextID: UUID?, permission: KeepTalkingActionScope?)
    case revoke(actionID: UUID, nodeID: UUID, contextID: UUID?)
    case revokeGrant(grantID: UUID, contextID: UUID?)
    case setGrantPermission(grantID: UUID, permission: KeepTalkingActionScope?)
    case stopExecution(requestID: UUID)
}

public struct KeepTalkingOwnedDeviceManageResult: Codable, Sendable, Equatable {
    public let request: UUID
    public let error: String?
}

public enum KeepTalkingOwnedDeviceManageEnvelope: Codable, Sendable {
    case request(id: UUID, command: KeepTalkingOwnedDeviceCommand)
    case result(KeepTalkingOwnedDeviceManageResult)
}

extension KeepTalkingOwnedDeviceManageEnvelope: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .ownedDeviceManage }
}
