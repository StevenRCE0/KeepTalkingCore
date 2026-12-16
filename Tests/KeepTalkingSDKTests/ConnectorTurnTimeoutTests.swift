import Foundation
import Testing

@testable import KeepTalkingSDK

/// `awaitTurnRequest` is the wall clock over one LLM completion request.
/// AIProxy's `secondsToWait` is only an idle timer (reset by every received
/// byte), so a slow-dripping provider can outlive it forever and hang the
/// whole agent run with no error surfaced — these pin the three outcomes:
/// fast result passes through, a stall becomes a timeout error, and a user
/// cancel stays a cancel.
struct ConnectorTurnTimeoutTests {

    @Test("a request that finishes in time passes its result through")
    func fastRequestPassesThrough() async throws {
        let value = try await awaitTurnRequest(wallClockSeconds: 5) { "done" }
        #expect(value == "done")
    }

    @Test("a stalled request fails with the timeout error, not a hang")
    func stalledRequestTimesOut() async throws {
        await #expect(throws: AIConnectorTurnTimeoutError.self) {
            try await awaitTurnRequest(wallClockSeconds: 1) {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                return "never"
            }
        }
    }

    @Test("parent cancellation surfaces as CancellationError, never as a timeout")
    func parentCancellationStaysACancel() async throws {
        let task = Task {
            try await awaitTurnRequest(wallClockSeconds: 60) {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                return "never"
            }
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }

    @Test("AIOrchestrator and executeAgentToolCalls propagate CancellationError immediately without retrying")
    func cancellationPropagatesWithoutRetrying() async throws {
        let probe = OrchestratorCancellationProbe()
        let orchestrator = AIOrchestrator(
            dependencies: .init(
                aiConnector: StubConnector(),
                turnRunner: { _, _, _, _, _, _, _ in
                    AITurnResult(
                        assistantText: nil,
                        toolCalls: [.init(id: "c1", name: "slow", argumentsJSON: "{}")]
                    )
                },
                assistantMessageBuilder: { turn in
                    .assistantToolCalls(turn.toolCalls, text: turn.assistantText)
                },
                toolExecutor: { _ in
                    await probe.recordAttempt()
                    throw CancellationError()
                },
                assistantPublisher: { _ in },
                toolRetryObserver: { _, _, _ in
                    await probe.recordRetryCallback()
                }
            ),
            configuration: .init(maxTurns: 2, maxToolRetries: 3)
        )

        await #expect(throws: CancellationError.self) {
            _ = try await orchestrator.run(messages: [.user("hi")], tools: [], model: "test")
        }
        #expect(await probe.attempts == 1)
        #expect(await probe.retryCallbacks == 0)

        struct Boom: Error {}
        let negativeRetryOrchestrator = AIOrchestrator(
            dependencies: .init(
                aiConnector: StubConnector(),
                turnRunner: { _, _, _, _, _, _, _ in
                    AITurnResult(
                        assistantText: nil,
                        toolCalls: [.init(id: "c2", name: "fail", argumentsJSON: "{}")]
                    )
                },
                assistantMessageBuilder: { turn in
                    .assistantToolCalls(turn.toolCalls, text: turn.assistantText)
                },
                toolExecutor: { _ in throw Boom() },
                assistantPublisher: { _ in }
            ),
            configuration: .init(maxTurns: 1, maxToolRetries: -2)
        )
        await #expect(throws: Boom.self) {
            _ = try await negativeRetryOrchestrator.run(messages: [.user("hi")], tools: [], model: "test")
        }

        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: UUID()),
            identity: KeepTalkingIdentity(node: UUID(), localStore: store),
            transport: .unavailable
        )
        await client.awaitStartupWork()
        let context = KeepTalkingContext(id: contextID)
        try await context.save(on: store.database)

        let emptyCatalog = KeepTalkingActionRuntimeCatalog(
            catalog: KeepTalkingActionToolCatalog(definitions: []),
            routesByFunctionName: [:],
            actionStubs: [],
            remoteSemanticRetrievalActions: [],
            remoteActionCreationActions: [],
            lazyRegistry: KeepTalkingLazyToolRegistry()
        )
        await withKeepTalkingClient(client) { kt in
            let task = Task {
                try await KeepTalkingOrchestrationActuator.executeAgentToolCalls(
                    [.init(id: "cancelled-call", name: "nonexistent_tool", argumentsJSON: "{}")],
                    runtimeCatalog: emptyCatalog,
                    promptMessageID: nil,
                    context: context
                )(kt)
            }
            task.cancel()
            await #expect(throws: CancellationError.self) {
                _ = try await task.value
            }
            client.disconnect()
            await store.shutdown()
        }
    }
}

private actor StubConnector: AIConnector {
    let capabilities = AIConnectorCapabilities(supportsNativeToolCalling: true)

    func completeTurn(
        messages: [AIMessage],
        tools: [KeepTalkingActionToolDefinition],
        model: String,
        toolChoice: AIToolChoice?,
        stage: AIStage,
        configuration: AITurnConfiguration?,
        toolExecutor: (@Sendable ([AIToolCall]) async throws -> [AIMessage])?
    ) async throws -> AITurnResult {
        AITurnResult(assistantText: "ok", toolCalls: [])
    }
}

private actor OrchestratorCancellationProbe {
    var attempts = 0
    var retryCallbacks = 0

    func recordAttempt() { attempts += 1 }
    func recordRetryCallback() { retryCallbacks += 1 }
}
