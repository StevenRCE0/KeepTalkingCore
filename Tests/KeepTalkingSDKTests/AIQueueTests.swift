import FluentKit
import Foundation
import NIOConcurrencyHelpers
import Observation
import Testing

@testable import KeepTalkingSDK

@Suite("AI queue")
struct AIQueueTests {
    private struct SampleError: LocalizedError { var errorDescription: String? { "boom" } }

    /// Answers each prompt once its gate opens, in whatever order they open.
    private actor GatedModel: AIConnector {
        nonisolated let capabilities = AIConnectorCapabilities(supportsNativeToolCalling: true)
        private(set) var started: [String] = []
        private var failures: Set<String> = []
        private var open: Set<String> = []
        private var toolTurns: [String: Int] = [:]
        private var tool = "unknown"

        func fail(_ prompt: String) { failures.insert(prompt) }
        func succeed(_ prompt: String) { failures.remove(prompt) }
        func release(_ prompt: String) { open.insert(prompt) }
        func callTools(_ prompt: String, turns: Int, named name: String = "unknown") {
            toolTurns[prompt] = turns
            tool = name
        }

        func completeTurn(
            messages: [AIMessage], tools: [KeepTalkingActionToolDefinition], model: String, toolChoice: AIToolChoice?,
            stage: AIStage, configuration: AITurnConfiguration?,
            toolExecutor: (@Sendable ([AIToolCall]) async throws -> [AIMessage])?
        ) async throws -> AITurnResult {
            let text = messages.compactMap { $0.content?.text }.joined(separator: "\n")
            let prompt = ["first", "second", "third"].last { text.contains("ask \($0)") } ?? "?"
            started.append(prompt)
            while !open.contains(prompt) { try await Task.sleep(for: .milliseconds(5)) }
            if failures.contains(prompt) { throw SampleError() }
            if let turns = toolTurns[prompt], turns > 0 {
                toolTurns[prompt] = turns - 1
                return AITurnResult(
                    assistantText: nil,
                    toolCalls: ["a", "b"].map {
                        .init(
                            id: "\($0)\(turns)", name: tool,
                            argumentsJSON: #"{"query":"q","url":"https://example.com"}"#)
                    })
            }
            return AITurnResult(assistantText: "done \(prompt)", toolCalls: [])
        }
    }

    private final class Fixture: Sendable {
        let identity: KeepTalkingIdentity
        let contexts: [UUID]
        let clients: [UUID: KeepTalkingClient]
        let model = GatedModel()

        init(contexts count: Int = 1) async throws {
            let base = try await QueueTests.fixture(contexts: count)
            let contexts = try base.contexts.map { try $0.requireID() }
            let identity = base.identity
            let node = try #require(try await KeepTalkingNode.find(identity.node, on: identity.database))
            try await KeepTalkingNodeRelation(from: node, to: node, relationship: .owner).save(on: identity.database)
            self.contexts = contexts
            self.identity = identity
            clients = Dictionary(
                uniqueKeysWithValues: contexts.map {
                    (
                        $0,
                        KeepTalkingClient(
                            config: KeepTalkingConfig(contextID: $0, node: identity.node), identity: identity)
                    )
                })
        }

        var runs: [KeepTalkingAgentRunSnapshot] { identity.queues.ai.current }

        func start(
            waitUntilActive: @escaping @Sendable () async -> Void = {},
            beforeConnect: @escaping @Sendable () async throws -> Void = {}
        ) async {
            await KeepTalkingAIQueueActuator.startQueues(
                KeepTalkingAIQueueHost(
                    waitUntilActive: waitUntilActive,
                    client: { [clients] in
                        try await beforeConnect()

                        return try #require(clients[$0])
                    },
                    configuration: { [model] _, _, _ in
                        KeepTalkingAgentConfiguration(main: .init(connector: model, model: "test"))
                    },
                    messagesChanged: { _ in }
                ))(identity)
        }

        @discardableResult
        func ask(_ prompt: String, in index: Int = 0, kind: KeepTalkingAIQueueEntry.Kind = .prompt) async throws -> UUID
        {
            let entry = KeepTalkingAIQueueEntry(contextID: contexts[index], kind: kind, text: "ask \(prompt)")
            try await KeepTalkingAIQueueActuator.enqueue(entry)(identity)
            return try entry.requireID()
        }

        func count(_ text: String) async throws -> Int {
            try await KeepTalkingContextMessage.query(on: identity.database).all().filter { $0.content == text }.count
        }

        func shutdown() async {
            await KeepTalkingAIQueueActuator.pauseQueues()(identity)
            for await runs in identity.queues.ai.signal.values
            where !runs.contains(where: { $0.state == .running || $0.state == .suspended }) { break }
            for client in clients.values { await client.awaitStartupWork() }
        }
    }

    @Test("one prompt at a time in a conversation, and conversations don't wait for each other")
    func oneAtATimePerConversation() async throws {
        let fixture = try await Fixture(contexts: 2)
        await fixture.start()
        try await fixture.ask("first")
        try await fixture.ask("second")
        try await fixture.ask("third", in: 1)
        #expect(try await eventually { Set(await fixture.model.started) == ["first", "third"] })
        #expect(fixture.runs.map(\.state) == [.running, .queued, .running])

        await fixture.model.release("first")
        #expect(try await eventually { await fixture.model.started.contains("second") })
        await fixture.model.release("second")
        await fixture.model.release("third")
        #expect(try await eventually { fixture.runs.isEmpty })
        #expect(try await fixture.count("done second") == 1)
        await fixture.shutdown()
    }

    @Test("each turn of a run is announced once, however many tools it called, and the last one says so")
    func turnCompletions() async throws {
        let fixture = try await Fixture()
        let seen = NIOLockedValueBox<[KeepTalkingAgentTurnCompletion]>([])
        let subscription = fixture.identity.queues.turnCompletions.observe { turn in
            seen.withLockedValue { $0.append(turn) }
        }
        defer { subscription.cancel() }
        await fixture.start()
        await fixture.model.callTools("first", turns: 2)
        await fixture.model.release("first")
        let id = try await fixture.ask("first")
        #expect(try await eventually { seen.withLockedValue { $0.last?.isLast == true } })
        #expect(seen.withLockedValue { $0.map(\.isLast) } == [false, false, true])
        #expect(seen.withLockedValue { $0.allSatisfy { $0.runID == id && $0.contextID == fixture.contexts[0] } })
        #expect(try await eventually { fixture.runs.isEmpty })
        await fixture.shutdown()
    }

    @Test("a web search or fetch is announced while it's still running", arguments: ["web_search", "web_fetch"])
    func webToolsAreAnnouncedAtOnce(tool: String) async throws {
        let fixture = try await Fixture()
        let seen = NIOLockedValueBox(0)
        let seenByTool = NIOLockedValueBox<[Bool]>([])
        let subscription = fixture.identity.queues.turnCompletions.observe { _ in seen.withLockedValue { $0 += 1 } }
        defer { subscription.cancel() }
        let answer: @Sendable (String) async throws -> String = { _ in
            let isAnnounced = await eventually(within: .seconds(5)) { seen.withLockedValue { $0 == 1 } }
            seenByTool.withLockedValue { $0.append(isAnnounced) }
            return "found"
        }
        let client = try #require(fixture.clients[fixture.contexts[0]])
        client.setWebSearchProvider(answer)
        client.setWebFetchProvider(answer)
        await fixture.start()
        await fixture.model.callTools("first", turns: 1, named: tool)
        await fixture.model.release("first")
        try await fixture.ask("first")
        #expect(try await eventually { seen.withLockedValue { $0 == 2 } })
        #expect(seenByTool.withLockedValue { $0 } == [true, true])
        #expect(try await eventually { fixture.runs.isEmpty })
        await fixture.shutdown()
    }

    @Test("a failed run stays with its reason until it's retried")
    func failAndRetry() async throws {
        let fixture = try await Fixture()
        await fixture.start()
        await fixture.model.fail("first")
        await fixture.model.release("first")
        let id = try await fixture.ask("first")
        #expect(try await eventually { fixture.runs.map(\.state) == [.failed(message: "boom")] })
        await fixture.model.succeed("first")
        await KeepTalkingAIQueueActuator.retry(id)(fixture.identity)
        #expect(try await eventually { fixture.runs.isEmpty })
        #expect(try await fixture.count("ask first") == 1)
        await fixture.shutdown()
    }

    @Test("cancelling removes a waiting or a running row, and the next one starts")
    func cancel() async throws {
        let fixture = try await Fixture()
        await fixture.start()
        let running = try await fixture.ask("first")
        let waiting = try await fixture.ask("second")
        try await fixture.ask("third")
        #expect(try await eventually { await fixture.model.started == ["first"] })
        await KeepTalkingAIQueueActuator.cancel(waiting)(fixture.identity)
        #expect(fixture.runs.count == 2)
        await KeepTalkingAIQueueActuator.cancel(running)(fixture.identity)
        #expect(try await eventually { await fixture.model.started == ["first", "third"] })
        #expect(fixture.runs.count == 1)
        await fixture.model.release("third")
        #expect(try await eventually { fixture.runs.isEmpty })
        await fixture.shutdown()
    }

    @Test("a cancel that lands while the row is being claimed stops the run")
    func cancelDuringClaim() async throws {
        let fixture = try await Fixture()
        let entry = KeepTalkingAIQueueEntry(contextID: fixture.contexts[0], kind: .prompt, text: "ask first")
        let id = try entry.requireID()
        await fixture.start(waitUntilActive: { [identity = fixture.identity] in
            withObservationTracking {
                _ = identity.queues.ai.current
            } onChange: {
                Task { await KeepTalkingAIQueueActuator.cancel(id)(identity) }
                Thread.sleep(forTimeInterval: 0.3)
            }
        })
        await fixture.model.release("first")
        await fixture.model.release("second")
        for await _ in try await KeepTalkingAIQueueActuator.enqueueAndFollow(entry)(fixture.identity) {}
        try await fixture.ask("second")
        #expect(try await eventually { try await fixture.count("done second") == 1 })
        #expect(await fixture.model.started == ["second"])
        #expect(try await fixture.count("ask first") == 0)
        #expect(try await eventually { fixture.runs.isEmpty })
        await fixture.shutdown()
    }

    @Test("a run whose connect was superseded goes on with the next one")
    func supersededConnect() async throws {
        let fixture = try await Fixture()
        let isFirst = NIOLockedValueBox(true)
        await fixture.start(beforeConnect: {
            let isSuperseded = isFirst.withLockedValue { first in
                defer { first = false }

                return first
            }
            if isSuperseded { throw CancellationError() }
        })
        await fixture.model.release("first")
        let events = try await KeepTalkingAIQueueActuator.enqueueAndFollow(
            KeepTalkingAIQueueEntry(contextID: fixture.contexts[0], kind: .prompt, text: "ask first")
        )(fixture.identity)
        var answers: [String] = []
        for await event in events {
            if case .finished(let result) = event { answers.append(try result.get()) }
        }
        #expect(answers == ["done first"])
        #expect(try await fixture.count("ask first") == 1)
        #expect(fixture.runs.isEmpty)
        await fixture.shutdown()
    }

    @Test("a paused run continues later without sending its prompt again")
    func pauseAndContinue() async throws {
        let fixture = try await Fixture()
        await fixture.start()
        try await fixture.ask("first")
        #expect(try await eventually { await fixture.model.started == ["first"] })
        await KeepTalkingAIQueueActuator.pauseQueues()(fixture.identity)
        #expect(try await eventually { fixture.runs.map(\.state) == [.queued] })
        #expect(try await KeepTalkingAIQueueEntry.query(on: fixture.identity.database).first()?.state == .waiting)

        await fixture.model.release("first")
        await fixture.start()
        #expect(try await eventually { fixture.runs.isEmpty })
        #expect(try await fixture.count("ask first") == 1)
        #expect(try await fixture.count("done first") == 1)
        await fixture.shutdown()
    }

    @Test("a parked run lets the next prompt start, and goes on when it's answered")
    func parkedRunGivesUpItsTurn() async throws {
        let fixture = try await Fixture()
        await fixture.start()
        let id = try await fixture.ask("first")
        try await fixture.ask("second")
        #expect(try await eventually { await fixture.model.started == ["first"] })
        let turn = try #require(
            try await KeepTalkingAIQueueEntry.find(id, on: fixture.identity.database)?.agentTurnID)
        let events = await fixture.identity.queues.aiRunner.events(of: id)
        await fixture.identity.queues.aiRunner.park(
            .init(
                agentTurnID: turn, agentStepID: UUID(), contextID: fixture.contexts[0], kind: "open",
                targetNodeID: UUID()),
            in: fixture.identity)
        #expect(try await eventually { await fixture.model.started == ["first", "second"] })
        #expect(fixture.runs.map(\.state) == [.suspended, .running])

        await fixture.identity.queues.aiRunner.resume(agentTurnID: turn, in: fixture.identity)
        #expect(fixture.runs.map(\.state) == [.running, .running])
        await fixture.model.release("first")
        await fixture.model.release("second")
        var seen: [String] = []
        for await event in events {
            switch event {
                case .parked: seen.append("parked")
                case .finished(let result): seen.append(try result.get())
            }
        }
        #expect(seen == ["parked", "done first"])
        #expect(try await eventually { fixture.runs.isEmpty })
        await fixture.shutdown()
    }

    @Test("plain messages go out while a prompt runs or waits, in the order they were sent")
    func messagesDoNotWaitForPrompts() async throws {
        let fixture = try await Fixture()
        await fixture.start()
        try await fixture.ask("first")
        try await fixture.ask("second")
        #expect(try await eventually { await fixture.model.started == ["first"] })
        for index in 0..<4 { try await fixture.ask("hello \(index)", kind: .message) }
        #expect(
            try await eventually {
                try await KeepTalkingAIQueueEntry.query(on: fixture.identity.database).count() == 2
            })
        let sent = try await KeepTalkingContextMessage.query(on: fixture.identity.database)
            .sort(\.$timestamp).all().map(\.content).filter { $0.contains("hello") }
        #expect(sent == (0..<4).map { "ask hello \($0)" })
        #expect(fixture.runs.map(\.state) == [.running, .queued])
        #expect(await fixture.model.started == ["first"])

        await fixture.model.release("first")
        #expect(try await eventually { await fixture.model.started.contains("second") })
        await fixture.model.release("second")
        await fixture.shutdown()
    }

    @Test("a skill call cancelled before its turn never runs")
    func cancelledBeforeItsTurn() async throws {
        let gate = KeepTalkingSerialGate()
        let key = UUID()
        let ran = NIOLockedValueBox(false)
        let first = Task {
            try await gate.run(for: key, cancellable: true) { try await Task.sleep(for: .seconds(30)) }
        }
        try await Task.sleep(for: .milliseconds(50))
        let second = Task { try await gate.run(for: key, cancellable: true) { ran.withLockedValue { $0 = true } } }
        try await Task.sleep(for: .milliseconds(50))
        second.cancel()
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: CancellationError.self) { try await second.value }
        #expect(ran.withLockedValue { !$0 })
    }
}
