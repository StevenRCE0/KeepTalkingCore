import FluentKit
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import SQLKit

/// `FluentManager` manages Fluent databases, migrations, and lifecycle resources.
public final class FluentManager: Sendable {
    /// The process's own threads, however many stores are open.
    private let eventLoopGroup = MultiThreadedEventLoopGroup.singleton
    let gate: DatabaseGate
    private let migrationLogLevelBox: NIOLockedValueBox<Logger.Level>
    private let logger: Logger

    public let databases: Databases

    public let migrations: Migrations

    public var migrationLogLevel: Logger.Level {
        get { self.migrationLogLevelBox.withLockedValue { $0 } }
        set { self.migrationLogLevelBox.withLockedValue { $0 = newValue } }
    }

    public init(
        logger: Logger = Logger(label: "FluentManager"),
        migrationLogLevel: Logger.Level = .info
    ) {
        self.gate = DatabaseGate(
            connections: eventLoopGroup.makeIterator().reduce(0) { count, _ in count + 1 }
        )
        self.logger = logger
        self.databases = Databases(threadPool: .singleton, on: eventLoopGroup)
        self.migrations = Migrations()
        self.migrationLogLevelBox = .init(migrationLogLevel)
    }

    /// Resolves a database connection by identifier, reporting its work to
    /// ``KeepTalkingDatabaseActivity``.
    public func db(_ id: DatabaseID? = nil, logger: Logger = .init(label: "Fluent")) -> any Database {
        guard
            let db = self.databases.database(
                id,
                logger: logger,
                on: self.eventLoopGroup.any(),
            )
        else {
            fatalError("No database configured for \(id?.string ?? "default")")
        }
        // The SDK only configures SQLite, whose Fluent database is an
        // `SQLDatabase`. The wrapper must be one too — see its doc comment.
        guard let sqlDatabase = db as? any Database & SQLDatabase else {
            fatalError("Database \(id?.string ?? "default") is not an SQLDatabase")
        }
        return ActivityReportingDatabase(base: sqlDatabase, gate: gate)
    }

    /// Runs pending forward migrations without prompting.
    public func autoMigrate() async throws {
        // The migrator resolves its own databases, bypassing `db()`.
        KeepTalkingDatabaseActivity.begin()
        defer { KeepTalkingDatabaseActivity.end() }
        let migrator = Migrator(
            databases: self.databases,
            migrations: self.migrations,
            logger: Logger(label: "Fluent.Migrator"),
            on: self.eventLoopGroup.any(),
            migrationLogLevel: self.migrationLogLevelBox.withLockedValue { $0 }
        )
        try await migrator.setupIfNeeded().flatMap {
            migrator.prepareBatch()
        }.get()
    }

    /// Reverts all applied migration batches without prompting.
    public func autoRevert() async throws {
        KeepTalkingDatabaseActivity.begin()
        defer { KeepTalkingDatabaseActivity.end() }
        let migrator = Migrator(
            databases: self.databases,
            migrations: self.migrations,
            logger: Logger(label: "Fluent.Migrator"),
            on: self.eventLoopGroup.any(),
            migrationLogLevel: self.migrationLogLevelBox.withLockedValue { $0 }
        )
        try await migrator.setupIfNeeded().flatMap {
            migrator.revertAllBatches()
        }.get()
    }

    public func shutdown() async {
        await databases.shutdownAsync()
    }

    public func shutdown() {
        databases.shutdown()
    }
}
