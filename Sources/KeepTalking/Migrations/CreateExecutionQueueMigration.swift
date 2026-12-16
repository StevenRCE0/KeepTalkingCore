import FluentKit

struct CreateExecutionQueueMigration: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema(KeepTalkingExecutionQueueEntry.schema)
            .id()
            .field("context", .uuid, .required)
            .field("action", .uuid, .required)
            .field("caller", .uuid, .required)
            .field("target", .uuid, .required)
            .field("state", .string, .required)
            .field("error_message", .string)
            .field("created_at", .datetime, .required)
            .field("started_at", .datetime)
            .field("updated_at", .datetime, .required)
            .create()
    }

    func revert(on database: any Database) async throws {
        try await database.schema(KeepTalkingExecutionQueueEntry.schema).delete()
    }
}
