import FluentKit
import Foundation
import SQLKit
import Testing

@testable import KeepTalkingSDK

struct RetireTrustInvitationsMigrationTests {
    @Test("old trust invitations stored as plain strings become peer intents, then the table goes")
    func plainStringRowsMigrate() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let sql = try #require(store.database as? any SQLDatabase)
        let context = UUID()
        let pendingRecipient = UUID()
        try await KeepTalkingContext(id: context).save(on: store.database)
        try await sql.raw(
            """
            CREATE TABLE kt_trust_invitations (id UUID PRIMARY KEY, context UUID NOT NULL, inviter_node_id UUID NOT NULL, \
            recipient_node_id UUID NOT NULL, direction JSON NOT NULL, status JSON NOT NULL, created_at DATETIME NOT NULL, \
            updated_at DATETIME NOT NULL, resolved_at DATETIME, last_error TEXT)
            """
        ).run()
        for (recipient, direction, status) in [
            (pendingRecipient, "outgoing", "pending"),
            (UUID(), "incoming", "pending"),
            (UUID(), "outgoing", "declined"),
        ] {
            try await sql.raw(
                """
                INSERT INTO kt_trust_invitations VALUES (\(bind: UUID()), \(bind: context), \(bind: UUID()), \
                \(bind: recipient), \(bind: direction), \(bind: status), \(bind: Date()), \(bind: Date()), NULL, NULL)
                """
            ).run()
        }

        try await RetireTrustInvitationsMigration().prepare(on: store.database)

        let intents = try await KeepTalkingPeerIntent.query(on: store.database).all()
        #expect(intents.map(\.nodeID) == [pendingRecipient])
        #expect(
            try await sql.raw("SELECT name FROM sqlite_master WHERE name = 'kt_trust_invitations'").first() == nil
        )
        await store.shutdown()
    }
}
