import FluentKit
import Foundation

/// A message this device sent that its room hasn't taken yet. The message
/// itself is in `kt_context_messages`; deleting this row doesn't delete it.
public final class KeepTalkingOutboxEntry: KeepTalkingQueueEntry, @unchecked Sendable {
    public static let schema = "kt_outbox_entries"

    @ID(key: .id)
    public var id: UUID?

    @Parent(key: "context")
    public var context: KeepTalkingContext

    @Parent(key: "context_message")
    public var contextMessage: KeepTalkingContextMessage

    @Field(key: "state")
    public var state: KeepTalkingQueueState

    @OptionalField(key: "error_message")
    public var errorMessage: String?

    @Field(key: "created_at")
    public var createdAt: Date

    @OptionalField(key: "started_at")
    public var startedAt: Date?

    @Field(key: "updated_at")
    public var updatedAt: Date

    public init() {}

    init(
        id: UUID = UUID.v7(),
        contextMessage: KeepTalkingContextMessage,
        context: KeepTalkingContext,
        state: KeepTalkingQueueState = .waiting,
        createdAt: Date = Date()
    ) throws {
        self.id = id
        self.$contextMessage.id = try contextMessage.requireID()
        self.$context.id = try context.requireID()
        self.state = state
        self.createdAt = createdAt
        updatedAt = createdAt
    }

    public struct Snapshot: Sendable, Equatable, Identifiable {
        public let id: UUID
        public let contextID: UUID
        public let messageID: UUID
        public let state: KeepTalkingQueueState
        public let createdAt: Date
    }

    public var snapshot: Snapshot? {
        id.map {
            Snapshot(
                id: $0,
                contextID: $context.id,
                messageID: $contextMessage.id,
                state: state,
                createdAt: createdAt
            )
        }
    }

    public static var stateField:
        KeyPath<KeepTalkingOutboxEntry, FieldProperty<KeepTalkingOutboxEntry, KeepTalkingQueueState>>
    {
        \.$state
    }
    public static var updatedAtField: KeyPath<KeepTalkingOutboxEntry, FieldProperty<KeepTalkingOutboxEntry, Date>> {
        \.$updatedAt
    }
    public static var createdAtField: KeyPath<KeepTalkingOutboxEntry, FieldProperty<KeepTalkingOutboxEntry, Date>> {
        \.$createdAt
    }
    public static func signal(in queues: KeepTalkingQueues) -> KeepTalkingStoredStateSignal<[Snapshot]> {
        queues.outbox
    }
}
