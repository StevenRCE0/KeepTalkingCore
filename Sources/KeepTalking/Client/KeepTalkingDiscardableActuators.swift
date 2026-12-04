import FluentKit

public struct KeepTalkingDiscardableClientActuator<T> {
    let body: KeepTalkingClientActuator<T>

    @discardableResult @inline(__always)
    public nonisolated(nonsending) func callAsFunction(_ kt: KeepTalkingClientContext) async throws -> T {
        try await body(kt)
    }
}

public struct KeepTalkingDiscardableClientSyncActuator<T> {
    let body: (KeepTalkingClientContext) -> T

    @discardableResult @inline(__always)
    public func callAsFunction(_ kt: KeepTalkingClientContext) -> T {
        body(kt)
    }
}

public struct KeepTalkingDiscardableDatabaseActuator<T> {
    let body: KeepTalkingDatabaseActuator<T>

    @discardableResult @inline(__always)
    public nonisolated(nonsending) func callAsFunction(_ database: any Database) async throws -> T {
        try await body(database)
    }
}

@discardableResult
public nonisolated(nonsending) func withKeepTalkingClient<T>(
    _ context: KeepTalkingClientContext,
    lane: KeepTalkingDatabaseLane? = nil,
    _ actuator: KeepTalkingDiscardableClientActuator<T>
) async throws -> T {
    try await withKeepTalkingClient(context, lane: lane, actuator.body)
}

@discardableResult
public nonisolated(nonsending) func withDatabase<T>(
    _ database: any Database,
    lane: KeepTalkingDatabaseLane? = nil,
    _ actuator: KeepTalkingDiscardableDatabaseActuator<T>
) async throws -> T {
    try await withDatabase(database, lane: lane, actuator.body)
}
