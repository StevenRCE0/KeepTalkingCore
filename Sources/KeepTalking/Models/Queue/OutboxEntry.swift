import FluentKit
import Foundation

/// A message this device sent that its room hasn't taken yet. The message
/// itself is in `kt_context_messages`; deleting this row doesn't delete it.
final class KeepTalkingOutboxEntry: Model, @unchecked Sendable {
    static let schema = "kt_outbox_entries"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "context")
    var context: KeepTalkingContext

    @Parent(key: "context_message")
    var contextMessage: KeepTalkingContextMessage

    @Field(key: "created_at")
    var createdAt: Date

    init() {}

    init(contextMessage: KeepTalkingContextMessage, context: KeepTalkingContext) throws {
        id = UUID.v7()
        $contextMessage.id = try contextMessage.requireID()
        $context.id = try context.requireID()
        createdAt = Date()
    }
}
