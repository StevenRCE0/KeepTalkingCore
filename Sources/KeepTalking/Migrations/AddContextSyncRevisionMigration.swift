import FluentKit
import SQLKit

/// Counts every change a sync summary depends on. Triggers do it, so a bulk
/// delete or a write from the notification extension counts too.
struct AddContextSyncRevisionMigration: AsyncMigration {
    private static let children = ["kt_context_messages", "kt_context_attachments"]

    func prepare(on database: any Database) async throws {
        try await database.schema(KeepTalkingContext.schema).field("sync_revision", .int).update()
        guard let sql = database as? any SQLDatabase else { return }
        for table in Self.children {
            for (event, row) in [("INSERT", "NEW"), ("UPDATE", "NEW"), ("DELETE", "OLD")] {
                try await sql.raw(
                    """
                    CREATE TRIGGER \(ident: Self.trigger(table, event)) AFTER \(unsafeRaw: event) ON \(ident: table)
                    BEGIN
                        UPDATE kt_contexts SET sync_revision = COALESCE(sync_revision, 0) + 1
                        WHERE id = \(unsafeRaw: row).context;
                    END
                    """
                ).run()
            }
        }
        try await sql.raw(
            """
            CREATE TRIGGER kt_contexts_deleted_messages_sync_revision
            AFTER UPDATE OF deleted_messages ON kt_contexts
            BEGIN
                UPDATE kt_contexts SET sync_revision = COALESCE(sync_revision, 0) + 1 WHERE id = NEW.id;
            END
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        if let sql = database as? any SQLDatabase {
            for table in Self.children {
                for event in ["INSERT", "UPDATE", "DELETE"] {
                    try await sql.raw("DROP TRIGGER IF EXISTS \(ident: Self.trigger(table, event))").run()
                }
            }
            try await sql.raw("DROP TRIGGER IF EXISTS kt_contexts_deleted_messages_sync_revision").run()
        }
        try await database.schema(KeepTalkingContext.schema).deleteField("sync_revision").update()
    }

    private static func trigger(_ table: String, _ event: String) -> String {
        "\(table)_\(event.lowercased())_sync_revision"
    }
}
