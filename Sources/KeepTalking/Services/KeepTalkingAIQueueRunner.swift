import AIProxy
import FluentKit
import Foundation

/// What the AI queue needs from the app.
public struct KeepTalkingAIQueueHost: Sendable {
    /// Returns once the app may start work.
    public let waitUntilActive: @Sendable () async -> Void
    /// The conversation's client, connected.
    public let client: @Sendable (_ contextID: UUID) async throws -> KeepTalkingClient
    public let configuration:
        @Sendable (_ contextID: UUID, _ selection: Data?, _ effort: AIReasoning.Effort?) async throws ->
            KeepTalkingAgentConfiguration
    /// A run added to the conversation.
    public let messagesChanged: @Sendable (_ contextID: UUID) async -> Void

    public init(
        waitUntilActive: @escaping @Sendable () async -> Void,
        client: @escaping @Sendable (_ contextID: UUID) async throws -> KeepTalkingClient,
        configuration:
            @escaping @Sendable (_ contextID: UUID, _ selection: Data?, _ effort: AIReasoning.Effort?) async throws ->
            KeepTalkingAgentConfiguration,
        messagesChanged: @escaping @Sendable (_ contextID: UUID) async -> Void
    ) {
        self.waitUntilActive = waitUntilActive
        self.client = client
        self.configuration = configuration
        self.messagesChanged = messagesChanged
    }
}

public enum KeepTalkingAIQueueEvent: Sendable {
    /// Waiting on another device; the run goes on when it answers.
    case parked(KeepTalkingAgentTurnSuspension)
    case finished(Result<String, any Error>)
}

/// Runs the AI queue: one row at a time per conversation, oldest first. Only
/// running tasks live here; everything else is in the rows.
actor KeepTalkingAIQueueRunner {
    private struct Run {
        let contextID: UUID
        let agentTurnID: UUID
        let task: Task<String, any Error>
        var isCancelledByPerson = false
    }

    private var host: KeepTalkingAIQueueHost?
    private var isPaused = false
    private var hasRecovered = false
    /// The row holding each conversation's turn. A parked row gives it up.
    private var turns: [UUID: UUID] = [:]
    private var runs: [UUID: Run] = [:]
    private var observers: [UUID: [AsyncStream<KeepTalkingAIQueueEvent>.Continuation]] = [:]
    private var working = 0
    private let createdAt = Date()

    var isIdle: Bool { working == 0 }

    func start(_ host: KeepTalkingAIQueueHost, in kt: any KeepTalkingOperationContext) async {
        self.host = host
        isPaused = false
        if !hasRecovered {
            hasRecovered = true
            try? await KeepTalkingQueueActuator.recover(
                KeepTalkingAIQueueEntry.self, from: [.running, .parked], to: .interrupted)(kt)
            try? await KeepTalkingQueueActuator.recover(
                KeepTalkingOutboxEntry.self, from: [.running], to: .waiting)(kt)
            try? await KeepTalkingQueueActuator.clear(
                KeepTalkingExecutionQueueEntry.self,
                in: Set(KeepTalkingQueueState.allCases).subtracting([.finished]), updatedBefore: createdAt)(kt)
            await KeepTalkingExecutionQueueActuator.clearEnded()(kt)
        }
        await startWaiting(in: kt)
    }

    /// Stops every run where it is; `start` continues them.
    func pause() {
        isPaused = true
        for run in runs.values { run.task.cancel() }
    }

    func events(of id: UUID) -> AsyncStream<KeepTalkingAIQueueEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: KeepTalkingAIQueueEvent.self)
        observers[id, default: []].append(continuation)
        return stream
    }

    func startWaiting(in kt: any KeepTalkingOperationContext) async {
        guard host != nil, !isPaused else { return }
        let rows =
            (try? await KeepTalkingAIQueueEntry.query(on: kt.database)
                .filter(\.$state ~~ [.waiting, .interrupted])
                .sort(\.$createdAt, .ascending)
                .all()) ?? []
        for row in rows {
            guard let id = row.id, turns[row.$context.id] == nil else { continue }
            turns[row.$context.id] = id
            working += 1
            Task {
                await begin(id, in: row.$context.id, kt)
                working -= 1
            }
        }
    }

    private func begin(_ id: UUID, in contextID: UUID, _ kt: any KeepTalkingOperationContext) async {
        await host?.waitUntilActive()
        guard let host, !isPaused,
            let entry = try? await KeepTalkingQueueActuator.move(
                id, of: KeepTalkingAIQueueEntry.self, from: [.waiting, .interrupted], to: .running
            )(kt)
        else {
            await endTurn(of: id, in: contextID, kt)
            return
        }
        let task = Task { try await Self.execute(entry, host: host, kt) }
        runs[id] = Run(contextID: contextID, agentTurnID: entry.agentTurnID, task: task)
        // A pause can land while the row was being claimed.
        if isPaused { task.cancel() }
        let result = await task.result
        await settle(id, result, kt)
        await host.messagesChanged(contextID)
    }

    private func settle(_ id: UUID, _ result: Result<String, any Error>, _ kt: any KeepTalkingOperationContext) async {
        guard let run = runs.removeValue(forKey: id) else { return }
        switch result {
            case .success:
                await finish(id, kt)
            case .failure(is CancellationError) where isPaused && !run.isCancelledByPerson:
                _ = try? await KeepTalkingQueueActuator.move(
                    id, of: KeepTalkingAIQueueEntry.self, from: [.running, .parked], to: .interrupted)(kt)
            case .failure(is CancellationError):
                await finish(id, kt)
            case .failure(let error):
                let message = error.localizedDescription
                _ = try? await KeepTalkingQueueActuator.move(
                    id, of: KeepTalkingAIQueueEntry.self, from: [.running, .parked], to: .failed
                ) { $0.errorMessage = message }(kt)
        }
        publish(.finished(result), for: id)
        for observer in observers.removeValue(forKey: id) ?? [] { observer.finish() }
        await endTurn(of: id, in: run.contextID, kt)
    }

    private func finish(_ id: UUID, _ kt: any KeepTalkingOperationContext) async {
        guard
            let entry = try? await KeepTalkingQueueActuator.finish(id, of: KeepTalkingAIQueueEntry.self)(kt)
        else { return }
        for attachment in entry.attachments { try? FileManager.default.removeItem(atPath: attachment.path) }
    }

    private func endTurn(of id: UUID, in contextID: UUID, _ kt: any KeepTalkingOperationContext) async {
        if turns[contextID] == id { turns[contextID] = nil }
        await startWaiting(in: kt)
    }

    // MARK: - Changes from outside

    func cancel(_ id: UUID, in kt: any KeepTalkingOperationContext) async {
        if runs[id] != nil {
            runs[id]?.isCancelledByPerson = true
            runs[id]?.task.cancel()
            return
        }
        await finish(id, kt)
        publish(.finished(.failure(CancellationError())), for: id)
        for observer in observers.removeValue(forKey: id) ?? [] { observer.finish() }
        await startWaiting(in: kt)
    }

    func retry(_ id: UUID, in kt: any KeepTalkingOperationContext) async {
        _ = try? await KeepTalkingQueueActuator.move(
            id, of: KeepTalkingAIQueueEntry.self, from: [.failed], to: .waiting)(kt)
        await startWaiting(in: kt)
    }

    /// The turn waits on another device: its conversation can move on.
    func park(_ suspension: KeepTalkingAgentTurnSuspension, in kt: any KeepTalkingOperationContext) async {
        guard let (id, run) = runs.first(where: { $0.value.agentTurnID == suspension.agentTurnID }) else { return }
        _ = try? await KeepTalkingQueueActuator.move(
            id, of: KeepTalkingAIQueueEntry.self, from: [.running], to: .parked)(kt)
        publish(.parked(suspension), for: id)
        await endTurn(of: id, in: run.contextID, kt)
    }

    func resume(agentTurnID: UUID, in kt: any KeepTalkingOperationContext) async {
        guard let id = runs.first(where: { $0.value.agentTurnID == agentTurnID })?.key else { return }
        _ = try? await KeepTalkingQueueActuator.move(
            id, of: KeepTalkingAIQueueEntry.self, from: [.parked], to: .running)(kt)
    }

    private func publish(_ event: KeepTalkingAIQueueEvent, for id: UUID) {
        for observer in observers[id] ?? [] { observer.yield(event) }
    }

    // MARK: - Running a row

    private static func execute(
        _ entry: KeepTalkingAIQueueEntry, host: KeepTalkingAIQueueHost, _ kt: any KeepTalkingOperationContext
    ) async throws -> String {
        let id = try entry.requireID()
        let contextID = entry.$context.id
        let attachments = entry.attachments.map(\.input)
        guard entry.kind != .message else {
            let client = try await host.client(contextID)
            try await KeepTalkingMessagingActuator.send(
                entry.text, attachments: attachments, in: contextID)(client)
            return ""
        }
        let agent = try await host.configuration(
            contextID, entry.agentSelection, entry.reasoningEffort.flatMap(AIReasoning.Effort.init(rawValue:)))
        let client = try await host.client(contextID)
        return try await KeepTalkingOrchestrationActuator.runDequeuedAIPrompt(
            entry.text,
            attachments: attachments,
            in: contextID,
            agent: agent,
            sendPromptMessage: !entry.promptSent,
            promptType: entry.kind == .transcriptPrompt ? .transcript(source: .realtime) : .message,
            agentTurnID: entry.agentTurnID,
            onPromptMessageSent: {
                try? await KeepTalkingQueueActuator.update(id, of: KeepTalkingAIQueueEntry.self) {
                    $0.promptSent = true
                }(kt)
                await host.messagesChanged(contextID)
            },
            checkpoint: entry.checkpoint.flatMap { try? JSONDecoder().decode(AIAgentCheckpoint.self, from: $0) },
            onCheckpoint: { checkpoint in
                let data = try JSONEncoder().encode(checkpoint)
                try await KeepTalkingQueueActuator.update(id, of: KeepTalkingAIQueueEntry.self) {
                    $0.checkpoint = data
                }(kt)
            }
        )(client)
    }
}
