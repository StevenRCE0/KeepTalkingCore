import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

private struct FakeAttachFailure: Error {}

private struct Fixture {
    let client: KeepTalkingClient
    let multiplexer = FakeMultiplexer()
    let conversations: KeepTalkingFollowedConversations
    var contextID: UUID { client.contextID }
    var room: FakeAttachment { get throws { try #require(multiplexer.current) } }

    init(storesContext: Bool = true) async throws {
        let node = UUID()
        let contextID = UUID()
        let store = try await KeepTalkingInMemoryStore.make()
        if storesContext { try await KeepTalkingContext(id: contextID).create(on: store.database) }
        let identity = KeepTalkingIdentity(node: node, localStore: store)
        client = KeepTalkingClient(config: KeepTalkingConfig(contextID: contextID, node: node), identity: identity)
        conversations = KeepTalkingFollowedConversations(
            identity: identity, transport: multiplexer.transport,
            config: { KeepTalkingConfig(contextID: $0, node: node) }, openClient: { _ in })
    }

    func send() throws { try client.send(KeepTalkingNode(id: UUID())) }
}

private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
    for _ in 0..<500 {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

struct ClientActivationTests {
    @Test("activating follows the conversation's room, by its own secret, and again costs nothing")
    func activates() async throws {
        let fixture = try await Fixture()
        #expect(throws: KeepTalkingTransportError.notAttached) { try fixture.send() }
        try await fixture.conversations.activate(fixture.client)
        try await fixture.conversations.activate(fixture.client)
        #expect(fixture.client.isActive)
        #expect(fixture.multiplexer.attachCount == 1)
        #expect(fixture.client.transportStatus().state == .ready)
        let secret = try await KeepTalkingNodesActuator.loadGroupChatSecret(for: fixture.contextID)(fixture.client)
        #expect(try fixture.room.room.secret == secret)
        try fixture.send()
    }

    @Test("deactivating leaves the room followed, and the client out of it")
    func deactivates() async throws {
        let fixture = try await Fixture()
        try await fixture.conversations.activate(fixture.client)
        let peer = UUID()
        try fixture.room.online([peer])
        #expect(fixture.client.isNodeOnline(peer))
        fixture.client.deactivate()
        fixture.client.deactivate()
        #expect(!fixture.client.isActive)
        #expect(!fixture.client.isNodeOnline(peer))
        #expect(throws: KeepTalkingTransportError.notAttached) { try fixture.send() }
        #expect(try fixture.room.detachCount == 0)
        #expect(fixture.conversations.isNodeOnline(peer))

        try await fixture.conversations.activate(fixture.client)
        #expect(fixture.client.isNodeOnline(peer))
        #expect(fixture.multiplexer.attachCount == 1)
    }

    @Test("a conversation that isn't stored, or can't be followed, isn't activated")
    func refuses() async throws {
        let missing = try await Fixture(storesContext: false)
        await #expect(throws: KeepTalkingClientError.self) { try await missing.conversations.activate(missing.client) }
        #expect(!missing.client.isActive)

        let fixture = try await Fixture()
        fixture.multiplexer.attachError = FakeAttachFailure()
        await #expect(throws: FakeAttachFailure.self) { try await fixture.conversations.activate(fixture.client) }
        #expect(!fixture.client.isActive)
        fixture.multiplexer.attachError = nil
        try await fixture.conversations.activate(fixture.client)
        #expect(fixture.client.isActive)
    }

    @Test("a closed list activates nobody")
    func closed() async throws {
        let fixture = try await Fixture()
        fixture.conversations.close()
        await #expect(throws: CancellationError.self) {
            try await fixture.conversations.activate(fixture.client)
        }
        #expect(!fixture.client.isActive)
    }

    @Test("joining with a secret moves to the room it names, and the client stays active")
    func joins() async throws {
        let fixture = try await Fixture()
        try await fixture.conversations.activate(fixture.client)
        let first = try fixture.room
        let secret = Data(repeating: 7, count: 32)
        try await fixture.conversations.join(fixture.contextID, secret: secret)
        #expect(first.detachCount == 1)
        #expect(try fixture.room.room.secret == secret)
        #expect(fixture.client.isActive)
        let peer = UUID()
        try fixture.room.online([peer])
        #expect(fixture.client.isNodeOnline(peer))
    }

    @Test("whoever comes online in an open conversation hears about this device and is synced with")
    func bringsUpToDate() async throws {
        let fixture = try await Fixture()
        try await fixture.conversations.activate(fixture.client)
        let room = try fixture.room
        room.online([UUID()])
        #expect(await eventually { room.envelopes.contains { $0 is KeepTalkingNode } })
        #expect(await eventually { room.envelopes.contains { $0.contextSync != nil } })
    }

    @Test("an old presence report changes nothing")
    func overtakenPresence() async throws {
        let fixture = try await Fixture()
        try await fixture.conversations.activate(fixture.client)
        let peer = UUID()
        try fixture.room.online([peer])
        try fixture.room.emit(.presenceChanged(.init(online: [], revision: 0)))
        #expect(fixture.client.isNodeOnline(peer))
    }

    @Test("a client nobody holds is released, and orphaned attachments stay bounded")
    func releases() async throws {
        weak var released: KeepTalkingClient?
        do {
            let fixture = try await Fixture()
            released = fixture.client
            await fixture.client.awaitStartupWork()
            fixture.client.orphanAttachments.withLockedValue { map in
                for _ in 0..<300 { map.set([], forKey: UUID()) }
            }
            #expect(fixture.client.orphanAttachments.withLockedValue { $0.count } == 256)
        }
        #expect(released == nil)
    }
}
