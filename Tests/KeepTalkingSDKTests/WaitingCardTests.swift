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
        let stale = card(in: fixture.contexts[1], from: fixture.identity.node, turn: UUID())
        for card in [elsewhere, awaited, stale] { try await card.create(on: database) }

        let client = try client(fixture, 1)
        let coordinator = client.agentCoordinator
        let awaitedID = try awaited.requireID()
        await coordinator.expect(awaitedID)

        await KeepTalkingOrchestrationActuator.reconcileStaleContinuations()(client)
        #expect(try await state(of: elsewhere, on: fixture.identity) == .pending)
        #expect(try await state(of: awaited, on: fixture.identity) == .pending)
        #expect(try await state(of: stale, on: fixture.identity) == .cancelled)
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
        let waiting = Task { try await coordinator.awaitContinuation(id) }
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

    @Test("an answer that comes before the turn waits is kept, and one nobody expects is dropped")
    func earlyAnswer() async throws {
        let coordinator = AgentCoordinator()
        let card = UUID()
        func answer(_ state: CardState) -> KeepTalkingAgentTurnContinuationResponse {
            .init(
                continuationMessageID: card, agentTurnID: UUID(), contextID: UUID(), responderNodeID: UUID(),
                originNodeID: UUID(), state: state, encryptedPayload: Data())
        }
        await coordinator.deliverContinuationResponse(answer(.rejected))
        #expect(await !coordinator.isWaiting(on: card))
        await coordinator.expect(card)
        await coordinator.deliverContinuationResponse(answer(.fulfilled))
        #expect(try await coordinator.awaitContinuation(card).state == .fulfilled)
        #expect(await !coordinator.isWaiting(on: card))
    }

    @Test("a card changes state once, whoever is first")
    func firstAnswerWins() async throws {
        let fixture = try await QueueTests.fixture()
        let card = card(in: fixture.contexts[0], from: fixture.identity.node, turn: UUID())
        try await card.create(on: fixture.identity.database)
        let client = try client(fixture, 0)
        let id = try card.requireID()
        #expect(await KeepTalkingOrchestrationActuator.settleCard(client, id, as: .fulfilled))
        #expect(await !KeepTalkingOrchestrationActuator.settleCard(client, id, as: .cancelled))
        #expect(try await state(of: card, on: fixture.identity) == .fulfilled)
        await client.awaitStartupWork()
        await fixture.identity.localStore.shutdown()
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
