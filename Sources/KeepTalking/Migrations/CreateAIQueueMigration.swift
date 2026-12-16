import FluentKit

struct CreateAIQueueMigration: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema(KeepTalkingAIQueueEntry.schema)
            .id()
            .field(
                "context", .uuid, .required,
                .references(KeepTalkingContext.schema, "id", onDelete: .cascade)
            )
            .field("kind", .string, .required)
            .field("state", .string, .required)
            .field("text", .string, .required)
            .field("attachments", .json, .required)
            .field("reasoning_effort", .string)
            .field("agent_selection", .data)
            .field("agent_turn", .uuid, .required)
            .field("prompt_sent", .bool, .required)
            .field("checkpoint", .data)
            .field("error_message", .string)
            .field("created_at", .datetime, .required)
            .field("started_at", .datetime)
            .field("updated_at", .datetime, .required)
            .create()
    }

    func revert(on database: any Database) async throws {
        try await database.schema(KeepTalkingAIQueueEntry.schema).delete()
    }
}
