import FluentKit

struct CreateKeepTalkingPeerIntentsMigration: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema(KeepTalkingPeerIntent.schema)
            .id()
            .field("context", .uuid, .required, .references(KeepTalkingContext.schema, "id", onDelete: .cascade))
            .field("node", .uuid, .required)
            .field("created_at", .datetime)
            .unique(on: "context", "node")
            .create()
    }

    func revert(on database: any Database) async throws {
        try await database.schema(KeepTalkingPeerIntent.schema).delete()
    }
}
