import FluentKit

struct CreateKeepTalkingPreferencesMigration: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema(KeepTalkingPreferences.schema)
            .field("node", .uuid, .identifier(auto: false))
            .field("notifications", .json, .required)
            .create()
    }

    func revert(on database: any Database) async throws {
        try await database.schema(KeepTalkingPreferences.schema).delete()
    }
}
