import FluentKit
import Foundation
import SQLKit

struct RetireTrustInvitationsMigration: AsyncMigration {
    private final class TrustInvitation: Model, @unchecked Sendable {
        static let schema = "kt_trust_invitations"

        @ID(key: .id)
        var id: UUID?

        @Field(key: "context")
        var contextID: UUID

        @Field(key: "recipient_node_id")
        var recipientNodeID: UUID

        @Field(key: "direction")
        var direction: String

        @Field(key: "status")
        var status: String

        init() {}
    }

    func prepare(on database: any Database) async throws {
        try await database.transaction { db in
            guard let sql = db as? any SQLDatabase else {
                throw KeepTalkingStoreError.notSQL
            }
            if try await sql.raw(
                "SELECT name FROM sqlite_master WHERE type = 'table' AND name = \(bind: TrustInvitation.schema)"
            ).first() != nil {
                for invitation in try await TrustInvitation.query(on: db).all()
                where invitation.direction == "outgoing" && invitation.status == "pending" {
                    guard
                        try await KeepTalkingPeerIntent.query(on: db)
                            .filter(\.$context.$id == invitation.contextID)
                            .filter(\.$nodeID == invitation.recipientNodeID)
                            .first() == nil
                    else { continue }
                    try await KeepTalkingPeerIntent(
                        contextID: invitation.contextID,
                        nodeID: invitation.recipientNodeID
                    ).create(on: db)
                }
                try await sql.raw("DROP TABLE \(ident: TrustInvitation.schema)").run()
            }
            try await sql.raw(
                """
                UPDATE \(ident: KeepTalkingNodeRelation.schema) SET "relationship" = '{"pending":{}}' \
                WHERE "relationship" LIKE '{"preTrusted"%'
                """
            ).run()
        }
    }

    func revert(on database: any Database) async throws {
        try await CreateKeepTalkingTrustInvitationsMigration().prepare(on: database)
    }
}
