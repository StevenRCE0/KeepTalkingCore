import Foundation

public struct KeepTalkingKeychainKey: Hashable, Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case groupSecret = "group-secret"
        case nodeIdentityPriv = "node-identity-priv"
        case loginCredential = "login-credential"
        case mcpCredentials = "mcp-credentials"
        case acpCredentials = "acp-credentials"
        case peerInvites = "peer-invites"
    }

    public let kind: Kind
    public let id: String

    public init(kind: Kind, id: String) {
        self.kind = kind
        self.id = id
    }

    public static func groupSecret(contextID: UUID) -> KeepTalkingKeychainKey {
        KeepTalkingKeychainKey(kind: .groupSecret, id: contextID.uuidString.lowercased())
    }

    public static func nodeIdentityPriv(relationID: UUID) -> KeepTalkingKeychainKey {
        KeepTalkingKeychainKey(kind: .nodeIdentityPriv, id: relationID.uuidString.lowercased())
    }

    public static func loginCredential(id: String) -> KeepTalkingKeychainKey {
        KeepTalkingKeychainKey(kind: .loginCredential, id: id)
    }

    /// HTTP MCP credentials (request headers incl. bearer tokens, plus the OAuth
    /// client secret) for an action, keyed by action ID. Held only in the
    /// keychain — never in the action's synced/database payload — and read back
    /// on demand at connect time and token exchange.
    public static func mcpCredentials(actionID: UUID) -> KeepTalkingKeychainKey {
        KeepTalkingKeychainKey(kind: .mcpCredentials, id: actionID.uuidString.lowercased())
    }

    /// ACP agent credentials (the subprocess's secret environment, plus the auth
    /// method last used to satisfy `auth_required`) for an action, keyed by
    /// action ID. Held only in the keychain — never in the action's
    /// synced/database payload — and read back on demand at spawn time.
    public static func acpCredentials(actionID: UUID) -> KeepTalkingKeychainKey {
        KeepTalkingKeychainKey(kind: .acpCredentials, id: actionID.uuidString.lowercased())
    }

    public static func peerInvites(nodeID: UUID) -> KeepTalkingKeychainKey {
        KeepTalkingKeychainKey(kind: .peerInvites, id: nodeID.uuidString.lowercased())
    }
}

/// Secret storage the SDK is handed by its host.
///
/// The SDK never touches a keychain directly: the app supplies a
/// `SecItem`-backed store (the one platform-specific piece, kept out of the
/// package), and tests use `KeepTalkingInMemoryKeychainStore`.
public protocol KeepTalkingKeychainStore: Sendable {
    func get(_ key: KeepTalkingKeychainKey) async throws -> Data?
    func set(_ key: KeepTalkingKeychainKey, value: Data) async throws
    func delete(_ key: KeepTalkingKeychainKey) async throws
    func deleteAll() async throws
    /// Reads past any cache, for a value another process may have replaced.
    func reload(_ key: KeepTalkingKeychainKey) async throws -> Data?
}

extension KeepTalkingKeychainStore {
    public func reload(_ key: KeepTalkingKeychainKey) async throws -> Data? {
        try await get(key)
    }
}

public actor KeepTalkingInMemoryKeychainStore: KeepTalkingKeychainStore {
    private var storage: [KeepTalkingKeychainKey: Data] = [:]

    public init() {}

    public func get(_ key: KeepTalkingKeychainKey) async throws -> Data? {
        storage[key]
    }

    public func set(_ key: KeepTalkingKeychainKey, value: Data) async throws {
        storage[key] = value
    }

    public func delete(_ key: KeepTalkingKeychainKey) async throws {
        storage.removeValue(forKey: key)
    }

    public func deleteAll() async throws {
        storage.removeAll()
    }
}
