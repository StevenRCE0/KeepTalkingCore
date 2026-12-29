import AIProxy
import FluentKit
import Foundation

public enum KeepTalkingQueueState: String, Codable, Sendable {
    case waiting
    case running
    /// Started, and waiting for an answer from elsewhere.
    case parked
    case failed
}

/// A message or prompt this person sent, waiting its turn in its conversation.
/// Only `KeepTalkingQueueActuator` writes the table.
public final class KeepTalkingAIQueueEntry: Model, @unchecked Sendable {
    public static let schema = "kt_ai_queue"

    public enum Kind: String, Codable, Sendable {
        case message
        case prompt
        /// A prompt spoken in a call.
        case transcriptPrompt
    }

    public struct Attachment: Codable, Sendable, Equatable {
        public let path: String
        public let filename: String?
        public let mimeType: String?

        public init(_ input: KeepTalkingLocalAttachmentInput) {
            path = input.sourceURL.path
            filename = input.filename
            mimeType = input.mimeType
        }

        public var input: KeepTalkingLocalAttachmentInput {
            .init(sourceURL: URL(fileURLWithPath: path), filename: filename, mimeType: mimeType)
        }
    }

    @ID(key: .id)
    public var id: UUID?

    @Parent(key: "context")
    public var context: KeepTalkingContext

    @Field(key: "kind")
    public var kind: Kind

    @Field(key: "state")
    public var state: KeepTalkingQueueState

    @Field(key: "text")
    public var text: String

    @Field(key: "attachments")
    public var attachments: [Attachment]

    @OptionalField(key: "reasoning_effort")
    public var reasoningEffort: String?

    /// The host's own record of the models chosen when this was sent.
    @OptionalField(key: "agent_selection")
    public var agentSelection: Data?

    @Field(key: "agent_turn")
    public var agentTurnID: UUID

    @Field(key: "prompt_sent")
    public var promptSent: Bool

    @OptionalField(key: "checkpoint")
    public var checkpoint: Data?

    @OptionalField(key: "error_message")
    public var errorMessage: String?

    @Field(key: "created_at")
    public var createdAt: Date

    @Field(key: "updated_at")
    public var updatedAt: Date

    public init() {}

    public init(
        id: UUID = UUID.v7(),
        contextID: UUID,
        kind: Kind,
        text: String,
        attachments: [KeepTalkingLocalAttachmentInput] = [],
        reasoningEffort: AIReasoning.Effort? = nil,
        agentSelection: Data? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.$context.id = contextID
        self.kind = kind
        state = .waiting
        self.text = text
        self.attachments = attachments.map(Attachment.init)
        self.reasoningEffort = reasoningEffort?.rawValue
        self.agentSelection = agentSelection
        agentTurnID = UUID()
        promptSent = false
        self.createdAt = createdAt
        updatedAt = createdAt
    }

    /// Nil for plain messages, which wait their turn but aren't agent runs. One that failed shows, to be retried.
    public var snapshot: KeepTalkingAgentRunSnapshot? {
        guard kind != .message || state == .failed, let id else { return nil }
        let runState: KeepTalkingAgentRunSnapshot.State =
            switch state {
                case .waiting: .queued
                case .running: .running
                case .parked: .suspended
                case .failed: .failed(message: errorMessage ?? "")
            }
        return KeepTalkingAgentRunSnapshot(
            id: id,
            contextID: $context.id,
            promptPreview: String(text.prefix(120)),
            createdAt: createdAt,
            state: runState,
            agentTurnID: agentTurnID
        )
    }
}

/// One reply of the model in a run, sent before the tools it calls. A run takes as many as it needs.
public struct KeepTalkingAgentTurnCompletion: Sendable, Equatable {
    public let runID: UUID
    public let contextID: UUID
    public let turnCount: Int
    public let isLast: Bool

    public init(runID: UUID, contextID: UUID, turnCount: Int, isLast: Bool) {
        self.runID = runID
        self.contextID = contextID
        self.turnCount = turnCount
        self.isLast = isLast
    }

    /// Nil for the checkpoints that follow a reply: one per tool call, and one when they're all done.
    init?(runID: UUID, contextID: UUID, repliedAt checkpoint: AIAgentCheckpoint) {
        let isCallingTools = checkpoint.hasActiveToolTurn && checkpoint.completedToolCallIndexes.isEmpty
        guard checkpoint.isComplete || isCallingTools else { return nil }
        self.init(
            runID: runID, contextID: contextID,
            turnCount: checkpoint.completedTurnCount + (isCallingTools ? 1 : 0), isLast: checkpoint.isComplete)
    }
}

public struct KeepTalkingAgentRunSnapshot: Sendable, Identifiable, Equatable {
    public enum State: Sendable, Equatable {
        case queued
        case running
        case suspended
        case failed(message: String)
    }

    public let id: UUID
    public let contextID: UUID
    public let promptPreview: String
    public let createdAt: Date
    public let state: State
    public let agentTurnID: UUID

    public init(
        id: UUID,
        contextID: UUID,
        promptPreview: String,
        createdAt: Date,
        state: State,
        agentTurnID: UUID
    ) {
        self.id = id
        self.contextID = contextID
        self.promptPreview = promptPreview
        self.createdAt = createdAt
        self.state = state
        self.agentTurnID = agentTurnID
    }
}
