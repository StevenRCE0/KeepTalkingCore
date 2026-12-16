import AIProxy
import FluentKit
import Foundation

/// A message or prompt this person sent, waiting its turn in its conversation.
public final class KeepTalkingAIQueueEntry: KeepTalkingQueueEntry, @unchecked Sendable {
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

    @OptionalField(key: "started_at")
    public var startedAt: Date?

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
        guard kind != .message || state == .failed, state != .finished, let id else { return nil }
        let runState: KeepTalkingAgentRunSnapshot.State =
            switch state {
                case .waiting, .waitingForApproval, .interrupted: .queued
                case .running, .finished: .running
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

    public static var stateField:
        KeyPath<KeepTalkingAIQueueEntry, FieldProperty<KeepTalkingAIQueueEntry, KeepTalkingQueueState>>
    {
        \.$state
    }
    public static var updatedAtField: KeyPath<KeepTalkingAIQueueEntry, FieldProperty<KeepTalkingAIQueueEntry, Date>> {
        \.$updatedAt
    }
    public static var createdAtField: KeyPath<KeepTalkingAIQueueEntry, FieldProperty<KeepTalkingAIQueueEntry, Date>> {
        \.$createdAt
    }
    public static func signal(
        in queues: KeepTalkingQueues
    ) -> KeepTalkingStoredStateSignal<[KeepTalkingAgentRunSnapshot]> {
        queues.ai
    }
}
