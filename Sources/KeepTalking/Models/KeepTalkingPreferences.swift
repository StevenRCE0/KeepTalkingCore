import FluentKit
import Foundation

public struct KeepTalkingNotificationPreferences: Codable, Sendable, Equatable {
    public private(set) var level = KeepTalkingNotificationLevel.everything
    public private(set) var alertsForOwnAgentReplies = true
    public private(set) var alertsForRemoteApprovals = true
    public private(set) var contextLevels: [UUID: KeepTalkingNotificationLevel] = [:]
    public private(set) var mutedNodeIDs: Set<UUID> = []

    public init() {}

    public func level(in contextID: UUID) -> KeepTalkingNotificationLevel {
        contextLevels[contextID] ?? level
    }

    public mutating func apply(_ change: KeepTalkingPreferenceChange) {
        switch (change.setting, change.scope) {
            case (.notificationLevel(let level), nil):
                self.level = level ?? .everything
            case (.notificationLevel(let level), .context(let contextID)):
                contextLevels[contextID] = level
            case (.ownAgentReplyNotifications(let on), nil):
                alertsForOwnAgentReplies = on
            case (.remoteApprovalNotifications(let on), nil):
                alertsForRemoteApprovals = on
            case (.notificationsMuted(true), .node(let nodeID)):
                mutedNodeIDs.insert(nodeID)
            case (.notificationsMuted(false), .node(let nodeID)):
                mutedNodeIDs.remove(nodeID)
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

    @Field(key: "notifications")
    public internal(set) var notifications: KeepTalkingNotificationPreferences

    public init() {}

    init(nodeID: UUID) {
        self.id = nodeID
        self.notifications = .init()
    }
}
