import Foundation
import NIOConcurrencyHelpers

/// Durable progress for one queued agent run. `messages` contains only the
/// model/tool transcript produced after the original prompt, keeping restore
/// independent from the context and system prompt rebuilt at launch.
public struct AIAgentCheckpoint: Codable, Sendable, Equatable {
    public var messages: [AIMessage]
    public var completedTurnCount: Int
    public var completedToolCallIndexes: [Int]
    public var hasActiveToolTurn: Bool
    public var latestAssistantText: String
    public var isComplete: Bool
    /// Set once a call was refused: the run gets one last reply.
    public var refusal: KeepTalkingActionCallRefusal?

    public init(
        messages: [AIMessage] = [],
        completedTurnCount: Int = 0,
        completedToolCallIndexes: [Int] = [],
        hasActiveToolTurn: Bool = false,
        latestAssistantText: String = "",
        isComplete: Bool = false,
        refusal: KeepTalkingActionCallRefusal? = nil
    ) {
        self.messages = messages
        self.completedTurnCount = completedTurnCount
        self.completedToolCallIndexes = completedToolCallIndexes
        self.hasActiveToolTurn = hasActiveToolTurn
        self.latestAssistantText = latestAssistantText
        self.isComplete = isComplete
        self.refusal = refusal
    }

    /// False for the checkpoints that follow a reply: one per tool call, and one when they're all done.
    var isReply: Bool { isComplete || hasActiveToolTurn && completedToolCallIndexes.isEmpty }
}

public struct AIOrchestrator: Sendable {
    public typealias ToolCall = AIToolCall
    public typealias Message = AIMessage
    /// Runs the model's tool calls inside a connector's own loop and returns
    /// the `.tool` messages the model should see, one per call. Passed to the
    /// turn runner only when the connector `executesToolsNatively`.
    public typealias NativeToolExecutor =
        @Sendable ([ToolCall]) async throws -> [Message]

    public typealias TurnRunner =
        @Sendable (
            [Message],
            [KeepTalkingActionToolDefinition],
            String,
            AIToolChoice?,
            AIStage,
            AITurnConfiguration?,
            NativeToolExecutor?
        ) async throws -> AITurnResult
    public typealias AssistantMessageBuilder =
        @Sendable (AITurnResult) -> Message?
    public struct ToolExecution: Sendable {
        public let toolCall: ToolCall
        public let messages: [Message]
        /// Nil for a tool that isn't an action call.
        public let outcome: KeepTalkingActionCallOutcome?

        public init(
            toolCall: ToolCall,
            messages: [Message],
            outcome: KeepTalkingActionCallOutcome? = nil
        ) {
            self.toolCall = toolCall
            self.messages = messages
            self.outcome = outcome
        }
    }
    public typealias ToolExecutor = @Sendable ([ToolCall]) async throws -> [ToolExecution]
    public typealias ToolTranscriptAdapter =
        @Sendable ([ToolExecution]) async throws -> [Message]
    /// Publishes a message into the conversation. The third element names the
    /// SPEAKER: nil is this assistant itself, a name is a collaborating agent
    /// (an ACP sub-agent narrating its own work) speaking as itself. One
    /// publisher for both, so the turn and context it lands in are identical.
    public typealias AssistantPublisher =
        @Sendable ((String, KeepTalkingContextMessage.MessageType, String?)) async throws ->
        Void

    /// Extended publisher that also carries the agent turn ID.
    public typealias AgentTurnPublisher =
        @Sendable (String, KeepTalkingContextMessage.MessageType, UUID) async throws ->
        Void
    public typealias ToolNameResolver = @Sendable (ToolCall) -> String

    /// Publishes a tool-hint row along with the call's parameters **in the
    /// clear**.
    ///
    /// The orchestrator holds no key material, so it can't seal them itself; the
    /// host takes the plaintext and seals it onto the row before that row is
    /// persisted and replicated to the context. Hosts that don't supply one get
    /// the default, which publishes the row with no parameters at all — never a
    /// row carrying them unsealed.
    public typealias ToolHintPublisher =
        @Sendable (String, KeepTalkingContextMessage.MessageType, [String: String]?)
        async throws -> Void

    /// The orchestrator filters tool-result messages out of the executor output
    /// so they can be passed to the connector's optional `toolExecutor`. With
    /// the KT-native `AIMessage` IR, "tool result" simply means `role == .tool`.

    /// Rich context returned by `ToolHintResolver`; carries optional action metadata
    /// for population into `MessageType.intermediate`.
    public struct ToolHintContext: Sendable {
        public let hint: IntermediateMessageHints
        public let targetNodeID: UUID?
        public let actionID: UUID?
        public let actionName: String?
        public let parameters: [String: String]?

        public init(
            hint: IntermediateMessageHints,
            targetNodeID: UUID? = nil,
            actionID: UUID? = nil,
            actionName: String? = nil,
            parameters: [String: String]? = nil
        ) {
            self.hint = hint
            self.targetNodeID = targetNodeID
            self.actionID = actionID
            self.actionName = actionName
            self.parameters = parameters
        }
    }

    public typealias ToolHintResolver = @Sendable (ToolCall, AIStage) -> ToolHintContext?

    public struct ACTAgent: Sendable {
        public typealias CanHandle = @Sendable (ToolCall) -> Bool
        /// Gets the delegating agent's messages so far, to size what it is handed.
        public typealias Executor =
            @Sendable ([ToolCall], [Message]) async throws -> [ToolExecution]

        public let canHandle: CanHandle
        public let execute: Executor

        public init(
            canHandle: @escaping CanHandle,
            execute: @escaping Executor
        ) {
            self.canHandle = canHandle
            self.execute = execute
        }
    }

    public struct Configuration: Sendable {
        public let maxTurns: Int
        public let maxToolRetries: Int

        public init(
            maxTurns: Int = 32,
            maxToolRetries: Int = 2
        ) {
            self.maxTurns = maxTurns
            self.maxToolRetries = maxToolRetries
        }
    }

    /// Called when a tool-execution batch fails and a retry is about to be attempted.
    /// Receives `(attempt, maxAttempts, error)` so callers can surface progress in the UI.
    public typealias ToolRetryObserver = @Sendable (Int, Int, any Error) async -> Void

    public struct Dependencies: Sendable {
        public let aiConnector: any AIConnector
        public let turnRunner: TurnRunner
        public let assistantMessageBuilder: AssistantMessageBuilder
        public let toolExecutor: ToolExecutor
        public let toolTranscriptAdapter: ToolTranscriptAdapter
        public let assistantPublisher: AssistantPublisher
        public let toolHintPublisher: ToolHintPublisher
        public let toolNameResolver: ToolNameResolver
        public let toolHintResolver: ToolHintResolver
        public let actAgent: ACTAgent?
        public let toolRetryObserver: ToolRetryObserver?

        public init(
            aiConnector: any AIConnector,
            turnRunner: TurnRunner? = nil,
            assistantMessageBuilder: @escaping AssistantMessageBuilder,
            toolExecutor: @escaping ToolExecutor,
            toolTranscriptAdapter: @escaping ToolTranscriptAdapter = { _ in [] },
            actAgent: ACTAgent? = nil,
            assistantPublisher: @escaping AssistantPublisher,
            toolHintPublisher: ToolHintPublisher? = nil,
            toolNameResolver: @escaping ToolNameResolver = { $0.name },
            toolHintResolver: @escaping ToolHintResolver = { _, _ in .init(hint: .toolUse) },
            toolRetryObserver: ToolRetryObserver? = nil
        ) {
            self.aiConnector = aiConnector
            self.turnRunner =
                turnRunner
                ?? { messages, tools, model, toolChoice, stage, configuration, nativeExecutor in
                    return try await aiConnector.completeTurn(
                        messages: messages,
                        tools: tools,
                        model: model,
                        toolChoice: toolChoice,
                        stage: stage,
                        configuration: configuration,
                        toolExecutor: nativeExecutor
                    )
                }
            self.assistantMessageBuilder = assistantMessageBuilder
            self.toolExecutor = toolExecutor
            self.toolTranscriptAdapter = toolTranscriptAdapter
            self.actAgent = actAgent
            self.assistantPublisher = assistantPublisher
            // No host sealer ⇒ publish the row bare rather than in the clear.
            self.toolHintPublisher =
                toolHintPublisher
                ?? { name, type, _ in
                    try await assistantPublisher((name, type, nil))
                }
            self.toolNameResolver = toolNameResolver
            self.toolHintResolver = toolHintResolver
            self.toolRetryObserver = toolRetryObserver
        }
    }

    private let dependencies: Dependencies
    private let configuration: Configuration

    public init(
        dependencies: Dependencies,
        configuration: Configuration = .init()
    ) {
        self.dependencies = dependencies
        self.configuration = configuration
    }

    public func run(
        messages: [Message],
        tools initialTools: [KeepTalkingActionToolDefinition],
        model: String,
        toolChoice: AIToolChoice = .auto,
        turnConfiguration: AITurnConfiguration? = nil,
        checkpoint restoredCheckpoint: AIAgentCheckpoint? = nil,
        onCheckpoint: ((AIAgentCheckpoint) async throws -> Void)? = nil
    ) async throws -> String {
        var checkpoint = restoredCheckpoint ?? AIAgentCheckpoint()
        var transcript = messages + checkpoint.messages

        if checkpoint.isComplete {
            return checkpoint.latestAssistantText
        }

        if checkpoint.hasActiveToolTurn,
            let pendingAssistant = checkpoint.messages.last(where: {
                $0.role == .assistant && !$0.toolCalls.isEmpty
            })
        {
            try await executePendingToolCalls(
                pendingAssistant.toolCalls,
                transcript: &transcript,
                checkpoint: &checkpoint,
                onCheckpoint: onCheckpoint
            )
            checkpoint.completedTurnCount += 1
            checkpoint.completedToolCallIndexes = []
            checkpoint.hasActiveToolTurn = false
            try await onCheckpoint?(checkpoint)
        }

        while !checkpoint.isComplete,
            checkpoint.completedTurnCount < configuration.maxTurns || checkpoint.refusal != nil
        {
            try Task.checkCancellation()
            let isLastReply = checkpoint.refusal != nil

            let nativeExecutions = NIOLockedValueBox<[ToolExecution]>([])
            var nativeExecutor: NativeToolExecutor? = nil
            if dependencies.aiConnector.capabilities.executesToolsNatively {
                nativeExecutor = { [self, transcript] (calls: [ToolCall]) async throws -> [Message] in
                    try Task.checkCancellation()
                    try await publishToolHint(for: calls)
                    let executions = try await Self.executeUntilRefused(
                        calls,
                        after: nativeExecutions.withLockedValue { $0.refusal }
                    ) { [transcript] in
                        let earlier = nativeExecutions.withLockedValue { $0.flatMap(\.messages) }
                        return try await executeWithRetry($0, after: transcript + earlier)
                    }
                    nativeExecutions.withLockedValue { $0.append(contentsOf: executions) }
                    return executions.flatMap(\.messages).filter { $0.role == .tool }
                }
            }

            // The tools stay listed so the cached prefix holds; the choice forbids them.
            let turn = try await dependencies.turnRunner(
                isLastReply ? transcript + [.system(Self.lastReplyInstruction)] : transcript,
                initialTools,
                model,
                isLastReply ? AIToolChoice.none : toolChoice,
                .execution,
                turnConfiguration,
                isLastReply ? nil : nativeExecutor
            )

            if turn.toolsExecutedNatively {
                let executions = nativeExecutions.withLockedValue { $0 }
                if let assistantMessage = dependencies.assistantMessageBuilder(turn) {
                    transcript.append(assistantMessage)
                    checkpoint.messages.append(assistantMessage)
                }
                let adapted = try await dependencies.toolTranscriptAdapter(executions)
                let toolMessages = executions.flatMap(\.messages) + adapted
                transcript.append(contentsOf: toolMessages)
                checkpoint.messages.append(contentsOf: toolMessages)
                if let thinking = turn.thinking?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !thinking.isEmpty
                {
                    try await dependencies.assistantPublisher((thinking, .thinking, nil))
                }
                if let assistantText = turn.assistantText?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !assistantText.isEmpty
                {
                    checkpoint.latestAssistantText = assistantText
                    try Task.checkCancellation()
                    try await dependencies.assistantPublisher((assistantText, .message, nil))
                }
                checkpoint.completedTurnCount += 1
                checkpoint.isComplete = true
                try await onCheckpoint?(checkpoint)
                break
            }

            // Publish reasoning content first (if surfaced by the connector) so
            // the UI can render the model's thinking before the answer lands.
            if let thinking = turn.thinking?.trimmingCharacters(in: .whitespacesAndNewlines),
                !thinking.isEmpty
            {
                try Task.checkCancellation()
                try await dependencies.assistantPublisher(
                    (thinking, .thinking, nil)
                )
            }

            if let assistantMessage =
                dependencies.assistantMessageBuilder(turn)
            {
                transcript.append(assistantMessage)
                checkpoint.messages.append(assistantMessage)
            }

            if let assistantText = turn.assistantText,
                !assistantText.isEmpty
            {
                checkpoint.latestAssistantText = assistantText
            }

            if let assistantText = turn.assistantText?.trimmingCharacters(in: .whitespacesAndNewlines),
                !assistantText.isEmpty
            {
                if checkpoint.latestAssistantText.isEmpty {
                    checkpoint.latestAssistantText = assistantText
                }
                try Task.checkCancellation()
                try await dependencies.assistantPublisher((assistantText, .message, nil))
            }

            guard !isLastReply else {
                checkpoint.completedTurnCount += 1
                checkpoint.isComplete = true
                try await onCheckpoint?(checkpoint)
                break
            }

            for (name, messageType, parameters) in Self.toolHints(
                for: turn,
                stage: .execution,
                toolNameResolver: dependencies.toolNameResolver,
                toolHintResolver: dependencies.toolHintResolver
            ) {
                try Task.checkCancellation()
                try await dependencies.toolHintPublisher(
                    name,
                    messageType,
                    parameters
                )
            }

            guard !turn.toolCalls.isEmpty else {
                checkpoint.completedTurnCount += 1
                checkpoint.isComplete = true
                try await onCheckpoint?(checkpoint)
                break
            }

            checkpoint.completedToolCallIndexes = []
            checkpoint.hasActiveToolTurn = true
            try await onCheckpoint?(checkpoint)
            try await executePendingToolCalls(
                turn.toolCalls,
                transcript: &transcript,
                checkpoint: &checkpoint,
                onCheckpoint: onCheckpoint
            )
            checkpoint.completedTurnCount += 1
            checkpoint.completedToolCallIndexes = []
            checkpoint.hasActiveToolTurn = false
            try await onCheckpoint?(checkpoint)
        }

        return checkpoint.latestAssistantText
    }

    private func publishToolHint(for toolCalls: [ToolCall]) async throws {
        for (name, messageType, parameters) in Self.toolHints(
            for: toolCalls,
            stage: .execution,
            toolNameResolver: dependencies.toolNameResolver,
            toolHintResolver: dependencies.toolHintResolver
        ) {
            try await dependencies.toolHintPublisher(name, messageType, parameters)
        }
    }

    private func executePendingToolCalls(
        _ toolCalls: [ToolCall],
        transcript: inout [Message],
        checkpoint: inout AIAgentCheckpoint,
        onCheckpoint: ((AIAgentCheckpoint) async throws -> Void)?
    ) async throws {
        let completed = Set(checkpoint.completedToolCallIndexes)
        for (index, toolCall) in toolCalls.enumerated() where !completed.contains(index) {
            try Task.checkCancellation()
            let executions = try await Self.executeUntilRefused(
                [toolCall],
                after: checkpoint.refusal
            ) { [transcript] in try await executeWithRetry($0, after: transcript) }
            let adapted = try await dependencies.toolTranscriptAdapter(executions)
            let newMessages = executions.flatMap(\.messages) + adapted
            transcript.append(contentsOf: newMessages)
            checkpoint.messages.append(contentsOf: newMessages)
            checkpoint.completedToolCallIndexes.append(index)
            checkpoint.refusal = checkpoint.refusal ?? executions.refusal
            try await onCheckpoint?(checkpoint)
        }
    }

    /// Runs `toolCalls` in order. Once one is refused, the rest are answered
    /// without being made.
    static func executeUntilRefused(
        _ toolCalls: [ToolCall],
        after earlier: KeepTalkingActionCallRefusal? = nil,
        _ execute: @Sendable (ToolCall) async throws -> [ToolExecution]
    ) async throws -> [ToolExecution] {
        var refusal = earlier
        var executions: [ToolExecution] = []
        for toolCall in toolCalls {
            if refusal != nil {
                let reply =
                    #"{"ok":false,"error":"not_run","hint":"An earlier call was refused, so no more calls are made."}"#
                executions.append(.init(toolCall: toolCall, messages: [.tool(reply, toolCallID: toolCall.id)]))
                continue
            }
            let made = try await execute(toolCall)
            refusal = made.refusal
            // A pause stops the call too, and that is nobody's refusal.
            if refusal != nil { try Task.checkCancellation() }
            executions += made
        }
        return executions
    }

    static let lastReplyInstruction = """
        An action call in this run was refused, and that is final. This is your last reply, without tools. Tell the user briefly what was refused and why, what you did finish, and what they could do instead. Don't promise to try again.
        """

    private func executeWithRetry(
        _ toolCall: ToolCall,
        after transcript: [Message]
    ) async throws -> [ToolExecution] {
        let retries = max(0, configuration.maxToolRetries)
        for attempt in 1...(retries + 1) {
            try Task.checkCancellation()
            do {
                if let actAgent = dependencies.actAgent, actAgent.canHandle(toolCall) {
                    return try await actAgent.execute([toolCall], transcript)
                }
                return try await dependencies.toolExecutor([toolCall])
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if attempt > retries {
                    throw error
                }
                await dependencies.toolRetryObserver?(attempt, retries, error)
            }
        }
        throw CancellationError()
    }

    /// Builds the tool-hint rows for a turn. Each row is its display name, the
    /// message type with `sealedParameters` still empty, and the parameters in
    /// the clear for the host to seal — see `ToolHintPublisher`.
    static func toolHints(
        for turn: AITurnResult,
        stage: AIStage,
        toolNameResolver: ToolNameResolver,
        toolHintResolver: ToolHintResolver
    ) -> [(String, KeepTalkingContextMessage.MessageType, [String: String]?)] {
        toolHints(
            for: turn.toolCalls,
            stage: stage,
            toolNameResolver: toolNameResolver,
            toolHintResolver: toolHintResolver
        )
    }

    static let rowPerCallHints: Set<IntermediateMessageHints> = [.searchingWeb, .readingWeb, .inspecting]

    static func toolHints(
        for toolCalls: [ToolCall],
        stage: AIStage,
        toolNameResolver: ToolNameResolver,
        toolHintResolver: ToolHintResolver
    ) -> [(String, KeepTalkingContextMessage.MessageType, [String: String]?)] {
        var groups: [[ToolCall]] = []
        var sharedGroupIndex: Int?
        for toolCall in toolCalls {
            if let hint = toolHintResolver(toolCall, stage)?.hint, rowPerCallHints.contains(hint) {
                groups.append([toolCall])
            } else if let sharedGroupIndex {
                groups[sharedGroupIndex].append(toolCall)
            } else {
                sharedGroupIndex = groups.count
                groups.append([toolCall])
            }
        }
        return groups.compactMap {
            toolHint(
                for: $0,
                stage: stage,
                toolNameResolver: toolNameResolver,
                toolHintResolver: toolHintResolver
            )
        }
    }

    static func toolHint(
        for toolCalls: [ToolCall],
        stage: AIStage,
        toolNameResolver: ToolNameResolver,
        toolHintResolver: ToolHintResolver
    ) -> (String, KeepTalkingContextMessage.MessageType, [String: String]?)? {
        guard !toolCalls.isEmpty else {
            return nil
        }
        let toolNames = orderedUniqueToolNames(
            toolCalls.map(toolNameResolver)
        )

        let contexts = toolCalls.compactMap { toolHintResolver($0, stage) }
        guard !contexts.isEmpty else {
            return nil
        }

        let dominantHint: IntermediateMessageHints =
            contexts.allSatisfy({ $0.hint == contexts[0].hint }) ? contexts[0].hint : .toolUse

        let singleContext = contexts.count == 1 ? contexts[0] : nil

        let displayName: String
        if toolNames.count == 1, let name = toolNames.first {
            displayName = name
        } else {
            displayName = toolNames.joined(separator: ", ")
        }

        return (
            displayName,
            .intermediate(
                hint: dominantHint.rawValue,
                targetNodeID: singleContext?.targetNodeID,
                actionID: singleContext?.actionID,
                actionName: singleContext?.actionName,
                sealedParameters: nil
            ),
            singleContext?.parameters
        )
    }

    private static func orderedUniqueToolNames(_ rawNames: [String]) -> [String] {
        var seen: Set<String> = []
        var names: [String] = []
        names.reserveCapacity(rawNames.count)

        for rawName in rawNames {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else {
                continue
            }
            names.append(name)
        }

        return names.isEmpty ? rawNames : names
    }

    /// Parse the structured result text emitted by `SkillManager+ToolCalls.swift`
    /// (`command: ... \nexit_code: N\nstdout: ...\nstderr: ...`) into a flat
    /// parameters dict the chat's intermediate-message renderer can show
    /// behind a chevron. Returns `[:]` for tool results that don't follow this
    /// shape so we don't litter the UI with garbled output panels.
    static func parseScriptResultParameters(_ text: String) -> [String: String] {
        ScriptResultBlockParser.parseParameters(text)
    }

    public enum IntermediateMessageHints: String, Equatable, Sendable {
        case toolUse = "Using tool"
        case reasoning = "Reasoning"
        case thinkingBack = "Thinking back to"
        case searchingWeb = "Searching the web for"
        case readingWeb = "Reading"
        case inspecting = "Inspecting"
        case computing = "Calculating"
    }
}

extension [AIOrchestrator.ToolExecution] {
    var refusal: KeepTalkingActionCallRefusal? {
        lazy.compactMap { $0.outcome?.refusal }.first
    }
}
