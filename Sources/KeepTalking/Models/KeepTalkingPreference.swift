import Foundation

public enum KeepTalkingPreferenceScope: Codable, Sendable, Hashable {
    case account
    case context(UUID)
    case node(UUID)

    func subject(for key: String) -> String {
        switch self {
            case .account: "preference/\(key)"
            case .context(let contextID): "context/\(contextID.uuidString.lowercased())/preference/\(key)"
            case .node(let nodeID): "node/\(nodeID.uuidString.lowercased())/preference/\(key)"
        }
    }
}

/// One setting shared between the user's devices. A nil `value` clears it, so
/// the wider scope applies again; the row stays, or an older one could return.
public struct KeepTalkingPreference: Codable, Sendable, Hashable {
    public let scope: KeepTalkingPreferenceScope
    public let key: String
    public let value: String?

    public init(scope: KeepTalkingPreferenceScope, key: String, value: String?) {
        self.scope = scope
        self.key = key
        self.value = value
    }

    var subject: String { scope.subject(for: key) }
}
