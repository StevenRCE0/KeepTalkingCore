import FluentKit
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

@Suite("Identity")
struct IdentityTests {
    private actor CountingKeychain: KeepTalkingKeychainStore {
        private var values: [KeepTalkingKeychainKey: Data] = [:]
        private(set) var reads = 0
        var failNextRead = false

        func get(_ key: KeepTalkingKeychainKey) async throws -> Data? {
            reads += 1
            let value = values[key]
            let fails = failNextRead
            failNextRead = false
            try await Task.sleep(for: .milliseconds(20))
            if fails { throw CancellationError() }
            return value
        }
        func set(_ key: KeepTalkingKeychainKey, value: Data) async throws { values[key] = value }
        func delete(_ key: KeepTalkingKeychainKey) async throws { values[key] = nil }
        func deleteAll() async throws { values = [:] }
        func fail() { failNextRead = true }
    }

    private func temporaryDatabase() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("identity-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("store.sqlite")
    }

    @Test("the same database path gives the same identity, even when opened at once")
    func samePathSameIdentity() async throws {
        let url = temporaryDatabase()
        let node = UUID()
        async let one = KeepTalkingIdentity.open(node: node, databaseURL: url, keychain: CountingKeychain())
        async let two = KeepTalkingIdentity.open(node: node, databaseURL: url, keychain: CountingKeychain())
        let (first, second) = try await (one, two)
        #expect(first === second)
        #expect(first.runtime === second.runtime)
        let other = try await KeepTalkingIdentity.open(
            node: UUID(), databaseURL: temporaryDatabase(), keychain: CountingKeychain())
        #expect(other !== first)
        await first.localStore.shutdown()
        await other.localStore.shutdown()
    }

    @Test("a released identity is opened again, not handed out")
    func releasedIdentityReopens() async throws {
        let url = temporaryDatabase()
        weak var released: KeepTalkingIdentity?
        do {
            let identity = try await KeepTalkingIdentity.open(
                node: UUID(), databaseURL: url, keychain: CountingKeychain())
            released = identity
            await identity.localStore.shutdown()
        }
        #expect(released == nil)
        let again = try await KeepTalkingIdentity.open(node: UUID(), databaseURL: url, keychain: CountingKeychain())
        #expect(try await KeepTalkingContext.query(on: again.database).count() == 0)
        await again.localStore.shutdown()
    }

    @Test("every context shares one key read")
    func oneKeyRead() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let keychain = CountingKeychain()
        let key = KeepTalkingKeychainKey.groupSecret(contextID: UUID())
        try await keychain.set(key, value: Data([1]))
        let identity = KeepTalkingIdentity(node: UUID(), localStore: store, keychain: keychain)
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: UUID(), node: identity.node),
            identity: identity,
            transport: .unavailable
        )
        let contexts: [any KeepTalkingOperationContext] = [identity, client]
        try await withThrowingTaskGroup(of: Data?.self) { group in
            for index in 0..<100 {
                group.addTask { try await contexts[index % 2].keychain.get(key) }
            }
            for try await value in group { #expect(value == Data([1])) }
        }
        #expect(await keychain.reads == 1)

        try await client.keychain.set(key, value: Data([2]))
        #expect(try await identity.keychain.get(key) == Data([2]))
        #expect(await keychain.reads == 1)
        await client.awaitStartupWork()
        await store.shutdown()
    }

    @Test("a failed or empty read isn't kept, and a replaced key can be reloaded")
    func readsThatAreNotKept() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let keychain = CountingKeychain()
        let identity = KeepTalkingIdentity(node: UUID(), localStore: store, keychain: keychain)
        let key = KeepTalkingKeychainKey.nodeIdentityPriv(relationID: UUID())

        #expect(try await identity.keychain.get(key) == nil)
        try await keychain.set(key, value: Data([1]))
        #expect(try await identity.keychain.get(key) == Data([1]))

        try await keychain.set(key, value: Data([2]))
        #expect(try await identity.keychain.get(key) == Data([1]))
        #expect(try await identity.keychain.reload(key) == Data([2]))

        try await identity.keychain.delete(key)
        try await keychain.set(key, value: Data([3]))
        await keychain.fail()
        await #expect(throws: CancellationError.self) { try await identity.keychain.get(key) }
        #expect(try await identity.keychain.get(key) == Data([3]))
        await store.shutdown()
    }

    @Test("credentials are read from the keychain every time")
    func credentialsAreNotCached() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let keychain = CountingKeychain()
        let identity = KeepTalkingIdentity(node: UUID(), localStore: store, keychain: keychain)
        let key = KeepTalkingKeychainKey.mcpCredentials(actionID: UUID())
        try await keychain.set(key, value: Data([1]))
        _ = try await identity.keychain.get(key)
        _ = try await identity.keychain.get(key)
        #expect(await keychain.reads == 2)
        await store.shutdown()
    }
}
