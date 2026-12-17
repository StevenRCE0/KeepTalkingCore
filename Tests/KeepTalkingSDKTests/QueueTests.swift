import FluentKit
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

@Suite("Queues")
struct QueueTests {
    struct Fixture {
        let identity: KeepTalkingIdentity
        let contexts: [KeepTalkingContext]
        let messages: [KeepTalkingContextMessage]
    }

    /// One message per context, sent by this node.
    static func fixture(contexts count: Int = 1) async throws -> Fixture {
        let store = try await KeepTalkingInMemoryStore.make()
        let node = UUID()
        try await KeepTalkingNode(id: node).create(on: store.database)
        var contexts: [KeepTalkingContext] = []
        var messages: [KeepTalkingContextMessage] = []
        for index in 0..<count {
            let context = KeepTalkingContext(id: UUID())
            try await context.create(on: store.database)
            let message = KeepTalkingContextMessage(
                context: context, sender: .node(node: node), content: "message \(index)")
            try await message.create(on: store.database)
            contexts.append(context)
            messages.append(message)
        }
        return Fixture(
            identity: KeepTalkingIdentity(node: node, localStore: store), contexts: contexts, messages: messages)
    }

    private func prompt(_ fixture: Fixture, _ index: Int = 0) throws -> KeepTalkingAIQueueEntry {
        KeepTalkingAIQueueEntry(contextID: try fixture.contexts[index].requireID(), kind: .prompt, text: "ask")
    }

    private func leaveUnsent(_ fixture: Fixture, _ index: Int = 0) async throws {
        try await KeepTalkingOutboxEntry(contextMessage: fixture.messages[index], context: fixture.contexts[index])
            .create(on: fixture.identity.database)
    }

    private func unsent(_ fixture: Fixture) async throws -> [UUID?] {
        try await KeepTalkingOutboxEntry.query(on: fixture.identity.database).all().map(\.$contextMessage.id)
    }

    @Test("many runners reach for one row and one gets it")
    func oneWinner() async throws {
        let fixture = try await Self.fixture()
        let entry = try prompt(fixture)
        let id = try entry.requireID()
        try await KeepTalkingQueueActuator.enqueue(entry)(fixture.identity)
        let winners = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    try await KeepTalkingQueueActuator.move(
                        id, from: [.waiting], to: .running
                    )(fixture.identity) != nil
                }
            }
            return try await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(winners == 1)
        #expect(fixture.identity.queues.ai.current.map(\.state) == [.running])
        await fixture.identity.localStore.shutdown()
    }

    @Test("the signal holds each change by the time the operation returns, oldest row first")
    func signalFollowsTheTable() async throws {
        let fixture = try await Self.fixture(contexts: 3)
        let queue = fixture.identity.queues.ai
        #expect(queue.current.isEmpty)
        var ids: [UUID] = []
        for index in 0..<3 {
            let entry = try prompt(fixture, index)
            ids.append(try entry.requireID())
            try await KeepTalkingQueueActuator.enqueue(entry)(fixture.identity)
            #expect(queue.current.map(\.id) == ids)
        }
        try await KeepTalkingQueueActuator.finish(ids[1])(fixture.identity)
        #expect(queue.current.map(\.id) == [ids[0], ids[2]])
        #expect(
            try await KeepTalkingQueueActuator.finish(ids[1])(fixture.identity) == nil)
        await fixture.identity.localStore.shutdown()
    }

    @Test("rows a stopped process left running are waiting again")
    func recoversRunningRows() async throws {
        let fixture = try await Self.fixture()
        let entry = try prompt(fixture)
        entry.state = .running
        try await KeepTalkingQueueActuator.enqueue(entry)(fixture.identity)
        try await KeepTalkingQueueActuator.recover(
            from: [.running])(fixture.identity)
        #expect(fixture.identity.queues.ai.current.map(\.state) == [.queued])
        await fixture.identity.localStore.shutdown()
    }

    @Test("a conversation sends only its own unsent messages")
    func outboxStaysInItsConversation() async throws {
        let fixture = try await Self.fixture(contexts: 2)
        for index in 0..<2 {
            try await leaveUnsent(fixture, index)
        }
        let multiplexer = FakeMultiplexer()
        let second = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: try fixture.contexts[1].requireID(), node: fixture.identity.node),
            identity: fixture.identity,
            transport: multiplexer.transport
        )
        try await second.connect()
        await KeepTalkingMessagingActuator.drainOutbox()(second)
        let sent = multiplexer.current?.envelopes.compactMap { ($0 as? KeepTalkingContextMessage)?.id } ?? []
        #expect(sent == [fixture.messages[1].id])
        #expect(try await unsent(fixture) == [fixture.messages[0].id])
        second.disconnect()
        await second.awaitStartupWork()
        await fixture.identity.localStore.shutdown()
    }

    @Test("drains running at once send a message once")
    func concurrentDrainsSendOnce() async throws {
        let fixture = try await Self.fixture()
        try await leaveUnsent(fixture)
        let multiplexer = FakeMultiplexer()
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: try fixture.contexts[0].requireID(), node: fixture.identity.node),
            identity: fixture.identity,
            transport: multiplexer.transport
        )
        try await client.connect()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<10 { group.addTask { await KeepTalkingMessagingActuator.drainOutbox()(client) } }
        }
        let sent = multiplexer.current?.envelopes.compactMap { ($0 as? KeepTalkingContextMessage)?.id } ?? []
        #expect(sent == [fixture.messages[0].id])
        #expect(try await unsent(fixture).isEmpty)
        client.disconnect()
        await client.awaitStartupWork()
        await fixture.identity.localStore.shutdown()
    }

    /// Refuses the first message, and has the room become ready while that's
    /// being dealt with.
    private static func readyDuringFirstSend() -> @Sendable (FakeAttachment) throws -> Void {
        let isFirst = NIOLockedValueBox(true)
        return { attachment in
            guard
                isFirst.withLockedValue({ first in
                    defer { first = false }
                    return first
                })
            else { return }
            attachment.emit(.readyToSend)
            Thread.sleep(forTimeInterval: 0.3)
            throw KeepTalkingTransportError.noRoute
        }
    }

    private func isSent(_ message: KeepTalkingContextMessage, over multiplexer: FakeMultiplexer) async -> Bool {
        for _ in 0..<100 {
            let sent = multiplexer.all.flatMap(\.envelopes).compactMap { ($0 as? KeepTalkingContextMessage)?.id }
            if sent.contains(where: { $0 == message.id }) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test("a message refused just as its room becomes ready still goes out")
    func refusedSendIsRetried() async throws {
        let fixture = try await Self.fixture()
        let multiplexer = FakeMultiplexer()
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: try fixture.contexts[0].requireID(), node: fixture.identity.node),
            identity: fixture.identity,
            transport: multiplexer.transport
        )
        try await client.connect()
        await client.awaitStartupWork()
        multiplexer.current?.beforeSend = Self.readyDuringFirstSend()
        let message = fixture.messages[0]
        try await KeepTalkingMessagingActuator.sendThroughOutbox(message, in: fixture.contexts[0])(client)
        #expect(await isSent(message, over: multiplexer))
        #expect(try await unsent(fixture).isEmpty)
        client.disconnect()
        await client.awaitStartupWork()
        await fixture.identity.localStore.shutdown()
    }

    @Test("a drain that fails just as the room becomes ready starts over, with no client open")
    func refusedDrainIsRetried() async throws {
        let fixture = try await Self.fixture()
        try await leaveUnsent(fixture)
        let multiplexer = FakeMultiplexer()
        multiplexer.beforeSend = Self.readyDuringFirstSend()
        let conversations = KeepTalkingFollowedConversations(
            identity: fixture.identity, transport: multiplexer.transport,
            config: { [node = fixture.identity.node] in KeepTalkingConfig(contextID: $0, node: node) },
            openClient: { _ in })
        try await conversations.follow([fixture.contexts[0].requireID()])
        #expect(await isSent(fixture.messages[0], over: multiplexer))
        conversations.close()
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await unsent(fixture).isEmpty)
        await fixture.identity.localStore.shutdown()
    }

    @Test("a new message goes out after an older unsent one")
    func sendsOldestFirst() async throws {
        let fixture = try await Self.fixture()
        let multiplexer = FakeMultiplexer()
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: try fixture.contexts[0].requireID(), node: fixture.identity.node),
            identity: fixture.identity,
            transport: multiplexer.transport
        )
        try await client.connect()
        await client.awaitStartupWork()
        try await leaveUnsent(fixture)
        let newer = KeepTalkingContextMessage(
            context: fixture.contexts[0], sender: .node(node: fixture.identity.node), content: "newer")
        try await newer.create(on: fixture.identity.database)
        try await KeepTalkingMessagingActuator.sendThroughOutbox(newer, in: fixture.contexts[0])(client)
        let sent = multiplexer.current?.envelopes.compactMap { ($0 as? KeepTalkingContextMessage)?.id } ?? []
        #expect(sent == [fixture.messages[0].id, newer.id])
        #expect(try await unsent(fixture).isEmpty)
        client.disconnect()
        await client.awaitStartupWork()
        await fixture.identity.localStore.shutdown()
    }

    @Test("a room that stays shut is tried once, not over and over")
    func shutRoomIsLeftAlone() async throws {
        let fixture = try await Self.fixture()
        try await leaveUnsent(fixture)
        let attempts = NIOLockedValueBox(0)
        let multiplexer = FakeMultiplexer()
        multiplexer.beforeSend = { _ in
            attempts.withLockedValue { $0 += 1 }
            throw KeepTalkingTransportError.noRoute
        }
        let conversations = KeepTalkingFollowedConversations(
            identity: fixture.identity, transport: multiplexer.transport,
            config: { [node = fixture.identity.node] in KeepTalkingConfig(contextID: $0, node: node) },
            openClient: { _ in })
        try await conversations.follow([fixture.contexts[0].requireID()])
        try await Task.sleep(for: .milliseconds(500))
        #expect(attempts.withLockedValue { $0 } == 1)
        #expect(try await unsent(fixture) == [fixture.messages[0].id])
        conversations.close()
        await fixture.identity.localStore.shutdown()
    }
}
