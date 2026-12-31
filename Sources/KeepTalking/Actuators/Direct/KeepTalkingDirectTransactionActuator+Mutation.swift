import FluentKit
import Foundation

extension KeepTalkingDirectTransactionActuator {
    /// Changes the stored model a transaction is about, unless a newer one for
    /// the same subject has arrived. False when nothing changed.
    @KeepTalkingOperation
    private static func applyDirectTransaction(
        _ database: any Database,
        _ transaction: KeepTalkingDirectTransactionDTO,
        to nodeID: UUID,
        blobStore: KeepTalkingBlobStore? = nil
    ) async throws -> Bool {
        try await database.transaction { db in
            let row = try await KeepTalkingDirectTransaction.query(on: db)
                .filter(\.$subject == transaction.subject)
                .first()
            guard row?.version == transaction.version else { return false }
            // This device's own alias is what it tells other people, so only it changes that.
            if case .alias(let change) = transaction.body, change.target == .node(nodeID) {
                try await markDirectTransactionApplied(transaction)(db)
                return false
            }
            guard try await mutate(db, with: transaction.body, of: nodeID, blobStore: blobStore) else { return false }
            try await markDirectTransactionApplied(transaction)(db)
            return true
        }
    }

    /// Makes a change on this device, together with the transaction that shares it.
    @KeepTalkingOperation
    private static func commitDirectTransaction(
        _ database: any Database,
        _ body: KeepTalkingDirectTransactionBody,
        by nodeID: UUID
    ) async throws -> KeepTalkingDirectTransactionDTO {
        try await database.transaction { db in
            _ = try await mutate(db, with: body, of: nodeID)
            return try await writeDirectTransaction(body, by: nodeID)(db)
        }
    }

    private static func mutate(
        _ database: any Database,
        with body: KeepTalkingDirectTransactionBody,
        of nodeID: UUID,
        blobStore: KeepTalkingBlobStore? = nil
    ) async throws -> Bool {
        switch body {
            case .contextName(let contextID, let name):
                guard try await KeepTalkingContext.find(contextID, on: database) != nil else { return false }
                try await KeepTalkingNodesActuator.setAlias(
                    name, for: .context(contextID), blobStore: blobStore)(database)
            case .preference(let change):
                let preferences = try await KeepTalkingPreferences.firstOrCreate(
                    on: database,
                    matching: { $0.filter(\.$id == nodeID) },
                    create: { KeepTalkingPreferences(nodeID: nodeID) }
                )
                var notifications = preferences.notifications ?? .init()
                notifications.apply(change)
                preferences.notifications = notifications
                try await preferences.save(on: database)
            case .alias(let change):
                return try await KeepTalkingNodesActuator.applyAliasChange(
                    change, to: nodeID, blobStore: blobStore)(database)
            case .contextMembership:
                return false
        }
        return true
    }
}
