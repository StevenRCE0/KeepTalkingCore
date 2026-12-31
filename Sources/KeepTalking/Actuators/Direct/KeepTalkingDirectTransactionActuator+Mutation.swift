import FluentKit
import Foundation

extension KeepTalkingDirectTransactionActuator {
    /// Changes the stored model a transaction is about, unless a newer one for
    /// the same subject has arrived. False when nothing changed.
    @KeepTalkingOperation
    private static func applyDirectTransaction(
        _ database: any Database,
        _ transaction: KeepTalkingDirectTransactionDTO,
        to nodeID: UUID
    ) async throws -> Bool {
        try await database.transaction { db in
            let row = try await KeepTalkingDirectTransaction.query(on: db)
                .filter(\.$subject == transaction.subject)
                .first()
            guard row?.version == transaction.version, try await mutate(db, with: transaction.body, of: nodeID)
            else { return false }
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
        of nodeID: UUID
    ) async throws -> Bool {
        switch body {
            case .contextName(let contextID, let name):
                guard try await KeepTalkingContext.find(contextID, on: database) != nil else { return false }
                try await KeepTalkingNodesActuator.setAlias(name, for: .context(contextID))(database)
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
            case .contextMembership:
                return false
        }
        return true
    }
}
