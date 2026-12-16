import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct PendingApprovalTests {
    @Test("cards this device may answer: its own actions, and its owner's other devices' own cards")
    func whoCanAnswer() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let db = store.database
        let (me, mac, friend) = (UUID(), UUID(), UUID())
        for id in [me, mac, friend] { try await KeepTalkingNode.findOrCreate(id, on: db) }
        try await KeepTalkingNodeRelation(
            from: KeepTalkingNode(id: me), to: KeepTalkingNode(id: mac), relationship: .owner
        ).create(on: db)
        try await KeepTalkingNodeRelation(
            from: KeepTalkingNode(id: me), to: KeepTalkingNode(id: friend), relationship: .trusted
        ).create(on: db)
        let context = KeepTalkingContext(id: UUID())
        try await context.create(on: db)
        let now = Date()

        func card(
            by sender: UUID, host: UUID, age: TimeInterval = 10,
            state: KeepTalkingContextMessage.AgentTurnContinuationState = .pending
        ) async throws -> UUID {
            let card = KeepTalkingContextMessage(
                id: UUID(), context: context, sender: .node(node: sender), content: "ask",
                timestamp: now.addingTimeInterval(-age),
                type: .agentTurnContinuation(
                    toolCallID: UUID().uuidString, actionID: UUID(), targetNodeID: host, kind: "mcp",
                    encryptedPayload: Data(), state: state)
            )
            try await card.create(on: db)
            return try card.requireID()
        }
        let mine = try await card(by: me, host: me, age: 40)
        let callerAsksMe = try await card(by: friend, host: me, age: 30)
        let macAsks = try await card(by: mac, host: mac, age: 20)
        _ = try await card(by: friend, host: mac)
        _ = try await card(by: friend, host: friend)
        _ = try await card(by: me, host: friend)
        _ = try await card(by: me, host: me, age: 301)
        _ = try await card(by: me, host: me, state: .fulfilled)

        let pending = try await KeepTalkingActionsActuator.pendingApprovalCards(localNodeID: me, now: now)(db)
        #expect(pending.map(\.id) == [mine, callerAsksMe, macAsks])
    }
}
