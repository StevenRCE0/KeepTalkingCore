import FluentKit
import Foundation

/// What notifications this device wants to receive from the user's own devices.
/// Stored per device and never synced as a shared preference; every field is
/// optional so older rows still decode, with defaults of approvals only.
public struct KeepTalkingOwnDeviceNotifications: Codable, Sendable, Equatable, Hashable {
    public var messages: Bool?
    public var agentReplies: Bool?
    public var approvals: Bool?

    public init(
        messages: Bool? = nil,
        agentReplies: Bool? = nil,
        approvals: Bool? = nil
    ) {
        self.messages = messages
        self.agentReplies = agentReplies
        self.approvals = approvals
    }

    public var receivesMessages: Bool { messages ?? false }
    public var receivesAgentReplies: Bool { agentReplies ?? false }
    public var receivesApprovals: Bool { approvals ?? true }

    public func receives(_ sender: KeepTalkingContextMessage.Sender) -> Bool {
        switch sender {
            case .node: receivesMessages
            case .autonomous: receivesAgentReplies
        }
    }
}

/// What the user has chosen. Every field is optional, so rows stored before a
/// field existed still decode; `KeepTalkingNotificationSettings` has the defaults.
public struct KeepTalkingNotificationPreferences: Codable, Sendable, Equatable {
    public private(set) var level: KeepTalkingNotificationLevel?
    public private(set) var contextLevels: [UUID: KeepTalkingNotificationLevel]?
    public private(set) var mutedNodeIDs: Set<UUID>?
    /// Per-device; changed locally and never carried in a preference transaction.
    public var ownDevices: KeepTalkingOwnDeviceNotifications?

    public init() {}

    public mutating func apply(_ change: KeepTalkingPreferenceChange) {
        switch (change.setting, change.scope) {
            case (.notificationLevel(let level), nil):
                self.level = level
            case (.notificationLevel(let level), .context(let contextID)):
                var levels = contextLevels ?? [:]
                levels[contextID] = level
                contextLevels = levels
            case (.notificationsMuted(true), .node(let nodeID)):
                mutedNodeIDs = (mutedNodeIDs ?? []).union([nodeID])
            case (.notificationsMuted(false), .node(let nodeID)):
                mutedNodeIDs?.remove(nodeID)
            default:
                break
        }
    }
}

/// The node's preferences as they stand.
public final class KeepTalkingPreferences: Model, @unchecked Sendable {
    public static let schema = "kt_preferences"

    @ID(custom: "node", generatedBy: .user)
    public var id: UUID?

    @OptionalField(key: "notifications")
    public internal(set) var notifications: KeepTalkingNotificationPreferences?

    public init() {}

    init(nodeID: UUID) {
        self.id = nodeID
    }
}
