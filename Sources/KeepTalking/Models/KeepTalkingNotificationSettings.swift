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
    public enum Change: Sendable, Equatable {
        case level(KeepTalkingNotificationLevel)
        case contextLevel(UUID, KeepTalkingNotificationLevel?)
        case ownAgentReplies(Bool)
        case remoteApprovals(Bool)
        case nodeMuted(UUID, Bool)

        public var preference: KeepTalkingPreference {
            switch self {
                case .level(let level):
                    KeepTalkingPreference(scope: .account, key: Key.level, value: level.rawValue)
                case .contextLevel(let contextID, let level):
                    KeepTalkingPreference(scope: .context(contextID), key: Key.level, value: level?.rawValue)
                case .ownAgentReplies(let on):
                    KeepTalkingPreference(scope: .account, key: Key.ownAgentReplies, value: String(on))
                case .remoteApprovals(let on):
                    KeepTalkingPreference(scope: .account, key: Key.remoteApprovals, value: String(on))
                case .nodeMuted(let nodeID, let muted):
                    KeepTalkingPreference(scope: .node(nodeID), key: Key.muted, value: muted ? "true" : nil)
            }
        }
    }

    private enum Key {
        static let level = "notifications.level"
        static let ownAgentReplies = "notifications.ownAgentReplies"
        static let remoteApprovals = "notifications.remoteApprovals"
        static let muted = "notifications.muted"
    }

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
        switch (preference.scope, preference.key) {
            case (.account, Key.level):
                level = preference.value.flatMap(KeepTalkingNotificationLevel.init) ?? .everything
            case (.context(let contextID), Key.level):
                contextLevels[contextID] = preference.value.flatMap(KeepTalkingNotificationLevel.init)
            case (.account, Key.ownAgentReplies):
                alertsForOwnAgentReplies = preference.value.flatMap(Bool.init) ?? true
            case (.account, Key.remoteApprovals):
                alertsForRemoteApprovals = preference.value.flatMap(Bool.init) ?? true
            case (.node(let nodeID), Key.muted):
                if preference.value == "true" {
                    mutedNodeIDs.insert(nodeID)
                } else {
                    mutedNodeIDs.remove(nodeID)
                }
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
