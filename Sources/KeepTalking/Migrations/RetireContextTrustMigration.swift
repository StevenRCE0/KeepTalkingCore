import FluentKit
import Foundation

struct RetireContextTrustMigration: AsyncMigration {
    private enum StoredRelationship: Codable {
        case pending
        case owner
        case trusted([KeepTalkingContext])
        case trustedInAllContext
    }

    private final class StoredRelation: Model, @unchecked Sendable {
        static let schema = KeepTalkingNodeRelation.schema

        @ID(key: .id)
        var id: UUID?

        @Field(key: "to")
        var toID: UUID

        @Field(key: "relationship")
        var relationship: StoredRelationship

        init() {}
    }

    func prepare(on database: any Database) async throws {
        try await database.transaction { db in
            for relation in try await StoredRelation.query(on: db).all() {
                let relationID = try relation.requireID()
                let relationship: KeepTalkingRelationship
                switch relation.relationship {
                    case .pending: relationship = .seen
                    case .owner: relationship = .owner
                    case .trustedInAllContext: relationship = .trusted
                    case .trusted(let contexts):
                        relationship = .trusted
                        try await narrowGrants(of: relationID, to: contexts, on: db)
                }
                try await KeepTalkingNodeRelation.query(on: db)
                    .filter(\.$id == relationID)
                    .set(\.$relationship, to: relationship)
                    .update()
                if relationship.isTrustedOrOwner {
                    try await KeepTalkingPeerIntent.query(on: db).filter(\.$nodeID == relation.toID).delete()
                }
            }
        }
    }

    func revert(on database: any Database) async throws {}

    // Context trust used to limit every grant. Dropping it without narrowing the grants would widen access.
    private func narrowGrants(
        of relationID: UUID,
        to trusted: [KeepTalkingContext],
        on database: any Database
    ) async throws {
        for grant in try await KeepTalkingNodeRelationActionRelation.query(on: database)
            .filter(\.$relation.$id == relationID)
            .all()
        {
            if let approving = narrowed(grant.approvingContext, to: trusted) {
                grant.approvingContext = approving
                try await grant.update(on: database)
            } else {
                try await grant.delete(on: database)
            }
        }
        for grant in try await KeepTalkingNodeRelationAliasRelation.query(on: database)
            .filter(\.$relation.$id == relationID)
            .all()
        {
            if let approving = narrowed(grant.approvingContext, to: trusted) {
                grant.approvingContext = approving
                try await grant.update(on: database)
            } else {
                try await grant.delete(on: database)
            }
        }
    }

    private func narrowed(
        _ approving: KeepTalkingNodeRelationApprovingContext?,
        to trusted: [KeepTalkingContext]
    ) -> KeepTalkingNodeRelationApprovingContext? {
        let contexts: [KeepTalkingContext]
        switch approving {
            case .all: contexts = trusted
            case .contexts(let granted): contexts = granted.filter(trusted.contains)
            case nil: contexts = []
        }
        return contexts.isEmpty ? nil : .contexts(contexts)
    }
}
