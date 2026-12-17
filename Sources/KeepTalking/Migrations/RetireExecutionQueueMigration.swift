import FluentKit
import SQLKit

struct RetireExecutionQueueMigration: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw KeepTalkingStoreError.notSQL }
        try await sql.raw("DROP TABLE IF EXISTS kt_execution_queue").run()
        try await sql.raw(
            "DELETE FROM _fluent_migrations WHERE name = 'KeepTalkingSDK.CreateExecutionQueueMigration'"
        ).run()
    }

    func revert(on database: any Database) async throws {}
}
