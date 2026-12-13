import FluentKit

struct CreateKeepTalkingDirectTransactionsMigration: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema(KeepTalkingDirectTransaction.schema)
            .id()
            .field("subject", .string, .required)
            .field("body", .json, .required)
            .field("version_counter", .int64, .required)
            .field("version_writer", .uuid, .required)
            .field("applied_at", .datetime)
            .field("created_at", .datetime)
            .field("updated_at", .datetime)
            .unique(on: "subject")
            .create()
    }

    func revert(on database: any Database) async throws {
        try await database.schema(KeepTalkingDirectTransaction.schema).delete()
    }
}
