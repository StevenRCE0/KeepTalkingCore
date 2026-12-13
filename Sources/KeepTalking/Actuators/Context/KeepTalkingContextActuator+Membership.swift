import FluentKit
import Foundation

extension KeepTalkingContextActuator {
    @discardableResult
    @KeepTalkingOperation(.public)
    private static func recordContextCreation(
        _ database: any Database,
        contextID: UUID,
        named name: String? = nil,
        updatedAt: Date? = nil,
        by writer: UUID
    ) async throws -> [KeepTalkingDirectTransactionDTO] {
        try await database.transaction { db in
            _ = try await createContext(contextID: contextID, named: name, updatedAt: updatedAt)(db)
            var rows = [
                try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
                    .contextMembership(contextID: contextID, member: true),
                    by: writer
                )(db)
            ]
            if let name = KeepTalkingMapping.normalizeOptional(name) {
                rows.append(
                    try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
                        .contextName(contextID: contextID, name: name),
                        by: writer
                    )(db)
                )
            }
            return rows
        }
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func recordContextRename(
        _ database: any Database,
        _ contextID: UUID,
        to name: String?,
        by writer: UUID,
        blobStore: KeepTalkingBlobStore? = nil
    ) async throws -> KeepTalkingDirectTransactionDTO {
        try await database.transaction { db in
            _ = try await requireContext(contextID)(db)
            try await KeepTalkingNodesActuator.setAlias(
                name,
                for: .context(contextID),
                blobStore: blobStore
            )(db)
            return try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
                .contextName(contextID: contextID, name: KeepTalkingMapping.normalizeOptional(name)),
                by: writer
            )(db)
        }
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func recordContextLeave(
        _ database: any Database,
        _ contextID: UUID,
        by writer: UUID
    ) async throws -> KeepTalkingDirectTransactionDTO {
        try await database.transaction { db in
            try await deleteContextData(db, contextID)
            return try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
                .contextMembership(contextID: contextID, member: false),
                by: writer
            )(db)
        }
    }

    @discardableResult
    @KeepTalkingOperation(.public)
    private static func applyContextJoin(
        _ database: any Database,
        _ join: KeepTalkingOwnedContextJoin
    ) async throws -> Bool {
        try await database.transaction { db in
            let contextID = join.contextID
            let joined = KeepTalkingDirectTransactionBody.contextMembership(contextID: contextID, member: true)
            guard let membership = try await currentRow(db, joined), membership.body == joined else {
                return false
            }
            let nameRow = try await currentRow(db, .contextName(contextID: contextID, name: nil))
            var name = join.name
            if case .contextName(_, let synced) = nameRow?.body { name = synced }
            var created = false
            if try await KeepTalkingContext.find(contextID, on: db) == nil {
                do {
                    _ = try await createContext(contextID: contextID, named: name, updatedAt: join.updatedAt)(db)
                    created = true
                } catch KeepTalkingClientError.contextAlreadyExists(_) {}
            }
            try await markApplied(db, membership)
            if created, let nameRow { try await markApplied(db, nameRow) }
            return created
        }
    }

    @KeepTalkingOperation(.public)
    private static func applyContextLeave(
        _ database: any Database,
        _ contextID: UUID
    ) async throws {
        try await database.transaction { db in
            try await deleteContextData(db, contextID)
            if let membership = try await currentRow(db, .contextMembership(contextID: contextID, member: false)),
                membership.body == .contextMembership(contextID: contextID, member: false)
            {
                try await markApplied(db, membership)
            }
        }
    }

    @KeepTalkingOperation
    private static func applyContextName(
        _ database: any Database,
        _ transaction: KeepTalkingDirectTransactionDTO
    ) async throws -> Bool {
        guard case .contextName(let contextID, let name) = transaction.body else { return false }
        return try await database.transaction { db in
            guard try await KeepTalkingContext.find(contextID, on: db) != nil,
                let row = try await currentRow(db, transaction.body),
                row.version == transaction.version
            else { return false }
            try await KeepTalkingNodesActuator.setAlias(name, for: .context(contextID))(db)
            try await markApplied(db, row)
            return true
        }
    }

    private static func deleteContextData(_ database: any Database, _ contextID: UUID) async throws {
        try await KeepTalkingVoiceTranscriptLine.query(on: database)
            .filter(\.$contextID == contextID)
            .delete()
        try await KeepTalkingContext.find(contextID, on: database)?.delete(on: database)
    }

    private static func currentRow(
        _ database: any Database,
        _ body: KeepTalkingDirectTransactionBody
    ) async throws -> KeepTalkingDirectTransaction? {
        try await KeepTalkingDirectTransaction.query(on: database)
            .filter(\.$subject == body.subject)
            .first()
    }

    private static func markApplied(
        _ database: any Database,
        _ row: KeepTalkingDirectTransaction
    ) async throws {
        guard row.appliedAt == nil else { return }
        row.appliedAt = .now
        try await row.save(on: database)
    }
}
