import FluentKit
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

private struct Fixture {
    let identity: KeepTalkingIdentity
    let multiplexer = FakeMultiplexer()
    let conversations: KeepTalkingFollowedConversations
    let contextIDs: [UUID]
    let opened = SignalRecorder<UUID>()

    init(rooms: Int = 2) async throws {
        let node = UUID()
        let store = try await KeepTalkingInMemoryStore.make()
        let contextIDs = (0..<rooms).map { _ in UUID() }
        for id in contextIDs { try await KeepTalkingContext(id: id).create(on: store.database) }
        identity = KeepTalkingIdentity(node: node, localStore: store)
        self.contextIDs = contextIDs
        conversations = KeepTalkingFollowedConversations(
            identity: identity,
            transport: multiplexer.transport,
            config: { KeepTalkingConfig(contextID: $0, node: node) },
            openClient: { [opened] in opened.record($0) }
        )
    }

    func client(for contextID: UUID) -> KeepTalkingClient {
        KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: identity.node),
            identity: identity
        )
    }

    func message(in contextID: UUID, _ text: String) -> KeepTalkingContextMessage {
        KeepTalkingContextMessage(
            id: UUID(), context: KeepTalkingContext(id: contextID), sender: .node(node: UUID()), content: text)
    }

    func stored(_ message: KeepTalkingContextMessage) async throws -> Bool {
        try await KeepTalkingContextMessage.find(message.id, on: identity.database) != nil
    }
}

private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
    for _ in 0..<500 {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

struct FollowedConversationsTests {
    @Test("Thirty conversations are followed in one update, and again costs nothing")
    func followsTogether() async throws {
        let fixture = try await Fixture(rooms: 30)
        try await fixture.conversations.follow(fixture.contextIDs)
        try await fixture.conversations.follow(fixture.contextIDs)
        #expect(fixture.multiplexer.batches == [30])
        #expect(fixture.conversations.statuses.current.count == 30)
    }

    @Test("With no client open, a message is stored and published")
    func storesWithoutClient() async throws {
        let fixture = try await Fixture()
        try await fixture.conversations.follow(fixture.contextIDs)
        let published = SignalRecorder<UUID>()
        fixture.conversations.signals.envelopes.observe { envelope in
            if let id = envelope.message?.id { published.record(id) }
        }
        let message = fixture.message(in: fixture.contextIDs[0], "hello")
        fixture.multiplexer.attachment(for: fixture.contextIDs[0])?.emit(.envelope(message, from: nil))
        #expect(try await eventually { try await fixture.stored(message) })
        await published.waitForCount(1)
        #expect(published.snapshot == [message.id])
        #expect(fixture.opened.snapshot.isEmpty)
    }

    @Test("A client takes the room over and gives it back without touching the transport")
    func clientTakesOver() async throws {
        let fixture = try await Fixture()
        let contextID = fixture.contextIDs[0]
        try await fixture.conversations.follow(fixture.contextIDs)
        let room = try #require(fixture.multiplexer.attachment(for: contextID))
        let peer = UUID()
        room.online([peer])

        let client = fixture.client(for: contextID)
        let received = SignalRecorder<UUID>()
        client.envelopes.observe { if let id = $0.message?.id { received.record(id) } }
        try await fixture.conversations.activate(client)
        #expect(client.isNodeOnline(peer))
        #expect(fixture.multiplexer.batches == [2])

        let whileOpen = fixture.message(in: contextID, "open")
        room.emit(.envelope(whileOpen, from: nil))
        await received.waitForCount(1)
        #expect(received.snapshot == [whileOpen.id])

        client.deactivate()
        #expect(room.detachCount == 0)
        let afterClosing = fixture.message(in: contextID, "closed")
        room.emit(.envelope(afterClosing, from: nil))
        #expect(try await eventually { try await fixture.stored(afterClosing) })
        #expect(received.snapshot.count == 1)
        #expect(fixture.conversations.onlineNodeIDs(in: contextID) == [peer])
    }

    @Test("A connected client nobody holds goes away, and its conversation keeps receiving")
    func releasedClient() async throws {
        let fixture = try await Fixture(rooms: 1)
        let contextID = fixture.contextIDs[0]
        try await fixture.conversations.follow([contextID])
        let room = try #require(fixture.multiplexer.attachment(for: contextID))
        weak var released: KeepTalkingClient?
        do {
            let client = fixture.client(for: contextID)
            released = client
            try await fixture.conversations.activate(client)
        }
        #expect(await eventually { released == nil })
        #expect(room.detachCount == 0)
        let message = fixture.message(in: contextID, "after")
        room.emit(.envelope(message, from: nil))
        #expect(try await eventually { try await fixture.stored(message) })
    }

    @Test("Coming online is reported once, with a catch-up; leaving clears it")
    func arrivals() async throws {
        let fixture = try await Fixture(rooms: 1)
        let contextID = fixture.contextIDs[0]
        let arrivals = SignalRecorder<UUID>()
        fixture.conversations.arrivals.observe { arrivals.record($0.nodeID) }
        try await fixture.conversations.follow([contextID])
        let room = try #require(fixture.multiplexer.attachment(for: contextID))
        let peer = UUID()
        room.online([peer])
        await arrivals.waitForCount(1)
        #expect(arrivals.snapshot == [peer])
        #expect(fixture.conversations.isNodeOnline(peer))
        #expect(await eventually { room.envelopes.contains { $0.contextSync != nil } })
        room.online([])
        #expect(!fixture.conversations.isNodeOnline(peer))
        #expect(fixture.conversations.statuses.current[contextID]?.onlineNodeIDs == [])
    }

    @Test("An agent turn's answer opens the client, which then gets it; someone else's doesn't")
    func opensClientWhenNeeded() async throws {
        let fixture = try await Fixture(rooms: 1)
        let contextID = fixture.contextIDs[0]
        try await fixture.conversations.follow([contextID])
        let room = try #require(fixture.multiplexer.attachment(for: contextID))
        func answer(to node: UUID) -> KeepTalkingEncryptedAgentTurnContinuationResponseEnvelope {
            .init(.init(senderNodeID: UUID(), recipientNodeID: node, ciphertext: Data([1])))
        }
        room.emit(.envelope(answer(to: UUID()), from: nil))
        room.emit(.envelope(answer(to: fixture.identity.node), from: nil))
        await fixture.opened.waitForCount(1)
        #expect(fixture.opened.snapshot == [contextID])

        let client = fixture.client(for: contextID)
        let log = SignalRecorder<String>()
        client.log.observe { log.record($0) }
        try await fixture.conversations.activate(client)
        #expect(await eventually { log.snapshot.contains { $0.contains("encryptedAgentTurnContinuationResponse") } })
        client.deactivate()
    }

    @Test("Changes to this device are told once, and only where somebody is online")
    func announcesLocalNode() async throws {
        let fixture = try await Fixture()
        try await fixture.conversations.follow(fixture.contextIDs)
        let room = try #require(fixture.multiplexer.attachment(for: fixture.contextIDs[0]))
        let empty = try #require(fixture.multiplexer.attachment(for: fixture.contextIDs[1]))
        func told(_ room: FakeAttachment) -> Int { room.envelopes.filter { $0 is KeepTalkingNode }.count }
        room.online([UUID()])
        #expect(await eventually { told(room) == 1 })

        for reason in ["a", "b", "c"] {
            KeepTalkingNodesActuator.announceLocalNodeState(reason: reason)(fixture.identity)
        }
        #expect(await eventually { told(room) == 2 })
        try await Task.sleep(for: .milliseconds(500))
        #expect(told(room) == 2)
        #expect(told(empty) == 0)
    }

    @Test("Leaving a conversation detaches its room alone")
    func unfollow() async throws {
        let fixture = try await Fixture()
        try await fixture.conversations.follow(fixture.contextIDs)
        fixture.conversations.unfollow(fixture.contextIDs[0])
        #expect(fixture.multiplexer.attachment(for: fixture.contextIDs[0])?.detachCount == 1)
        #expect(fixture.multiplexer.attachment(for: fixture.contextIDs[1])?.detachCount == 0)
        #expect(Set(fixture.conversations.statuses.current.keys) == [fixture.contextIDs[1]])
    }
}

struct CatchUpQueueTests {
    @Test("One at a time per device: on screen first, then in the given order; devices don't wait for each other")
    func order() async {
        let queue = KeepTalkingCatchUpQueue()
        let contexts = (0..<4).map { _ in UUID() }
        let node = UUID()
        queue.rank(contexts)
        queue.onScreen = contexts[3]
        let ran = SignalRecorder<UUID>()
        let running = NIOLockedValueBox(0)
        let gate = TestGate()
        let first = Task {
            await queue.run(with: node, for: contexts[2]) { await gate.wait() }
        }
        try? await Task.sleep(for: .milliseconds(50))
        let rest = contexts.reversed().filter { $0 != contexts[2] }.map { context in
            Task {
                await queue.run(with: node, for: context) {
                    #expect(
                        running.withLockedValue {
                            $0 += 1
                            return $0
                        } == 1)
                    try? await Task.sleep(for: .milliseconds(5))
                    ran.record(context)
                    running.withLockedValue { $0 -= 1 }
                }
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        await queue.run(with: UUID(), for: contexts[0]) {}
        #expect(ran.snapshot.isEmpty)
        await gate.open()
        await first.value
        for task in rest { await task.value }
        #expect(ran.snapshot == [contexts[3], contexts[0], contexts[1]])
    }

    @Test("A sync that fails is tried again while the device is online")
    func failedSyncIsRetried() async throws {
        let fixture = try await Fixture(rooms: 1)
        let requests = NIOLockedValueBox(0)
        fixture.multiplexer.beforeSend = { attachment in
            guard !attachment.presence().online.isEmpty else { return }
            requests.withLockedValue { $0 += 1 }
            throw KeepTalkingTransportError.noRoute
        }
        try await fixture.conversations.follow(fixture.contextIDs)
        let failed = SignalRecorder<UUID>()
        fixture.conversations.signals.contextSyncEvents.observe { event in
            if case .failed = event.phase { failed.record(event.peerID) }
        }
        let room = try #require(fixture.multiplexer.attachment(for: fixture.contextIDs[0]))
        let peer = UUID()
        room.online([peer])
        #expect(await eventually { failed.snapshot == [peer, peer] })
        room.online([])
        try await Task.sleep(for: .seconds(5))
        #expect(failed.snapshot.count == 2)
        fixture.conversations.close()
    }
}
