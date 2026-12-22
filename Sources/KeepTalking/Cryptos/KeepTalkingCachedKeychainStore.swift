import Foundation

struct KeepTalkingCachedKeychainStore: KeepTalkingKeychainStore {
    private let base: any KeepTalkingKeychainStore
    private let values: KeepTalkingSharedCache<KeepTalkingKeychainKey, Data?>

    init(_ base: any KeepTalkingKeychainStore) {
        self.base = base
        values = .init { try await base.get($0) }
    }

    func get(_ key: KeepTalkingKeychainKey) async throws -> Data? {
        guard key.kind.isCached else { return try await base.get(key) }
        if let value = try await values.value(for: key) { return value }
        // A missing key is about to be minted, here or in another process.
        await values.drop(key)
        return nil
    }

    func set(_ key: KeepTalkingKeychainKey, value: Data) async throws {
        try await base.set(key, value: value)
        if key.kind.isCached { await values.set(value, for: key) }
    }

    func delete(_ key: KeepTalkingKeychainKey) async throws {
        await values.drop(key)
        try await base.delete(key)
        await values.drop(key)
    }

    func deleteAll() async throws {
        try await base.deleteAll()
        await values.dropAll()
    }

    func reload(_ key: KeepTalkingKeychainKey) async throws -> Data? {
        await values.drop(key)
        return try await get(key)
    }
}

extension KeepTalkingKeychainKey.Kind {
    fileprivate var isCached: Bool {
        switch self {
            case .groupSecret, .nodeIdentityPriv: true
            case .loginCredential, .mcpCredentials, .acpCredentials, .peerInvites: false
        }
    }
}
