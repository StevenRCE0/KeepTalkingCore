import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

@Suite("Waiting cards")
struct WaitingCardTests {
    typealias CardState = KeepTalkingContextMessage.AgentTurnContinuationState

    private func card(
        in context: KeepTalkingContext, from node: UUID, turn: UUID, state: CardState = .pending
    ) -> KeepTalkingContextMessage {
        KeepTalkingContextMessage(
            context: context,
            sender: .node(node: node),
            content: "open",
            type: .agentTurnContinuation(
                toolCallID: "call", actionID: UUID(), targetNodeID: UUID(), kind: "open", encryptedPayload: Data(),
                state: state),
            agentTurnID: turn
        )
    }

    private func state(of card: KeepTalkingContextMessage, on identity: KeepTalkingIdentity) async throws -> CardState?
    {
        guard
            case .agentTurnContinuation(_, _, _, _, _, let state) = try await KeepTalkingContextMessage.find(
                card.id, on: identity.database)?.type
        else { return nil }
        return state
    }

    private func client(_ fixture: QueueTests.Fixture, _ index: Int) throws -> KeepTalkingClient {
        KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: try fixture.contexts[index].requireID(), node: fixture.identity.node),
            identity: fixture.identity,
            transport: .unavailable
        )
    }

    @Test("a conversation connecting leaves other conversations' cards, and any card somebody waits on")
    func reconcileKeepsLiveCards() async throws {
        let fixture = try await QueueTests.fixture(contexts: 2)
        let database = fixture.identity.database
        let elsewhere = card(in: fixture.contexts[0], from: fixture.identity.node, turn: UUID())
        let awaited = card(in: fixture.contexts[1], from: fixture.identity.node, turn: UUID())
        let running = card(in: fixture.contexts[1], from: fixture.identity.node, turn: UUID())
        let stale = card(in: fixture.contexts[1], from: fixture.identity.node, turn: UUID())
        for card in [elsewhere, awaited, running, stale] { try await card.create(on: database) }

        let entry = KeepTalkingAIQueueEntry(
            contextID: try fixture.contexts[1].requireID(), kind: .prompt, text: "ask")
        entry.agentTurnID = try #require(running.agentTurnID)
        entry.state = .parked
        try await entry.create(on: database)

        let client = try client(fixture, 1)
        let coordinator = client.agentCoordinator
        let awaitedID = try awaited.requireID()
        let waiting = Task {
            try await coordinator.awaitContinuation(continuationID: awaitedID, agentTurnID: UUID())
        }
        while !(await coordinator.isWaiting(on: awaitedID)) { await Task.yield() }

        await KeepTalkingOrchestrationActuator.reconcileStaleContinuations()(client)
        #expect(try await state(of: elsewhere, on: fixture.identity) == .pending)
        #expect(try await state(of: awaited, on: fixture.identity) == .pending)
        #expect(try await state(of: running, on: fixture.identity) == .pending)
        #expect(try await state(of: stale, on: fixture.identity) == .cancelled)
        waiting.cancel()
        _ = try? await waiting.value
        await client.awaitStartupWork()
        await fixture.identity.localStore.shutdown()
    }

    /// What the waiting turn hears when the card's time is up.
    private func expire(_ initial: CardState, grace: Duration = .milliseconds(100)) async throws -> (
        answer: CardState?, card: CardState?
    ) {
        let fixture = try await QueueTests.fixture()
        let turn = UUID()
        let card = card(in: fixture.contexts[0], from: fixture.identity.node, turn: turn, state: initial)
        try await card.create(on: fixture.identity.database)
        let client = try client(fixture, 0)
        let id = try card.requireID()
        let coordinator = client.agentCoordinator
        let waiting = Task { try await coordinator.awaitContinuation(continuationID: id, agentTurnID: turn) }
        while !(await coordinator.isWaiting(on: id)) { await Task.yield() }
        await KeepTalkingOrchestrationActuator.expireContinuation(
            client, continuationID: id, agentTurnID: turn, contextID: client.contextID, targetNodeID: UUID(),
            hostGrace: grace)
        let answer = try await waiting.value.state
        let stored = try await state(of: card, on: fixture.identity)
        await client.awaitStartupWork()
        await fixture.identity.localStore.shutdown()
        return (answer, stored)
    }

    @Test("an unanswered card is cancelled and ends its turn")
    func pendingCardExpires() async throws {
        let outcome = try await expire(.pending)
        #expect(outcome.answer == .cancelled)
        #expect(outcome.card == .cancelled)
    }

    @Test("a card something else closed still ends its turn")
    func closedCardEndsTheTurn() async throws {
        #expect(try await expire(.cancelled).answer == .cancelled)
        #expect(try await expire(.rejected).answer == .rejected)
    }

    @Test("an approved card keeps its turn until the host has been gone for a while")
    func approvedCardWaitsForItsHost() async throws {
        let began = ContinuousClock.now
        let outcome = try await expire(.fulfilled, grace: .milliseconds(400))
        #expect(ContinuousClock.now - began >= .milliseconds(400))
        #expect(outcome.answer == .cancelled)
        #expect(outcome.card == .fulfilled)
    }
}
