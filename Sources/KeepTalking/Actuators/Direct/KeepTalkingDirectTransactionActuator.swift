import FluentKit
import Foundation

public enum KeepTalkingDirectTransactionActuator {
    @discardableResult
    @KeepTalkingOperation
    private static func writeDirectTransaction(
        _ database: any Database,
        _ body: KeepTalkingDirectTransactionBody,
        by writer: UUID,
        at date: Date = .now
    ) async throws -> KeepTalkingDirectTransactionDTO {
        try await database.transaction { db in
            let maximum = try await KeepTalkingDirectTransaction.query(on: db)
                .max(\.$versionCounter)
            let counter = KeepTalkingRegisterVersion.hybridCounter(after: maximum, at: date)
            if let existing = try await KeepTalkingDirectTransaction.query(on: db)
                .filter(\.$subject == body.subject)
                .first()
            {
                existing.body = body
                existing.versionCounter = counter
                existing.versionWriter = writer
                existing.appliedAt = date
                try await existing.save(on: db)
                return KeepTalkingDirectTransactionDTO(existing)
            }
            let row = KeepTalkingDirectTransaction(
                body: body,
                versionCounter: counter,
                versionWriter: writer,
                appliedAt: date
            )
            try await row.create(on: db)
            return KeepTalkingDirectTransactionDTO(row)
        }
    }

    @discardableResult
    @KeepTalkingOperation
    private static func seedDirectTransaction(
        _ database: any Database,
        _ body: KeepTalkingDirectTransactionBody,
        by writer: UUID
    ) async throws -> KeepTalkingDirectTransactionDTO? {
        try await database.transaction { db in
            guard
                try await KeepTalkingDirectTransaction.query(on: db)
                    .filter(\.$subject == body.subject)
                    .first() == nil
            else { return nil }
            let row = KeepTalkingDirectTransaction(
                body: body,
                versionCounter: 0,
                versionWriter: writer,
                appliedAt: .now
            )
            try await row.create(on: db)
            return KeepTalkingDirectTransactionDTO(row)
        }
    }

    @discardableResult
    @KeepTalkingOperation
    private static func mergeDirectTransactions(
        _ database: any Database,
        _ incoming: [KeepTalkingDirectTransactionDTO]
    ) async throws -> [KeepTalkingDirectTransactionDTO] {
        let newest = Dictionary(incoming.map { ($0.subject, $0) }) { lhs, rhs in
            lhs.version < rhs.version ? rhs : lhs
        }
        guard !newest.isEmpty else { return [] }
        return try await database.transaction { db in
            let local = Dictionary(
                try await KeepTalkingDirectTransaction.query(on: db)
                    .filter(\.$subject ~~ Array(newest.keys))
                    .all()
                    .map { ($0.subject, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            var adopted: [KeepTalkingDirectTransactionDTO] = []
            for transaction in newest.values.sorted(by: { $0.version < $1.version }) {
                if let row = local[transaction.subject] {
                    guard transaction.version > row.version else { continue }
                    row.body = transaction.body
                    row.versionCounter = transaction.versionCounter
                    row.versionWriter = transaction.versionWriter
                    row.appliedAt = transaction.body.isPreference ? .now : nil
                    try await row.save(on: db)
                } else {
                    try await KeepTalkingDirectTransaction(
                        body: transaction.body,
                        versionCounter: transaction.versionCounter,
                        versionWriter: transaction.versionWriter,
                        appliedAt: transaction.body.isPreference ? .now : nil
                    ).create(on: db)
                }
                adopted.append(transaction)
            }
            return adopted
        }
    }

    @KeepTalkingOperation
    private static func markDirectTransactionApplied(
        _ database: any Database,
        _ transaction: KeepTalkingDirectTransactionDTO,
        at date: Date = .now
    ) async throws {
        try await KeepTalkingDirectTransaction.query(on: database)
            .filter(\.$subject == transaction.subject)
            .filter(\.$versionCounter == transaction.versionCounter)
            .filter(\.$versionWriter == transaction.versionWriter)
            .set(\.$appliedAt, to: date)
            .update()
    }

    @KeepTalkingOperation
    private static func directTransactions(
        _ database: any Database
    ) async throws -> [KeepTalkingDirectTransactionDTO] {
        try await KeepTalkingDirectTransaction.query(on: database)
            .sort(\.$subject)
            .all()
            .map(KeepTalkingDirectTransactionDTO.init)
    }

    @KeepTalkingOperation
    private static func unappliedDirectTransactions(
        _ database: any Database
    ) async throws -> [KeepTalkingDirectTransactionDTO] {
        try await KeepTalkingDirectTransaction.query(on: database)
            .filter(\.$appliedAt == nil)
            .sort(\.$versionCounter)
            .all()
            .map(KeepTalkingDirectTransactionDTO.init)
    }
}
