import FluentKit
import Foundation

struct AddOutboxQueueStateMigration: AsyncMigration {
    func prepare(on database: any Database) async throws {
        for (name, type) in [
            ("state", DatabaseSchema.DataType.string), ("error_message", .string),
            ("started_at", .datetime), ("updated_at", .datetime),
        ] {
            try await database.schema(KeepTalkingOutboxEntry.schema).field(.init(stringLiteral: name), type).update()
        }
        try await KeepTalkingOutboxEntry.query(on: database)
            .set(\.$state, to: .waiting)
            .set(\.$updatedAt, to: Date())
            .update()
    }

    func revert(on database: any Database) async throws {
        for name in ["state", "error_message", "started_at", "updated_at"] {
            try await database.schema(KeepTalkingOutboxEntry.schema).deleteField(.init(stringLiteral: name)).update()
        }
    }
}
