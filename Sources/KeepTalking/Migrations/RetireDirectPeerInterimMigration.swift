import FluentKit
import Foundation
import SQLKit

struct RetireDirectPeerInterimMigration: AsyncMigration {
    private final class LeftContext: Model, @unchecked Sendable {
        static let schema = "kt_left_contexts"

        @ID(key: .id)
        var id: UUID?

        @Field(key: "context_id")
        var contextID: UUID

        @Field(key: "left_at")
        var leftAt: Date

        init() {}
    }

    private static let unknownWriter = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    private static let tables = ["kt_left_contexts", "kt_peer_endpoints"]
    private static let migrations = [
        "KeepTalkingSDK.CreateKeepTalkingLeftContextTombstonesMigration",
        "KeepTalkingSDK.CreateKeepTalkingPeerEndpointsMigration",
    ]

    func prepare(on database: any Database) async throws {
        try await database.transaction { db in
            guard let sql = db as? any SQLDatabase else {
                throw KeepTalkingStoreError.notSQL
            }
            if try await sql.raw(
                "SELECT name FROM sqlite_master WHERE type = 'table' AND name = \(bind: LeftContext.schema)"
            ).first() != nil {
                for left in try await LeftContext.query(on: db).all() {
                    try await Self.recordLeave(left, on: db)
                }
            }
            for table in Self.tables {
                try await sql.raw("DROP TABLE IF EXISTS \(ident: table)").run()
            }
            for name in Self.migrations {
                try await sql.raw("DELETE FROM _fluent_migrations WHERE name = \(bind: name)").run()
            }
        }
    }

    func revert(on database: any Database) async throws {}

    private static func recordLeave(_ left: LeftContext, on database: any Database) async throws {
        let body = KeepTalkingDirectTransactionBody.contextMembership(contextID: left.contextID, member: false)
        guard try await KeepTalkingContext.find(left.contextID, on: database) == nil,
            try await KeepTalkingDirectTransaction.query(on: database)
                .filter(\.$subject == body.subject)
                .first() == nil
        else { return }
        try await KeepTalkingDirectTransaction(
            body: body,
            versionCounter: KeepTalkingRegisterVersion.hybridCounter(at: left.leftAt),
            versionWriter: unknownWriter,
            appliedAt: left.leftAt
        ).create(on: database)
    }
}
