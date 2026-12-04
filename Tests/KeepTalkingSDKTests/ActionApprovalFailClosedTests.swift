import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

/// An action declaring `blockingAuthorisation` must never execute unattended.
///
/// The approval check used to bind the handler inside its `if` condition, so a
/// host that installed no handler skipped approval entirely and the call ran —
/// it failed *open*. These cover the fail-closed behaviour so that cannot
/// silently return.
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
            localStore: store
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

    @Test("a blocking-authorisation action is denied when no approval handler is installed")
    func deniesWhenHandlerMissing() async throws {
        let fixture = try await makeFixture(blockingAuthorisation: true)
        // Deliberately install nothing.
        await withKeepTalkingClient(fixture.client.context) { kt in
            let result = await KeepTalkingActionsActuator.executeActionCallRequest(
                fixture.request,
                context: fixture.context
            )(kt)
            #expect(result.isError == true)
        }
    }

    @Test("a blocking-authorisation action is denied when the handler refuses")
    func deniesWhenHandlerReturnsFalse() async throws {
        let fixture = try await makeFixture(blockingAuthorisation: true)
        fixture.client.setActionApprovalHandler { _, _, _ in false }
        await withKeepTalkingClient(fixture.client.context) { kt in
            let result = await KeepTalkingActionsActuator.executeActionCallRequest(
                fixture.request,
                context: fixture.context
            )(kt)
            #expect(result.isError == true)
        }
    }

    @Test("a blocking-authorisation action is denied when the context cannot be resolved")
    func deniesWhenContextMissing() async throws {
        let fixture = try await makeFixture(blockingAuthorisation: true)
        // A handler is installed, but with no context there is nothing to show
        // the user, so this must still deny rather than fall through.
        fixture.client.setActionApprovalHandler { _, _, _ in true }
        await withKeepTalkingClient(fixture.client.context) { kt in
            let result = await KeepTalkingActionsActuator.executeActionCallRequest(
                fixture.request,
                context: nil
            )(kt)
            #expect(result.isError == true)
        }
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
            relationship: .trusted([context])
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
            localStore: store
        )
        let request = KeepTalkingActionCallRequest(
            contextID: contextID,
            callerNodeID: callerID,
            targetNodeID: ownerID,
            call: KeepTalkingActionCall(action: try #require(action.id), arguments: [:])
        )
        return (client, context, request)
    }

    @Test("remote caller on blockingAuthorisation == true fails closed without handler or continuation")
    func remoteBlockingAuthorisationFailsClosed() async throws {
        let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
        await withKeepTalkingClient(fixture.client.context) { kt in
            let result = await KeepTalkingActionsActuator.executeActionCallRequest(
                fixture.request,
                context: fixture.context
            )(kt)
            #expect(result.isError == true)
            #expect(result.errorMessage?.localizedCaseInsensitiveContains("not authorized") == true)
        }
    }

    @Test("approvedByContinuation bypasses interactive approval handler prompt safely")
    func approvedByContinuationSkipsApprovalHandler() async throws {
        let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
        let handlerInvoked = NIOLockedValueBox(false)
        fixture.client.setActionApprovalHandler { _, _, _ in
            handlerInvoked.withLockedValue { $0 = true }
            return false
        }

        await withKeepTalkingClient(fixture.client.context) { kt in
            let result = await KeepTalkingActionsActuator.executeActionCallRequest(
                fixture.request,
                context: fixture.context,
                approvedByContinuation: true
            )(kt)
            #expect(!handlerInvoked.withLockedValue { $0 })
            #expect(result.errorMessage?.localizedCaseInsensitiveContains("not authorized") != true)
        }
    }

    @Test("pre-arrival cancel request short-circuits subsequent incoming action call atomically")
    func preArrivalCancelShortCircuitsExecution() async throws {
        let fixture = try await makeRemoteFixture(blockingAuthorisation: true)
        let handlerInvoked = NIOLockedValueBox(false)
        fixture.client.setActionApprovalHandler { _, _, _ in
            handlerInvoked.withLockedValue { $0 = true }
            return true
        }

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
        await withKeepTalkingClient(fixture.client.context) { kt in
            let cancelAck = KeepTalkingActionsActuator.handleIncomingCancelRequest(
                cancelRequest
            )(kt)
            #expect(cancelAck.isError == false)

            do {
                try await KeepTalkingActionsActuator.handleIncomingActionCallRequest(
                    fixture.request
                )(kt)
            } catch {}

            #expect(!handlerInvoked.withLockedValue { $0 })
            let cached = fixture.client.actionCallCoordinator.completedIncomingResult(
                for: fixture.request.id
            )
            #expect(cached?.isError == true)
            #expect(cached?.errorMessage == "cancelled")
        }
    }

    // Deliberately not covered here: the positive path (an approving handler
    // letting a call through). This fixture grants the action to nobody, so
    // such a call still fails — at the *grant* check, with its own
    // authorization-flavoured error that cannot be told apart from an approval
    // denial by inspecting `errorMessage`. Asserting on it would either be
    // vacuous or would really be testing grant resolution. Grant behaviour is
    // covered by `RemoteActionCallTests`.
}
