import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

/// An action declaring `blockingAuthorisation` must never execute unattended.
///
struct ActionApprovalFailClosedTests {

    /// Builds a locally-owned primitive action and the request that calls it
    /// from this node, which is the combination the approval gate gates on.
    private func makeFixture(
        blockingAuthorisation: Bool
    ) async throws -> (
        client: KeepTalkingClient,
        context: KeepTalkingContext,
        request: KeepTalkingActionCallRequest
    ) {
        let store = try await KeepTalkingInMemoryStore.make()
        let node = KeepTalkingNode(id: UUID())
        let context = KeepTalkingContext(id: UUID())
        try await node.save(on: store.database)
        try await context.save(on: store.database)

        let bundle = KeepTalkingPrimitiveBundle(
            name: "open-with-url",
            indexDescription: "Open a URL",
            action: .openWithURL
        )
        let action = KeepTalkingAction(
            payload: .primitive(bundle),
            remoteAuthorisable: false,
            blockingAuthorisation: blockingAuthorisation
        )
        // resolveLocalActionForExecution filters on `$node == config.node`, so
        // the action must be hosted by this node to reach the approval gate.
        action.$node.id = try node.requireID()
        // `descriptor` is NOT NULL in the schema.
        action.descriptor = KeepTalkingActionDescriptor(
            subject: nil,
            action: KeepTalkingActionWithDescription(description: "Open a URL"),
            object: nil
        )
        try await action.save(on: store.database)

        let nodeID = try node.requireID()
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: try context.requireID(),
                node: nodeID
            ),
            identity: KeepTalkingIdentity(node: nodeID, localStore: store),
            transport: .unavailable
        )

        let request = KeepTalkingActionCallRequest(
            contextID: try context.requireID(),
            callerNodeID: nodeID,  // local caller — the gated path
            targetNodeID: nodeID,
            call: KeepTalkingActionCall(
                action: try #require(action.id),
                arguments: ["url": .string("https://example.com")]
            )
        )
        return (client, context, request)
    }

    private typealias Fixture = (
        client: KeepTalkingClient,
        context: KeepTalkingContext,
        request: KeepTalkingActionCallRequest
    )

    private func pendingCards(in fixture: Fixture) async throws -> [KeepTalkingContextMessage] {
        try await KeepTalkingContextMessage.query(on: fixture.client.localStore.database).all().filter {
            if case .agentTurnContinuation(_, _, _, _, _, .pending) = $0.type { return true }
            return false
        }
    }

    private func call(
        _ fixture: Fixture,
        answering approve: Bool,
        polling interval: Duration = .milliseconds(10)
    ) async throws -> KeepTalkingActionCallResult {
        let running = Task {
            await withKeepTalkingClient(fixture.client) { kt in
                await KeepTalkingActionsActuator.executeActionCallRequest(
                    fixture.request,
                    context: fixture.context
                )(kt)
            }
        }
        var card: UUID?
        let deadline = ContinuousClock.now + .seconds(3)
        while card == nil, ContinuousClock.now < deadline {
            card = try await pendingCards(in: fixture).first?.id
            if card == nil { try await Task.sleep(for: interval) }
        }
        let cardID = try #require(card)
        try await withKeepTalkingClient(fixture.client) { kt in
            try await KeepTalkingActionsActuator.answerApprovalCard(cardID, approve: approve)(kt)
        }
        let result = await running.value
        let settled = try await KeepTalkingContextMessage.find(cardID, on: fixture.client.localStore.database)
        guard case .agentTurnContinuation(_, _, let target, _, _, let state) = settled?.type else {
            Issue.record("card vanished")
            return result
        }
        #expect(target == fixture.client.config.node)
        #expect(state == (approve ? .fulfilled : .rejected))
        return result
    }

    @Test("a blocking-authorisation action posts a card and is denied when the card is denied")
    func deniesWhenCardDenied() async throws {
        let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
        let result = try await call(fixture, answering: false)
        #expect(result.isError == true)
        #expect(result.errorMessage?.localizedCaseInsensitiveContains("not authorized") == true)
    }

    @Test("an approved card lets the call past the approval gate")
    func approvedCardPassesGate() async throws {
        let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
        let result = try await call(fixture, answering: true)
        #expect(result.errorMessage?.localizedCaseInsensitiveContains("not authorized") != true)
    }

    @Test("a card can be answered the moment it is saved")
    func answeredOnceSaved() async throws {
        for _ in 0..<20 {
            let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
            let result = try await call(fixture, answering: false, polling: .zero)
            #expect(result.errorMessage?.localizedCaseInsensitiveContains("not authorized") == true)
        }
    }

    @Test("a second answer to a settled card is refused")
    func secondAnswerRefused() async throws {
        let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
        _ = try await call(fixture, answering: false)
        let cardID = try #require(
            try await KeepTalkingContextMessage.query(on: fixture.client.localStore.database).all()
                .first { if case .agentTurnContinuation = $0.type { return true } else { return false } }?.id
        )
        await withKeepTalkingClient(fixture.client) { kt in
            await #expect(throws: KeepTalkingClientError.self) {
                try await KeepTalkingActionsActuator.answerApprovalCard(cardID, approve: true)(kt)
            }
        }
    }

    @Test("two answers at once leave the card approved")
    func simultaneousAnswers() async throws {
        for _ in 0..<20 {
            let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
            let database = fixture.client.localStore.database
            let running = Task {
                await withKeepTalkingClient(fixture.client) { kt in
                    await KeepTalkingActionsActuator.executeActionCallRequest(
                        fixture.request,
                        context: fixture.context
                    )(kt)
                }
            }
            let deadline = ContinuousClock.now + .seconds(3)
            var card: UUID?
            while card == nil, ContinuousClock.now < deadline {
                card = try await pendingCards(in: fixture).first?.id
            }
            let cardID = try #require(card)
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        try? await withKeepTalkingClient(fixture.client) { kt in
                            try await KeepTalkingActionsActuator.answerApprovalCard(cardID, approve: true)(kt)
                        }
                    }
                }
            }
            _ = await running.value
            guard
                case .agentTurnContinuation(_, _, _, _, _, let state) = try await KeepTalkingContextMessage
                    .find(cardID, on: database)?.type
            else {
                Issue.record("card vanished")
                return
            }
            #expect(state == .fulfilled)
        }
    }

    @Test("answering a card whose request is gone cancels the card")
    func forgottenRequestCancels() async throws {
        let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
        let nodeID = fixture.client.config.node
        let card = KeepTalkingContextMessage(
            context: fixture.context,
            sender: .node(node: nodeID),
            content: "open",
            type: .agentTurnContinuation(
                toolCallID: UUID().uuidString.lowercased(),
                actionID: fixture.request.call.action,
                targetNodeID: nodeID,
                kind: "open",
                encryptedPayload: Data(),
                state: .pending
            )
        )
        try await card.save(on: fixture.client.localStore.database)
        let cardID = try card.requireID()
        await withKeepTalkingClient(fixture.client) { kt in
            await #expect(throws: KeepTalkingClientError.self) {
                try await KeepTalkingActionsActuator.answerApprovalCard(cardID, approve: true)(kt)
            }
        }
        let stored = try await KeepTalkingContextMessage.find(cardID, on: fixture.client.localStore.database)
        guard case .agentTurnContinuation(_, _, _, _, _, let state) = stored?.type else {
            Issue.record("card vanished")
            return
        }
        #expect(state == .cancelled)
    }

    @Test("an unanswered card expires as a denial")
    func unansweredCardExpires() async {
        let calls = ActionCallStateCoordinator()
        let request = UUID()
        calls.openApproval(requestID: request)
        let answer = await calls.awaitApproval(requestID: request, until: Date().addingTimeInterval(0.05))
        #expect(answer == .cancelled)
        #expect(!calls.settleApproval(requestID: request, as: .fulfilled))
    }

    @Test("an answer that lands before the wait starts is kept")
    func earlyAnswerKept() async {
        let calls = ActionCallStateCoordinator()
        let request = UUID()
        calls.openApproval(requestID: request)
        #expect(calls.settleApproval(requestID: request, as: .fulfilled))
        let answer = await calls.awaitApproval(requestID: request, until: Date().addingTimeInterval(5))
        #expect(answer == .fulfilled)
    }

    @Test("a reconnect between the answer and the saved card leaves the card alone")
    func reconnectKeepsAnsweredCard() async throws {
        let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
        let client = fixture.client
        let request = fixture.request.id
        let card = KeepTalkingContextMessage(
            context: fixture.context,
            sender: .node(node: client.config.node),
            content: "open",
            type: .agentTurnContinuation(
                toolCallID: request.uuidString.lowercased(), actionID: fixture.request.call.action,
                targetNodeID: client.config.node, kind: "open", encryptedPayload: Data(), state: .pending))
        try await card.save(on: client.localStore.database)
        client.actionCallCoordinator.openApproval(requestID: request)
        #expect(client.actionCallCoordinator.settleApproval(requestID: request, as: .fulfilled))

        await KeepTalkingOrchestrationActuator.reconcileStaleContinuations()(client)
        #expect(try await pendingCards(in: fixture).count == 1)
        client.actionCallCoordinator.closeApproval(requestID: request)
        await KeepTalkingOrchestrationActuator.reconcileStaleContinuations()(client)
        #expect(try await pendingCards(in: fixture).isEmpty)
    }

    @Test("a blocking-authorisation action is denied when the context cannot be resolved")
    func deniesWhenContextMissing() async throws {
        let fixture = try await makeFixture(blockingAuthorisation: true)
        await withKeepTalkingClient(fixture.client) { kt in
            let result = await KeepTalkingActionsActuator.executeActionCallRequest(
                fixture.request,
                context: nil
            )(kt)
            #expect(result.isError == true)
        }
        #expect(try await pendingCards(in: fixture).isEmpty)
    }

    private func makeRemoteFixture(
        blockingAuthorisation: Bool
    ) async throws -> (
        client: KeepTalkingClient,
        context: KeepTalkingContext,
        request: KeepTalkingActionCallRequest
    ) {
        let store = try await KeepTalkingInMemoryStore.make()
        let owner = KeepTalkingNode(id: UUID())
        let remoteCaller = KeepTalkingNode(id: UUID())
        let context = KeepTalkingContext(id: UUID())
        try await owner.save(on: store.database)
        try await remoteCaller.save(on: store.database)
        try await context.save(on: store.database)

        let relation = try KeepTalkingNodeRelation(
            from: owner,
            to: remoteCaller,
            relationship: .trusted
        )
        try await relation.save(on: store.database)

        let bundle = KeepTalkingPrimitiveBundle(
            name: "open-with-url",
            indexDescription: "Open a URL",
            action: .openWithURL
        )
        let action = KeepTalkingAction(
            payload: .primitive(bundle),
            remoteAuthorisable: true,
            blockingAuthorisation: blockingAuthorisation
        )
        let ownerID = try owner.requireID()
        let callerID = try remoteCaller.requireID()
        let contextID = try context.requireID()

        action.$node.id = ownerID
        action.descriptor = KeepTalkingActionDescriptor(
            subject: nil,
            action: KeepTalkingActionWithDescription(description: "Open a URL"),
            object: nil
        )
        try await action.save(on: store.database)

        let approval = try KeepTalkingNodeRelationActionRelation(
            relation: relation,
            action: action,
            approvingContext: .contexts([context]),
            permission: .all
        )
        try await approval.save(on: store.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: ownerID),
            identity: KeepTalkingIdentity(node: ownerID, localStore: store),
            transport: .unavailable
        )
        let request = KeepTalkingActionCallRequest(
            contextID: contextID,
            callerNodeID: callerID,
            targetNodeID: ownerID,
            call: KeepTalkingActionCall(action: try #require(action.id), arguments: [:])
        )
        return (client, context, request)
    }

    @Test("a remote caller's blocking call posts a card on the host and fails closed when denied")
    func remoteBlockingAuthorisationFailsClosed() async throws {
        let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
        let result = try await call(fixture, answering: false)
        #expect(result.isError == true)
        #expect(result.errorMessage?.localizedCaseInsensitiveContains("not authorized") == true)
    }

    @Test("approvedByContinuation skips the approval card")
    func approvedByContinuationSkipsApprovalCard() async throws {
        let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
        await withKeepTalkingClient(fixture.client) { kt in
            let result = await KeepTalkingActionsActuator.executeActionCallRequest(
                fixture.request,
                context: fixture.context,
                approvedByContinuation: true
            )(kt)
            #expect(result.errorMessage?.localizedCaseInsensitiveContains("not authorized") != true)
        }
        #expect(try await pendingCards(in: fixture).isEmpty)
    }

    @Test("pre-arrival cancel request short-circuits subsequent incoming action call atomically")
    func preArrivalCancelShortCircuitsExecution() async throws {
        let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
        let cancelRequest = KeepTalkingActionCallRequest(
            contextID: fixture.request.contextID,
            callerNodeID: fixture.request.callerNodeID,
            targetNodeID: fixture.request.targetNodeID,
            call: KeepTalkingActionCall(
                action: KeepTalkingActionsActuator.cancelActionID,
                arguments: [
                    "target_request_id": .string(fixture.request.id.uuidString.lowercased())
                ]
            )
        )
        await withKeepTalkingClient(fixture.client) { kt in
            let cancelAck = KeepTalkingActionsActuator.handleIncomingCancelRequest(
                cancelRequest
            )(kt)
            #expect(cancelAck.isError == false)

            do {
                try await KeepTalkingActionsActuator.handleIncomingActionCallRequest(
                    fixture.request
                )(kt)
            } catch {}

            let cached = fixture.client.actionCallCoordinator.completedIncomingResult(
                for: fixture.request.id
            )
            #expect(cached?.isError == true)
            #expect(cached?.errorMessage == "cancelled")
        }
        #expect(try await pendingCards(in: fixture).isEmpty)
    }
}
