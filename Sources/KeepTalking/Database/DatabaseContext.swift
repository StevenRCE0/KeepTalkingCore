import FluentKit
import Foundation

/// Urgency lane for a database operation so background sync or scans never
/// starve interactive UI queries.
public enum KeepTalkingDatabaseLane: Int, Sendable, CaseIterable, Comparable, CustomStringConvertible {
    /// Something on screen is waiting: a page, a lookup, a user's write.
    case interactive = 0
    /// Refreshes driven by signals, polls and timers.
    case utility = 1
    /// Sync, reconciliation, reclamation — nothing waits on it.
    case background = 2

    @TaskLocal static var explicit: KeepTalkingDatabaseLane?

    public init(priority: TaskPriority) {
        if priority >= .userInitiated {
            self = .interactive
        } else if priority <= .background {
            self = .background
        } else {
            self = .utility
        }
    }

    public static var current: Self {
        explicit ?? Self(priority: Task.currentPriority)
    }

    public var taskPriority: TaskPriority {
        switch self {
            case .interactive: .userInitiated
            case .utility: .utility
            case .background: .background
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String {
        switch self {
            case .interactive: "interactive"
            case .utility: "utility"
            case .background: "background"
        }
    }
}

public nonisolated(nonsending) func withDatabase<T>(
    _ database: any Database,
    lane: KeepTalkingDatabaseLane? = nil,
    _ body: KeepTalkingDatabaseActuator<T>
) async throws -> T {
    guard let lane else { return try await body(database) }

    return try await withDatabaseLane(lane) { try await body(database) }
}

/// Runs `body` inside a transaction on `database`, handing it the transaction's handle.
public func withTransaction<T: Sendable>(
    on database: any Database,
    lane: KeepTalkingDatabaseLane? = nil,
    _ body: @escaping @Sendable (any Database) async throws -> T
) async throws -> T {
    let run: @Sendable () async throws -> T = {
        try await database.transaction { transaction in try await body(transaction) }
    }
    guard let lane else { return try await run() }

    return try await withDatabaseLane(lane, run)
}

/// Runs `body` with every database operation it issues on `lane`.
public nonisolated(nonsending) func withDatabaseLane<T>(
    _ lane: KeepTalkingDatabaseLane,
    _ body: nonisolated(nonsending) () async throws -> T
) async rethrows -> T {
    try await KeepTalkingDatabaseLane.$explicit.withValue(lane, operation: body)
}

extension KeepTalkingLocalStore {
    public func withTransaction<T: Sendable>(
        lane: KeepTalkingDatabaseLane? = nil,
        _ body: @escaping @Sendable (any Database) async throws -> T
    ) async throws -> T {
        try await KeepTalkingSDK.withTransaction(on: database, lane: lane, body)
    }
}

extension KeepTalkingClient {
    public func withTransaction<T: Sendable>(
        lane: KeepTalkingDatabaseLane? = nil,
        _ body: @escaping @Sendable (any Database) async throws -> T
    ) async throws -> T {
        try await KeepTalkingSDK.withTransaction(on: localStore.database, lane: lane, body)
    }
}
