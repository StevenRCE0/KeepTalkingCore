import Foundation

public enum KeepTalkingNotificationLevel: String, Codable, Sendable, CaseIterable {
    case everything
    case peopleOnly
    case muted
}

public enum KeepTalkingNotificationEvent: Sendable, Equatable {
    case message(from: KeepTalkingContextMessage.Sender)
    case approval(host: UUID)
}

public enum KeepTalkingNotificationDelivery: Sendable, Equatable {
    case alert
    case quiet
    case ignored
}

/// The account's notification settings, with each conversation's own on top.
public struct KeepTalkingNotificationSettings: Sendable, Equatable {
    public let localNodeID: UUID
    public let ownedNodeIDs: Set<UUID>
    public private(set) var level = KeepTalkingNotificationLevel.everything
    public private(set) var alertsForOwnAgentReplies = true
    public private(set) var alertsForRemoteApprovals = true
    public private(set) var contextLevels: [UUID: KeepTalkingNotificationLevel] = [:]
    public private(set) var mutedNodeIDs: Set<UUID> = []

    public init(localNodeID: UUID, ownedNodeIDs: Set<UUID> = [], preferences: [KeepTalkingPreference] = []) {
        self.localNodeID = localNodeID
        self.ownedNodeIDs = ownedNodeIDs
        preferences.forEach { apply($0) }
    }

    public mutating func apply(_ preference: KeepTalkingPreference) {
        switch (preference.setting, preference.scope) {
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

    public func level(in contextID: UUID) -> KeepTalkingNotificationLevel {
        contextLevels[contextID] ?? level
    }

    public func delivery(of event: KeepTalkingNotificationEvent, in contextID: UUID) -> KeepTalkingNotificationDelivery
    {
        switch event {
            case .approval(let host):
                return host == localNodeID || alertsForRemoteApprovals ? .alert : .ignored
            case .message(.node(let nodeID)):
                guard !isOwn(nodeID) else { return .ignored }
                guard !mutedNodeIDs.contains(nodeID) else { return .quiet }
                return level(in: contextID) == .muted ? .quiet : .alert
            case .message(.autonomous(_, let nodeID, _)):
                if nodeID.map(isOwn) ?? true, !alertsForOwnAgentReplies { return .ignored }
                if let nodeID, mutedNodeIDs.contains(nodeID) { return .quiet }
                return level(in: contextID) == .everything ? .alert : .quiet
        }
    }

    private func isOwn(_ nodeID: UUID) -> Bool {
        nodeID == localNodeID || ownedNodeIDs.contains(nodeID)
    }
}
