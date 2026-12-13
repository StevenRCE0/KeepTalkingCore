import FluentKit
import SQLKit

struct DeleteOrphanTranscriptLinesMigration: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else {
            throw KeepTalkingStoreError.notSQL
        }
        try await sql.raw(
            """
            DELETE FROM \(ident: KeepTalkingVoiceTranscriptLine.schema) \
            WHERE "context" NOT IN (SELECT "id" FROM \(ident: KeepTalkingContext.schema))
            """
        ).run()
    }

    func revert(on database: any Database) async throws {}
}
