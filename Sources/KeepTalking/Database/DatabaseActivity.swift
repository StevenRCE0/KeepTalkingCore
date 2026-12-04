import FluentKit
import NIOConcurrencyHelpers
import NIOCore
import SQLKit

/// Tracks whether any database operation holds an active permit across the process,
/// so hosts (especially iOS) can guard shared SQLite locks against suspension (`0xdead10cc`).
public enum KeepTalkingDatabaseActivity {
    private struct State: Sendable {
        var inFlight = 0
        var observer: (@Sendable () -> Void)?
    }

    private static let state = NIOLockedValueBox(State())

    public static var isBusy: Bool {
        state.withLockedValue { $0.inFlight > 0 }
    }

    /// Installs `observer`, called synchronously when `isBusy` transitions.
    public static func observe(_ observer: (@Sendable () -> Void)?) {
        state.withLockedValue { $0.observer = observer }
    }

    static func begin() {
        let observer = state.withLockedValue { state in
            state.inFlight += 1
            return state.inFlight == 1 ? state.observer : nil
        }
        observer?()
    }

    static func end() {
        let observer = state.withLockedValue { state -> (@Sendable () -> Void)? in
            guard state.inFlight > 0 else {
                assertionFailure("KeepTalkingDatabaseActivity.end() called with inFlight == 0")
                return nil
            }
            state.inFlight -= 1
            return state.inFlight == 0 ? state.observer : nil
        }
        observer?()
    }
}

/// Thin `Database` + `SQLDatabase` wrapper that admits operations through `DatabaseGate`
/// and reports active work to ``KeepTalkingDatabaseActivity``.
struct ActivityReportingDatabase: Database, SQLDatabase {
    let base: any Database & SQLDatabase
    let gate: DatabaseGate

    // MARK: Database

    var context: DatabaseContext { base.context }
    var inTransaction: Bool { base.inTransaction }

    func execute(
        query: DatabaseQuery,
        onOutput: @escaping @Sendable (any DatabaseOutput) -> Void
    ) -> EventLoopFuture<Void> {
        gated(isWrite: Self.isWrite(query.action)) { base.execute(query: query, onOutput: onOutput) }
    }

    func execute(schema: DatabaseSchema) -> EventLoopFuture<Void> {
        gated(isWrite: true) { base.execute(schema: schema) }
    }

    func execute(enum: DatabaseEnum) -> EventLoopFuture<Void> {
        gated(isWrite: true) { base.execute(enum: `enum`) }
    }

    func transaction<T: Sendable>(
        _ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>
    ) -> EventLoopFuture<T> {
        gated(isWrite: true) { base.transaction(holdingPermit(closure)) }
    }

    func withConnection<T: Sendable>(
        _ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>
    ) -> EventLoopFuture<T> {
        gated(isWrite: true) { base.withConnection(holdingPermit(closure)) }
    }

    private func holdingPermit<T>(
        _ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>
    ) -> @Sendable (any Database) -> EventLoopFuture<T> {
        { [gate] database in
            gate.withHeldPermit(isWrite: true) { closure(database) }
        }
    }

    // MARK: SQLDatabase

    var dialect: any SQLDialect { base.dialect }
    var version: (any SQLDatabaseReportedVersion)? { base.version }
    var queryLogLevel: Logger.Level? { base.queryLogLevel }

    func execute(
        sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> Void
    ) -> EventLoopFuture<Void> {
        gated(isWrite: !(query is SQLSelect)) { base.execute(sql: query, onRow) }
    }

    func execute(
        sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> Void
    ) async throws {
        try await gated(isWrite: !(query is SQLSelect)) { try await base.execute(sql: query, onRow) }
    }

    func withSession<R>(
        _ closure: @escaping @Sendable (any SQLDatabase) async throws -> R
    ) async throws -> R {
        try await gated(isWrite: true) { try await base.withSession(closure) }
    }

    // MARK: - Gating

    private static func isWrite(_ action: DatabaseQuery.Action) -> Bool {
        switch action {
            case .read, .aggregate: false
            case .create, .update, .delete, .custom: true
        }
    }

    private func gated<T: Sendable>(
        isWrite: Bool,
        _ operation: @escaping @Sendable () -> EventLoopFuture<T>
    ) -> EventLoopFuture<T> {
        if gate.hasPermit(forWrite: isWrite) {
            return operation()
        }
        let lane = KeepTalkingDatabaseLane.current
        if let permit = gate.tryAcquire(lane: lane, isWrite: isWrite) {
            return gate.withHeldPermit(isWrite: isWrite) { operation() }
                .always { _ in gate.release(permit) }
        }
        return base.eventLoop.makeFutureWithTask {
            let permit = await gate.acquire(lane: lane, isWrite: isWrite)
            defer { gate.release(permit) }
            return try await gate.withHeldPermit(isWrite: isWrite) {
                try await operation().get()
            }
        }
    }

    private func gated<T>(
        isWrite: Bool,
        _ operation: () async throws -> T
    ) async throws -> T {
        if gate.hasPermit(forWrite: isWrite) {
            return try await operation()
        }
        let permit = await gate.acquire(lane: .current, isWrite: isWrite)
        defer { gate.release(permit) }
        return try await gate.withHeldPermit(isWrite: isWrite) {
            try await operation()
        }
    }
}
