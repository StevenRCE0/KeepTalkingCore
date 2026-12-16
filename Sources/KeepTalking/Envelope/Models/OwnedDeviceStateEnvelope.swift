import Foundation

public struct KeepTalkingOwnedDeviceState: Codable, Sendable {
    public struct TrustedNode: Codable, Sendable, Equatable {
        public let nodeID: UUID
        public let relationship: KeepTalkingRelationship
        public let name: String?
    }

    public struct Grant: Codable, Sendable {
        public let grantID: UUID?
        public let actionID: UUID
        public let nodeID: UUID
        public let approvingContext: KeepTalkingNodeRelationApprovingContext
        public let permission: KeepTalkingActionScope?
        public let wakeHandles: [KeepTalkingPushWakeHandle]?
    }

    public let node: KeepTalkingNode
    public let revision: UInt64
    public let actions: [KeepTalkingAdvertisedAction]
    public let trustedNodes: [TrustedNode]
    public let grants: [Grant]
    public let alias: KeepTalkingSharedAlias?
    public var deviceWakeHandles: [KeepTalkingPushWakeHandle]?
}

extension KeepTalkingOwnedDeviceState: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .ownedDeviceState }
}
