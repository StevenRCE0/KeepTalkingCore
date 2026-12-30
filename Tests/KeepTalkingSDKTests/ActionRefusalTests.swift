import AIProxy
import FluentKit
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

private final class CallCounter: Sendable {
    private let box = NIOLockedValueBox(0)
    let afterCall = NIOLockedValueBox<(@Sendable () async -> Void)?>(nil)
    var count: Int { box.withLockedValue { $0 } }

    func next() -> Int {
        box.withLockedValue {
            $0 += 1
            return $0
        }
    }
}

struct ActionRefusalTests {
    /// Plays both agents: the one offered `kt_act_finish` is the action agent.
    private actor TwoAgents: AIConnector {
        struct Request {
            let messages: [AIMessage]
            let tools: [String]
            let toolChoice: AIToolChoice?

            var text: String { messages.compactMap { $0.content?.text }.joined(separator: "\n") }
        }

        nonisolated let capabilities = AIConnectorCapabilities(supportsNativeToolCalling: true)
        private(set) var main: [Request] = []
        private(set) var act: [Request] = []
        private(set) var consults: [Request] = []
        private let actionID: UUID
        private let raw: [Int]

        init(actionID: UUID, raw: [Int]) {
            self.actionID = actionID
            self.raw = raw
        }

        func completeTurn(
            messages: [AIMessage],
            tools: [KeepTalkingActionToolDefinition],
            model: String,
            toolChoice: AIToolChoice?,
            stage: AIStage,
            configuration: AITurnConfiguration?,
            toolExecutor: (@Sendable ([AIToolCall]) async throws -> [AIMessage])?
        ) async throws -> AITurnResult {
            let names = tools.map(\.functionName)
            let request = Request(messages: messages, tools: names, toolChoice: toolChoice)
            if messages.last?.content?.text.contains("Consultation —") == true {
                consults.append(request)
                return AITurnResult(assistantText: #"{"relevant": []}"#, toolCalls: [])
            }
            let finish = "kt_act_finish"
            if names.contains(finish) {
                act.append(request)
                if act.count == 1, let tool = names.first(where: { $0 != finish }) {
                    let calls = ["one", "two"].map { AIToolCall(id: $0, name: tool, argumentsJSON: #"{"n":"\#($0)"}"#) }
                    return AITurnResult(assistantText: nil, toolCalls: calls)
                }
                let report = #"{"summary":"Reported.","raw":\#(raw)}"#
                return AITurnResult(
                    assistantText: nil, toolCalls: [.init(id: "finish", name: finish, argumentsJSON: report)])
            }
            main.append(request)
            if main.count == 1 {
                let delegation = #"{"action_id":"\#(actionID.uuidString)","task":"do it"}"#
                let calls = ["first", "second"].map {
                    AIToolCall(id: $0, name: "kt_run_action", argumentsJSON: delegation)
                }
                return AITurnResult(assistantText: nil, toolCalls: calls)
            }
            return AITurnResult(assistantText: "Main reply \(main.count).", toolCalls: [])
        }
    }

    private static func isPendingCard(_ message: KeepTalkingContextMessage) -> Bool {
        if case .agentTurnContinuation(_, _, _, _, _, .pending) = message.type { true } else { false }
    }

    /// Runs `prompt` and denies the first card it posts.
    private func runDenied(
        _ prompt: String, _ surface: AgentSurface, _ config: KeepTalkingAgentConfiguration, _ kt: KeepTalkingClient
    ) async throws {
        let database = surface.store.database
        let denying = Task { [kt] in
            while !Task.isCancelled {
                let cards = try await KeepTalkingContextMessage.query(on: database).all().filter(Self.isPendingCard)
                if let card = cards.first?.id {
                    return try await KeepTalkingActionsActuator.answerApprovalCard(card, with: .deny)(kt)
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        _ = try await KeepTalkingOrchestrationActuator.runDequeuedAIPrompt(
            prompt, in: surface.contextID, agent: config)(kt)
        denying.cancel()
        _ = try? await denying.value
    }

    private func withAgents(
        asking: Bool,
        raw: [Int],
        layout: KeepTalkingOrchestrationStrategy = .legacy,
        profile: AIModelProfile? = nil,
        actProfile: AIModelProfile? = nil,
        padding: Int = 0,
        _ body: (AgentSurface, TwoAgents, KeepTalkingAgentConfiguration, CallCounter) async throws -> Void
    ) async throws {
        let made = CallCounter()
        let registry = KeepTalkingPrimitiveRegistry(
            toolParameters: { _ in ["type": AIProxyJSONValue.string("object")] },
            callAction: { _, _, _, _ in
                let call = made.next()
                await made.afterCall.withLockedValue { $0 }?()
                return KeepTalkingPrimitiveActionResponse(
                    text: "secret output \(call)" + String(repeating: "x", count: padding))
            })
        try await AgentSurface.with(primitiveRegistry: registry) { surface in
            let actionID = try await surface.mountPrimitive(
                KeepTalkingPrimitiveBundle(name: "open", indexDescription: "Opens a page.", action: .openWithURL))
            let action = try #require(try await KeepTalkingAction.find(actionID, on: surface.store.database))
            action.blockingAuthorisation = asking
            try await action.save(on: surface.store.database)
            let agents = TwoAgents(actionID: actionID, raw: raw)
            try await body(
                surface, agents,
                KeepTalkingAgentConfiguration(
                    main: .init(connector: agents, model: "test", profile: profile),
                    act: .init(connector: agents, model: "test", profile: actProfile), orchestrationStrategy: layout),
                made)
        }
    }

    @Test(
        "a denied call ends the run with one reply without tools, and later runs read that reply",
        arguments: [KeepTalkingOrchestrationStrategy.legacy, .orchestrated])
    func deniedCallEndsTheRun(layout: KeepTalkingOrchestrationStrategy) async throws {
        try await withAgents(asking: true, raw: [1], layout: layout) { surface, agents, config, made in
            try await withKeepTalkingClient(surface.client) { kt in
                try await KeepTalkingNodesActuator.persistMyNode()(kt)
                try await runDenied("open it", surface, config, kt)

                #expect(made.count == 0)
                let act = await agents.act
                #expect(act.count == 2, "one turn to call, one to report, and no second delegation")
                #expect(act.last?.tools == ["kt_act_finish"])
                #expect(act.last?.text.contains("not_run") == true, "the call beside the refused one is never made")

                let main = await agents.main
                #expect(main.count == 2)
                let last = try #require(main.last)
                guard case .some(.none) = last.toolChoice else {
                    Issue.record("the last reply may not call tools")
                    return
                }
                let replies = last.messages.filter { $0.role == .tool }.compactMap { $0.content?.text }
                #expect(replies.count == 2)
                #expect(replies.first?.contains(#""outcome":"refused""#) == true, "\(replies)")
                #expect(replies.first?.contains("Reported.") == true)
                #expect(replies.last?.contains("not_run") == true)

                _ = try await KeepTalkingOrchestrationActuator.runDequeuedAIPrompt(
                    "and now?", in: surface.contextID, agent: config)(kt)
                let next = try #require(await agents.main.last)
                #expect(next.text.contains("Main reply 2."))
                #expect(!next.text.contains("not_run"))
            }
        }
    }

    @Test("a consult of the thread a call was refused in reads how the run ended")
    func consultReadsTheEnding() async throws {
        var layout = KeepTalkingOrchestrationStrategy.orchestrated
        layout.consultsStoredThreads = true
        try await withAgents(asking: true, raw: [], layout: layout) { surface, agents, config, _ in
            try await withKeepTalkingClient(surface.client) { kt in
                try await KeepTalkingNodesActuator.persistMyNode()(kt)
                try await runDenied("open it", surface, config, kt)
                try await KeepTalkingMessagingActuator.send("another topic", in: surface.contextID)(kt)
                let boundary = try #require(
                    try await KeepTalkingContextMessage.query(on: surface.store.database)
                        .filter(\.$context.$id == surface.contextID).all()
                        .sortedForSync().last?.id)
                try await KeepTalkingMessagingActuator.markTurningPoint(
                    at: boundary, currentTopicName: "another", in: surface.contextID)(kt)
                _ = try await KeepTalkingOrchestrationActuator.runDequeuedAIPrompt(
                    "what happened before?", in: surface.contextID, agent: config)(kt)
                let consults = await agents.consults
                #expect(!consults.isEmpty)
                #expect(consults.contains { $0.text.contains("Main reply 2.") })
                #expect(!consults.contains { $0.text.contains("not_run") })
            }
        }
    }

    @Test("the main agent gets the report and only the raw calls the action agent picked")
    func onlyPickedCallsGoUp() async throws {
        try await withAgents(asking: false, raw: [2]) { surface, agents, config, made in
            try await withKeepTalkingClient(surface.client) { kt in
                try await KeepTalkingNodesActuator.persistMyNode()(kt)
                _ = try await KeepTalkingOrchestrationActuator.runDequeuedAIPrompt(
                    "open it", in: surface.contextID, agent: config)(kt)
                #expect(made.count >= 2)
                let last = try #require(await agents.main.last)
                let report = try #require(last.messages.first { $0.role == .tool }?.content?.text)
                #expect(report.contains(#""outcome":"done""#), "\(report)")
                #expect(report.contains("secret output 2"))
                #expect(!report.contains("secret output 1"))
            }
        }
    }

    @Test("an action's own agent announces its replies too, on the run that called it")
    func nestedRepliesAreAnnounced() async throws {
        try await withAgents(asking: false, raw: []) { surface, _, config, _ in
            try await withKeepTalkingClient(surface.client) { kt in
                try await KeepTalkingNodesActuator.persistMyNode()(kt)
                let seen = NIOLockedValueBox<[KeepTalkingAgentTurnCompletion]>([])
                let subscription = kt.queues.turnCompletions.observe { turn in seen.withLockedValue { $0.append(turn) }
                }
                defer { subscription.cancel() }
                await KeepTalkingAIQueueActuator.startQueues(
                    .init(
                        waitUntilActive: {}, client: { [kt] _ in kt }, configuration: { _, _, _ in config },
                        messagesChanged: { _ in }))(kt)
                let entry = KeepTalkingAIQueueEntry(contextID: surface.contextID, kind: .prompt, text: "open it")
                for await _ in try await KeepTalkingAIQueueActuator.enqueueAndFollow(entry)(kt) {}
                #expect(try await eventually { seen.withLockedValue { $0.last?.isLast == true } })
                #expect(seen.withLockedValue { $0.map(\.isLast) } == [false, false, true])
                #expect(try seen.withLockedValue { try $0.allSatisfy { try $0.runID == entry.requireID() } })
            }
        }
    }

    private func longResult(
        main: AIModelProfile?, act: AIModelProfile?
    ) async throws -> (action: [String], report: String) {
        var action: [String] = []
        var report = ""
        try await withAgents(
            asking: false, raw: [1, 2], profile: main, actProfile: act, padding: 40_000
        ) { surface, agents, config, _ in
            try await withKeepTalkingClient(surface.client) { kt in
                try await KeepTalkingNodesActuator.persistMyNode()(kt)
                _ = try await KeepTalkingOrchestrationActuator.runDequeuedAIPrompt(
                    "open it", in: surface.contextID, agent: config)(kt)
                let act = await agents.act
                action = act[1].messages.filter { $0.role == .tool }.compactMap { $0.content?.text }
                report = try #require(await agents.main.last?.messages.first { $0.role == .tool }?.content?.text)
            }
        }
        return (action, report)
    }

    @Test("each agent gets what its own model has room for")
    func resultsFitEachWindow() async throws {
        let large = AIModelProfile(contextWindow: 200_000, maxOutputTokens: 8_000)
        let small = AIModelProfile(contextWindow: 16_000, maxOutputTokens: 4_000)

        let roomy = try await longResult(main: large, act: large)
        #expect(roomy.action.count == 2)
        #expect(roomy.action.allSatisfy { $0.utf8.count > 40_000 && !$0.contains("output truncated") })
        #expect(roomy.report.utf8.count > 80_000)
        #expect(!roomy.report.contains("output truncated"))

        let tightAction = try await longResult(main: large, act: small)
        #expect(tightAction.action.allSatisfy { $0.contains("output truncated") })
        #expect(tightAction.action.reduce(0) { $0 + $1.utf8.count } < 12_000 * 4)
        #expect(tightAction.action[1].utf8.count < tightAction.action[0].utf8.count)

        let tightMain = try await longResult(main: small, act: large)
        #expect(tightMain.action.allSatisfy { !$0.contains("output truncated") })
        #expect(tightMain.report.contains("output truncated"))
        #expect(tightMain.report.utf8.count < 12_000 * 4)
        #expect(tightMain.report.contains("Reported."))

        let unindexed = try await longResult(main: nil, act: nil)
        #expect(unindexed.action.allSatisfy { $0.utf8.count < 10_000 })
        #expect(unindexed.report.utf8.count < 10_000)
    }

    @Test("the largest result a host sends still fits a relay frame once sealed")
    func envelopeGateFitsTheRelay() async throws {
        try await AgentSurface.with { surface in
            try await withKeepTalkingClient(surface.client) { kt in
                try await KeepTalkingNodesActuator.persistMyNode()(kt)
                let line = #"let path = "/usr/local/bin" // a line of code"# + "\n"
                let text = String(repeating: line, count: ToolOutputBudget.envelopeBytes / line.utf8.count)
                let result = KeepTalkingActionCallResult(
                    requestID: UUID(), contextID: surface.contextID, callerNodeID: surface.nodeID,
                    targetNodeID: surface.nodeID, actionID: UUID(),
                    content: [.text(text: text, annotations: nil, _meta: nil)])
                let content = try await KeepTalkingCryptoActuator.encryptAsymmetricPayload(
                    JSONEncoder().encode(result), recipientNodeID: surface.nodeID, purpose: "test")(kt)
                let sealed = try await KeepTalkingCryptoActuator.encryptAgentTurnContinuationResponseEnvelope(
                    .init(
                        continuationMessageID: UUID(), agentTurnID: UUID(), contextID: surface.contextID,
                        responderNodeID: surface.nodeID, originNodeID: surface.nodeID, state: .fulfilled,
                        encryptedPayload: content.ciphertext))(kt)
                let packet = try KeepTalkingEnvelopePacket.encode(
                    KeepTalkingEncryptedAgentTurnContinuationResponseEnvelope(sealed))
                #expect(
                    packet.count < KeepTalkingIrohSFUFrame.maxPublishLength, "\(text.utf8.count) became \(packet.count)"
                )
            }
        }
    }

    @Test("turning an action off mid-run refuses its next call, and later runs aren't offered it")
    func revokedMidRun() async throws {
        try await withAgents(asking: false, raw: []) { surface, agents, config, made in
            try await withKeepTalkingClient(surface.client) { kt in
                try await KeepTalkingNodesActuator.persistMyNode()(kt)
                let offered = try await KeepTalkingOrchestrationActuator.resolveActionRuntimeCatalog(
                    in: surface.context)(kt).actionStubs.map(\.actionID)
                let actionID = try #require(offered.first)
                made.afterCall.withLockedValue { hook in
                    hook = { [kt] in
                        _ = try? await KeepTalkingActionsActuator.modifyAction(actionID: actionID, disabled: true)(kt)
                    }
                }
                _ = try await KeepTalkingOrchestrationActuator.runDequeuedAIPrompt(
                    "open it", in: surface.contextID, agent: config)(kt)
                #expect(made.count == 1)
                let main = await agents.main
                #expect(main.count == 2)
                let report = try #require(main.last?.messages.first { $0.role == .tool }?.content?.text)
                #expect(report.contains(#""outcome":"refused""#), "\(report)")
                #expect(report.contains("turned off"))
                let later = try await KeepTalkingOrchestrationActuator.resolveActionRuntimeCatalog(
                    in: surface.context)(kt).actionStubs.map(\.actionID)
                #expect(!later.contains(actionID))
            }
        }
    }

    @Test("a refusal survives a restart: the run still ends with one reply without tools")
    func refusalSurvivesRestart() async throws {
        let saved = AIAgentCheckpoint(completedTurnCount: 9, refusal: .unanswered)
        let restored = try JSONDecoder().decode(AIAgentCheckpoint.self, from: JSONEncoder().encode(saved))
        let choices = CallCounter()
        let orchestrator = AIOrchestrator(
            dependencies: .init(
                aiConnector: TwoAgents(actionID: UUID(), raw: []),
                turnRunner: { _, _, _, choice, _, _, _ in
                    if case .some(.none) = choice { _ = choices.next() }
                    return AITurnResult(
                        assistantText: "Stopped.", toolCalls: [.init(id: "late", name: "late", argumentsJSON: "{}")])
                },
                assistantMessageBuilder: { .assistantToolCalls($0.toolCalls, text: $0.assistantText) },
                toolExecutor: { _ in
                    Issue.record("no call may run after a refusal")
                    return []
                },
                assistantPublisher: { _ in }
            ),
            configuration: .init(maxTurns: 1)
        )
        let reply = try await orchestrator.run(messages: [.user("go")], tools: [], model: "test", checkpoint: restored)
        #expect(reply == "Stopped.")
        #expect(choices.count == 1)
    }

    @Test("a checkpoint saved before refusals existed still loads")
    func oldCheckpointLoads() throws {
        let old = Data(
            #"{"messages":[],"completedTurnCount":2,"completedToolCallIndexes":[],"hasActiveToolTurn":false,"latestAssistantText":"hi","isComplete":false}"#
                .utf8)
        let checkpoint = try JSONDecoder().decode(AIAgentCheckpoint.self, from: old)
        #expect(checkpoint.completedTurnCount == 2)
        #expect(checkpoint.refusal == nil)
    }

    @Test(
        "a host's outcome reaches the caller as it was",
        arguments: [
            KeepTalkingActionCallOutcome.done, .failed(reason: "offline"), .failed(reason: nil), .refused(.denied),
            .refused(.stopped), .refused(.unanswered), .refused(.revoked),
        ])
    func outcomeRoundTrip(outcome: KeepTalkingActionCallOutcome) throws {
        let result = KeepTalkingActionCallResult(
            requestID: UUID(), contextID: UUID(), callerNodeID: UUID(), targetNodeID: UUID(), actionID: UUID(),
            outcome: outcome)
        let received = try JSONDecoder().decode(
            KeepTalkingActionCallResult.self, from: JSONEncoder().encode(result))
        #expect(received.outcome == outcome)
        #expect(received.isError == (outcome != .done))
    }
}
