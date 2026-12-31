import FluentKit

struct CreateKeepTalkingCallParametersMigration: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema(KeepTalkingCallParameters.schema)
            .field("message", .uuid, .identifier(auto: false))
            .field("parameters", .json, .required)
            .foreignKey("message", references: KeepTalkingContextMessage.schema, "id", onDelete: .cascade)
            .create()
    }

    func revert(on database: any Database) async throws {
        try await database.schema(KeepTalkingCallParameters.schema).delete()
    }
}
