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

/// The user's notification preferences, and which devices they own.
public struct KeepTalkingNotificationSettings: Sendable, Equatable {
    public let localNodeID: UUID
    public let ownedNodeIDs: Set<UUID>
    public var preferences: KeepTalkingNotificationPreferences

    public init(
        localNodeID: UUID,
        ownedNodeIDs: Set<UUID> = [],
        preferences: KeepTalkingNotificationPreferences = .init()
    ) {
        self.localNodeID = localNodeID
        self.ownedNodeIDs = ownedNodeIDs
        self.preferences = preferences
    }

    public var level: KeepTalkingNotificationLevel { preferences.level ?? .everything }
    public var alertsForOwnAgentReplies: Bool { preferences.ownAgentReplies ?? true }
    public var alertsForRemoteApprovals: Bool { preferences.remoteApprovals ?? true }
    public var contextLevels: [UUID: KeepTalkingNotificationLevel] { preferences.contextLevels ?? [:] }
    public var mutedNodeIDs: Set<UUID> { preferences.mutedNodeIDs ?? [] }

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
