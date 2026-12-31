import Foundation

public struct KeepTalkingOwnedDeviceState: Codable, Sendable, Equatable {
    /// A device counts its own revisions, so the same revision is the same state.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.node.id == rhs.node.id && lhs.revision == rhs.revision && lhs.deviceWakeHandles == rhs.deviceWakeHandles
    }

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
    /// Whether every action on the device has to ask first, so its owner's
    /// others can't turn that off. Nil from a build that lets them change no
    /// action settings.
    public let requiresBlockingAuthorisation: Bool?
    public var deviceWakeHandles: [KeepTalkingPushWakeHandle]?
    /// What this device wants pushed from its owner's other devices.
    /// Nil from older builds.
    public var ownDeviceNotifications: KeepTalkingOwnDeviceNotifications?
}

extension KeepTalkingOwnedDeviceState: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .ownedDeviceState }
}
