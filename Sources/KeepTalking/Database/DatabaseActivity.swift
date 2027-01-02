import FluentKit
import NIOConcurrencyHelpers
import NIOCore
import SQLKit

/// Counts the operations running against the process's stores, and lets a host keep new ones from starting: iOS kills an
/// app it suspends while SQLite holds a file lock (`0xdead10cc`).
public final class KeepTalkingDatabaseActivity: Sendable {
    public enum Event: Sendable, Equatable {
        /// The last running operation ended.
        case idle
        /// An operation waits for ``resume()``.
        case waiting
    }

    private struct State: Sendable {
        var running = 0
        var isPaused = false
        var observer: (@Sendable (Event) -> Void)?
        var resumed: [ObjectIdentifier: @Sendable () -> Void] = [:]
    }

    public static let shared = KeepTalkingDatabaseActivity()

    private let state = NIOLockedValueBox(State())

    public init() {}

    public var isBusy: Bool { state.withLockedValue { $0.running > 0 } }

    /// Installs `observer`, called on whichever thread caused the event. An event can be out of date by the time it
    /// arrives; ``pause()`` tells for certain whether anything still runs.
    public func observe(_ observer: (@Sendable (Event) -> Void)?) {
        state.withLockedValue { $0.observer = observer }
    }

    /// Keeps operations from starting until ``resume()``. Those already running finish, a transaction with all its
    /// queries.
    ///
    /// - Returns: Whether nothing runs. If something does, ``Event/idle`` follows.
    @discardableResult
    public func pause() -> Bool {
        state.withLockedValue { state in
            state.isPaused = true
            return state.running == 0
        }
    }

    /// Like ``pause()``, but does nothing while an operation runs.
    public func pauseIfIdle() -> Bool {
        state.withLockedValue { state in
            guard state.running == 0 else { return false }
            state.isPaused = true
            return true
        }
    }

    public func resume() {
        let resumed = state.withLockedValue { state in
            state.isPaused = false
            return Array(state.resumed.values)
        }
        for handle in resumed { handle() }
    }

    func onResume(of owner: ObjectIdentifier, _ handle: (@Sendable () -> Void)?) {
        state.withLockedValue { $0.resumed[owner] = handle }
    }

    func begin() -> Bool {
        state.withLockedValue { state in
            guard !state.isPaused else { return false }
            state.running += 1
            return true
        }
    }

    func end() {
        let observer = state.withLockedValue { state in
            assert(state.running > 0, "A database operation ended twice")
            state.running -= 1
            return state.running == 0 ? state.observer : nil
        }
        observer?(.idle)
    }

    func reportWaiting() {
        let observer = state.withLockedValue { $0.isPaused ? $0.observer : nil }
        observer?(.waiting)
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
        return try await gate.withPermit(isWrite: isWrite, operation)
    }
}
