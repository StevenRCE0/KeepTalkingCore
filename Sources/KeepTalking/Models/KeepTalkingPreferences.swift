import FluentKit
import Foundation

/// What the user has chosen. Every field is optional, so rows stored before a
/// field existed still decode; `KeepTalkingNotificationSettings` has the defaults.
public struct KeepTalkingNotificationPreferences: Codable, Sendable, Equatable {
    public private(set) var level: KeepTalkingNotificationLevel?
    public private(set) var ownAgentReplies: Bool?
    public private(set) var remoteApprovals: Bool?
    public private(set) var contextLevels: [UUID: KeepTalkingNotificationLevel]?
    public private(set) var mutedNodeIDs: Set<UUID>?

    public init() {}

    public mutating func apply(_ change: KeepTalkingPreferenceChange) {
        switch (change.setting, change.scope) {
            case (.notificationLevel(let level), nil):
                self.level = level
            case (.notificationLevel(let level), .context(let contextID)):
                var levels = contextLevels ?? [:]
                levels[contextID] = level
                contextLevels = levels
            case (.ownAgentReplyNotifications(let on), nil):
                ownAgentReplies = on
            case (.remoteApprovalNotifications(let on), nil):
                remoteApprovals = on
            case (.notificationsMuted(true), .node(let nodeID)):
                mutedNodeIDs = (mutedNodeIDs ?? []).union([nodeID])
            case (.notificationsMuted(false), .node(let nodeID)):
                mutedNodeIDs?.remove(nodeID)
            default:
                break
        }
    }
}

/// The node's preferences as they stand. Only transactions change them.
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
