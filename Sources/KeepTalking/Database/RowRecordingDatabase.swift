import FluentKit
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import SQLKit

/// Reports the rows each Fluent write touches, a transaction's together once it commits. Writes made as raw SQL are
/// not seen.
struct RowRecordingDatabase: Database, SQLDatabase {
    let base: any Database & SQLDatabase
    let record: @Sendable (KeepTalkingRowChanges) -> Void

    var context: DatabaseContext { base.context }
    var inTransaction: Bool { base.inTransaction }

    func execute(
        query: DatabaseQuery,
        onOutput: @escaping @Sendable (any DatabaseOutput) -> Void
    ) -> EventLoopFuture<Void> {
        let result = base.execute(query: query, onOutput: onOutput)
        guard let changes = query.rowChanges else { return result }
        return result.map { record(changes) }
    }

    func execute(schema: DatabaseSchema) -> EventLoopFuture<Void> { base.execute(schema: schema) }

    func execute(enum: DatabaseEnum) -> EventLoopFuture<Void> { base.execute(enum: `enum`) }

    func transaction<T: Sendable>(
        _ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>
    ) -> EventLoopFuture<T> {
        guard !inTransaction else { return base.transaction(recording(closure, with: record)) }
        let written = NIOLockedValueBox(KeepTalkingRowChanges())
        return base.transaction(
            recording(closure) { changes in written.withLockedValue { $0.merge(changes) } }
        )
        .map { value in
            record(written.withLockedValue { $0 })
            return value
        }
    }

    func withConnection<T: Sendable>(
        _ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>
    ) -> EventLoopFuture<T> {
        base.withConnection(recording(closure, with: record))
    }

    private func recording<T>(
        _ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>,
        with record: @escaping @Sendable (KeepTalkingRowChanges) -> Void
    ) -> @Sendable (any Database) -> EventLoopFuture<T> {
        { database in
            guard let sql = database as? any Database & SQLDatabase else {
                preconditionFailure("A store's connections are SQLDatabases")
            }
            return closure(RowRecordingDatabase(base: sql, record: record))
        }
    }

    var dialect: any SQLDialect { base.dialect }
    var version: (any SQLDatabaseReportedVersion)? { base.version }
    var queryLogLevel: Logger.Level? { base.queryLogLevel }

    func execute(
        sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> Void
    ) -> EventLoopFuture<Void> {
        base.execute(sql: query, onRow)
    }

    func execute(
        sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> Void
    ) async throws {
        try await base.execute(sql: query, onRow)
    }

    func withSession<R>(
        _ closure: @escaping @Sendable (any SQLDatabase) async throws -> R
    ) async throws -> R {
        try await base.withSession(closure)
    }
}

extension KeepTalkingRowChanges {
    mutating func merge(_ other: Self) {
        for (table, change) in other.tables { insert(change, in: table) }
        deletedFrom.formUnion(other.deletedFrom)
    }
}

extension DatabaseQuery {
    var rowChanges: KeepTalkingRowChanges? {
        var changes = KeepTalkingRowChanges()
        switch action {
            case .read, .aggregate:
                return nil
            case .create:
                changes.insert(writtenRows ?? .all, in: schema)
            case .update:
                changes.insert((filteredRows ?? .all).union(writtenRows ?? .rows([])), in: schema)
            case .delete:
                changes.insert(filteredRows ?? .all, in: schema)
                changes.deletedFrom = [schema]
            case .custom:
                changes.insert(.all, in: schema)
        }
        return changes
    }

    private var writtenRows: KeepTalkingRowChange? {
        var rows: Set<UUID> = []
        for value in input {
            guard case .dictionary(let fields) = value, let id = fields[.id]?.uuids?.first else { return nil }
            rows.insert(id)
        }
        return .rows(rows)
    }

    private var filteredRows: KeepTalkingRowChange? {
        for case .value(let field, let method, let value) in filters where field.isID(of: schema) {
            switch method {
                case .equality(inverse: false), .subset(inverse: false):
                    if let ids = value.uuids { return .rows(Set(ids)) }
                default:
                    continue
            }
        }
        return nil
    }
}

extension DatabaseQuery.Field {
    fileprivate func isID(of table: String) -> Bool {
        switch self {
            case .path(let path, let schema), .extendedPath(let path, let schema, _):
                path == [.id] && schema == table
            case .custom:
                false
        }
    }
}

extension DatabaseQuery.Value {
    fileprivate var uuids: [UUID]? {
        switch self {
            case .bind(let value):
                return (value as? UUID).map { [$0] }
            case .array(let values):
                let ids = values.compactMap(\.uuids).flatMap(\.self)
                return ids.count == values.count ? ids : nil
            default:
                return nil
        }
    }
}
