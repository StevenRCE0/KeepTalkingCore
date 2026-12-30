import Foundation

/// One setting shared between the user's devices. Without a scope it applies
/// everywhere.
public struct KeepTalkingPreference: Codable, Sendable, Hashable {
    public enum Setting: Codable, Sendable, Hashable {
        /// Nil follows the wider setting; the row stays, or an older one could return.
        case notificationLevel(KeepTalkingNotificationLevel?)
        case ownAgentReplyNotifications(Bool)
        case remoteApprovalNotifications(Bool)
        case notificationsMuted(Bool)

        var name: String {
            switch self {
                case .notificationLevel: "notification-level"
                case .ownAgentReplyNotifications: "own-agent-reply-notifications"
                case .remoteApprovalNotifications: "remote-approval-notifications"
                case .notificationsMuted: "notifications-muted"
            }
        }
    }

    public enum Scope: Codable, Sendable, Hashable {
        case context(UUID)
        case node(UUID)

        var path: String {
            switch self {
                case .context(let contextID): "context/\(contextID.uuidString.lowercased())"
                case .node(let nodeID): "node/\(nodeID.uuidString.lowercased())"
            }
        }
    }

    public let setting: Setting
    public let scope: Scope?

    public init(_ setting: Setting, for scope: Scope? = nil) {
        self.setting = setting
        self.scope = scope
    }

    var subject: String {
        [scope?.path, "preference", setting.name].compactMap(\.self).joined(separator: "/")
    }
}
