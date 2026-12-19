import AIProxy
import FluentKit
import Foundation
import MCP
import Testing

@testable import KeepTalkingSDK

/// Lock-based (not an actor) so a signal handler can record synchronously
/// and delivery order is preserved.
final class ActionCallActivityRecorder: @unchecked Sendable {
    private let recorder = SignalRecorder<KeepTalkingActionCallActivity>()

    func record(_ activity: KeepTalkingActionCallActivity) {
        recorder.record(activity)
    }

    func snapshot() -> [KeepTalkingActionCallActivity] {
        recorder.snapshot
    }

    func waitForCount(_ count: Int) async {
        await recorder.waitForCount(count)
    }

    func settle() async {
        await recorder.settle()
    }
}

actor ActionExecutionCounter {
    private(set) var count = 0

    func record() {
        count += 1
    }
}

struct ActionCallActivityTests {
    @Test("an inbound call claiming this node's own identity is refused")
    func inboundSelfImpersonationIsRefused() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let node = KeepTalkingNode(id: UUID())
        let context = KeepTalkingContext(id: UUID())
        try await node.save(on: store.database)
        try await context.save(on: store.database)
        let nodeID = try #require(node.id)
        let contextID = try #require(context.id)

        let executions = ActionExecutionCounter()
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: nodeID),
            identity: KeepTalkingIdentity(
                node: node.id!,
                localStore: store,
                keychain: KeepTalkingInMemoryKeychainStore(),
                primitiveRegistry: KeepTalkingPrimitiveRegistry(
                    toolParameters: { _ in ["type": AIProxyJSONValue.string("object")] },
                    callAction: { _, _, _, _ in
                        await executions.record()
                        return KeepTalkingPrimitiveActionResponse(text: "done")
                    }
                )
            )
        )
        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(
                    name: "open-with-url",
                    indexDescription: "Open a URL",
                    action: .openWithURL
                )
            ),
            node: node
        )(store.database)
        let actionID = try #require(action.id)

        // Grant the action to this node, so authorization would ALLOW the call.
        // The point of the test is that identity, not permission, is what stops
        // it: these are exactly the self-grants a spoofer would be inheriting.
        let identityRelation = try KeepTalkingNodeRelation(
            from: node,
            to: node,
            relationship: .owner
        )
        try await identityRelation.save(on: store.database)
        var grant = KeepTalkingGrantTransaction()
        grant.grant(in: contextID, actionID: actionID, to: nodeID)
        try await KeepTalkingActionsActuator.grantActionPermission(
            transaction: grant,
            node: node
        )(store.database)

        // Arrives over the wire claiming to be us — impossible for a genuine
        // local call, which never leaves the node.
        try await withKeepTalkingClient(client) { kt in
            try await KeepTalkingActionsActuator.handleIncomingActionCallRequest(
                KeepTalkingActionCallRequest(
                    contextID: contextID,
                    callerNodeID: nodeID,
                    targetNodeID: nodeID,
                    call: KeepTalkingActionCall(action: actionID)
                )
            )(kt)

            #expect(await executions.count == 0)
        }
    }

    @Test("local action activity is ordered once and ends after cancellation")
    func localActionActivityLifecycle() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let node = KeepTalkingNode(id: UUID())
        let context = KeepTalkingContext(id: UUID())
        try await node.save(on: store.database)
        try await context.save(on: store.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: try #require(context.id),
                node: try #require(node.id)
            ),
            identity: KeepTalkingIdentity(
                node: node.id!,
                localStore: store,
                keychain: KeepTalkingInMemoryKeychainStore(),
                primitiveRegistry: KeepTalkingPrimitiveRegistry(
                    toolParameters: { _ in ["type": AIProxyJSONValue.string("object")] },
                    callAction: { _, call, _, _ in
                        if case .bool(true) = call.arguments["wait"] {
                            try await Task.sleep(for: .seconds(30))
                        }
                        return KeepTalkingPrimitiveActionResponse(text: "done")
                    }
                )
            )
        )
        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(
                    name: "open-with-url",
                    indexDescription: "Open a URL",
                    action: .openWithURL
                )
            ),
            node: node
        )(store.database)
        // A `values` stream keeps the SDK's emission order and misses nothing
        // sent after it exists, so subscribe before the first call.
        let activityStream = client.actionCallActivities.values
        let actionID = try #require(action.id)
        let nodeID = try #require(node.id)
        let contextID = try #require(context.id)

        // The execution gate consults grants for (caller, context) with no
        // special case for the action's own host, so a self-hosted call needs
        // the same relation-plus-grant a remote caller does. Build both through
        // the production paths: the owner identity relation this node keeps to
        // itself, then a grant over it.
        let identityRelation = try KeepTalkingNodeRelation(
            from: node,
            to: node,
            relationship: .owner
        )
        try await identityRelation.save(on: store.database)

        var grant = KeepTalkingGrantTransaction()
        grant.grant(in: contextID, actionID: actionID, to: nodeID)
        try await KeepTalkingActionsActuator.grantActionPermission(
            transaction: grant,
            node: node
        )(store.database)

        try await withKeepTalkingClient(client) { kt in
            let firstResult = try await KeepTalkingActionsActuator.dispatchActionCall(
                actionOwner: nodeID,
                call: KeepTalkingActionCall(action: actionID),
                context: context
            )(kt)
            #expect(!firstResult.isError)

            let task = Task {
                try await KeepTalkingActionsActuator.dispatchActionCall(
                    actionOwner: nodeID,
                    call: KeepTalkingActionCall(
                        action: actionID,
                        arguments: ["wait": .bool(true)]
                    ),
                    context: context
                )(kt)
            }
            // Driven by the stream itself: the third activity is the second call
            // beginning, which is when to cancel it, and the fourth is that call
            // ending. Nothing is sampled before it has been delivered.
            let collected = await withTimeout {
                var activities: [KeepTalkingActionCallActivity] = []
                for await activity in activityStream {
                    activities.append(activity)
                    if activities.count == 3 { task.cancel() }
                    if activities.count == 4 { break }
                }
                return activities
            }
            let activities = try #require(collected)
            let cancelledResult = try await task.value

            #expect(cancelledResult.isError)
            #expect(activities.map(\.phase.isEnded) == [false, true, false, true])
            #expect(Set(activities.map(\.requestID)).count == 2)
            #expect(activities.allSatisfy { $0.actionID == actionID })
            #expect(kt.identity.actionRuns.runs.current.allSatisfy { $0.state == .finished }, "a cancelled call ends")

            let stopped = Task {
                let result = try await KeepTalkingActionsActuator.dispatchActionCall(
                    actionOwner: nodeID,
                    call: KeepTalkingActionCall(
                        action: actionID,
                        arguments: ["wait": .bool(true)]
                    ),
                    context: context
                )(kt)
                return (result, Task.isCancelled)
            }
            let running = await withTimeout {
                while true {
                    if let row = kt.identity.actionRuns.runs.current.first(where: { $0.state == .running }) {
                        return row.id
                    }
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
            KeepTalkingActionsActuator.stopActionRun(try #require(running))(kt)
            let (stoppedResult, agentWasCancelled) = try await stopped.value
            #expect(stoppedResult.errorMessage == "cancelled")
            #expect(!agentWasCancelled, "stopping one action leaves the agent running")
        }
    }

    private static func request(_ arguments: [String: Value] = [:]) -> KeepTalkingActionCallRequest {
        KeepTalkingActionCallRequest(
            contextID: UUID(), callerNodeID: UUID(), targetNodeID: UUID(),
            call: KeepTalkingActionCall(action: UUID(), arguments: arguments))
    }

    private static func card(
        for request: KeepTalkingActionCallRequest, _ state: KeepTalkingContextMessage.AgentTurnContinuationState
    ) -> KeepTalkingContextMessage {
        KeepTalkingContextMessage(
            context: KeepTalkingContext(id: request.contextID), sender: .node(node: request.targetNodeID),
            content: "open",
            type: .agentTurnContinuation(
                toolCallID: request.id.uuidString.lowercased(), actionID: request.call.action,
                targetNodeID: request.targetNodeID, kind: "open", encryptedPayload: Data(), state: state))
    }

    @Test("a run waits with its card, runs once approved, and stays a while after it ended")
    func runFollowsItsCard() {
        let pool = KeepTalkingActionRunPool()
        let request = Self.request(["url": .string("https://example.com")])
        pool.begin(request)
        #expect(pool.runs.current.map(\.state) == [.running])
        #expect(pool.runs.current.first?.parameters == ["url": "https://example.com"])
        pool.follow(Self.card(for: request, .pending))
        #expect(pool.runs.current.map(\.state) == [.waitingForApproval])
        pool.follow(Self.card(for: request, .fulfilled))
        #expect(pool.runs.current.map(\.state) == [.running])
        pool.end(request.id)
        #expect(pool.runs.current.map(\.state) == [.finished])
        #expect(pool.runs.current.first?.endedAt != nil)
    }

    @Test("a run that never got its approval leaves nothing, and old ones go when the next one starts")
    func endedRuns() {
        let pool = KeepTalkingActionRunPool()
        let (refused, old, new) = (Self.request(), Self.request(), Self.request())
        pool.begin(refused)
        pool.follow(Self.card(for: refused, .pending))
        pool.follow(Self.card(for: refused, .rejected))
        pool.end(refused.id)
        #expect(pool.runs.current.isEmpty)

        pool.begin(old)
        pool.end(old.id, at: Date().addingTimeInterval(1 - KeepTalkingActionRunPool.keepsEnded))
        #expect(pool.runs.current.map(\.id) == [old.id])
        pool.begin(new)
        #expect(pool.runs.current.map(\.id) == [old.id, new.id])
        pool.end(old.id, at: Date().addingTimeInterval(-1 - KeepTalkingActionRunPool.keepsEnded))
        #expect(pool.runs.current.map(\.id) == [new.id])
    }

    @Test("a caller's earlier calls of an action stay for as long as its last one, up to a limit")
    func earlierCallsStay() {
        let pool = KeepTalkingActionRunPool()
        let first = Self.request(["page": .string("1")])
        func again(_ page: Int) -> KeepTalkingActionCallRequest {
            KeepTalkingActionCallRequest(
                contextID: first.contextID, callerNodeID: first.callerNodeID, targetNodeID: first.targetNodeID,
                call: KeepTalkingActionCall(
                    action: first.call.action, arguments: ["page": .string(String(page))]))
        }
        let longAgo = Date().addingTimeInterval(-1 - KeepTalkingActionRunPool.keepsEnded)
        pool.begin(first)
        let second = again(2)
        pool.begin(second)
        pool.end(first.id, at: longAgo)
        #expect(pool.runs.current.map(\.parameters) == [["page": "1"], ["page": "2"]])
        pool.end(second.id, at: longAgo)
        #expect(pool.runs.current.isEmpty)

        let limit = KeepTalkingActionRunPool.keepsCalls
        let many = (1...limit + 5).map(again)
        for request in many {
            pool.begin(request)
            pool.end(request.id)
        }
        #expect(pool.runs.current.map(\.id) == many.suffix(limit).map(\.id))
    }

    @Test("outgoing remote activity ends when delivery fails")
    func outgoingRemoteActivityEndsOnFailure() async throws {
        let selfNodeID = UUID()
        let remoteNodeID = UUID()
        let context = KeepTalkingContext(id: UUID())
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: try #require(context.id),
                node: selfNodeID
            ),
            identity: KeepTalkingIdentity(node: selfNodeID, localStore: try await KeepTalkingInMemoryStore.make())
        )
        let recorder = ActionCallActivityRecorder()
        client.actionCallActivities.observe { recorder.record($0) }
        client.deactivate()

        await withKeepTalkingClient(client) { kt in
            do {
                _ = try await KeepTalkingActionsActuator.dispatchActionCall(
                    actionOwner: remoteNodeID,
                    call: KeepTalkingActionCall(action: UUID()),
                    context: context
                )(kt)
                Issue.record("Expected remote delivery to fail while disconnected")
            } catch {}

            await recorder.waitForCount(2)
            let activities = recorder.snapshot()
            #expect(activities.map(\.phase) == [.began, .ended(.failure)])
            #expect(activities.first?.callerNodeID == selfNodeID)
            #expect(activities.first?.targetNodeID == remoteNodeID)
        }
    }

    @Test("reserved action calls do not emit visible activity")
    func reservedActionsAreExcluded() async throws {
        let nodeID = UUID()
        let contextID = UUID()
        let store = try await KeepTalkingInMemoryStore.make()
        try await KeepTalkingContext(id: contextID).save(on: store.database)
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: nodeID),
            identity: KeepTalkingIdentity(node: nodeID, localStore: store)
        )
        let recorder = ActionCallActivityRecorder()
        client.actionCallActivities.observe { recorder.record($0) }

        await withKeepTalkingClient(client) { kt in
            try? await KeepTalkingActionsActuator.handleIncomingActionCallRequest(
                KeepTalkingActionCallRequest(
                    contextID: contextID,
                    callerNodeID: UUID(),
                    targetNodeID: nodeID,
                    call: KeepTalkingActionCall(action: KeepTalkingActionsActuator.cancelActionID)
                )
            )(kt)
            #if os(macOS)
            _ = await KeepTalkingActionsActuator.executeActionCallRequest(
                KeepTalkingActionCallRequest(
                    contextID: contextID,
                    callerNodeID: nodeID,
                    targetNodeID: nodeID,
                    call: KeepTalkingActionCall(action: KeepTalkingTransferActuator.stageFileActionID)
                ),
                context: nil
            )(kt)
            #endif

            await recorder.settle()
            #expect(recorder.snapshot().isEmpty)
        }
    }
}
