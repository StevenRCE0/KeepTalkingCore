import FluentKit

public struct KeepTalkingDiscardableActuator<Context, T> {
    let body: KeepTalkingActuator<Context, T>

    @discardableResult @inline(__always)
    public nonisolated(nonsending) func callAsFunction(_ context: Context) async throws -> T {
        try await body(context)
    }
}

public struct KeepTalkingDiscardableSynchronousActuator<Context, T> {
    let body: (Context) -> T

    @discardableResult @inline(__always)
    public func callAsFunction(_ context: Context) -> T {
        body(context)
    }
}

@discardableResult
public nonisolated(nonsending) func withKeepTalkingClient<T>(
    _ client: KeepTalkingClient,
    lane: KeepTalkingDatabaseLane? = nil,
    _ actuator: KeepTalkingDiscardableActuator<KeepTalkingClient, T>
) async throws -> T {
    try await withKeepTalkingClient(client, lane: lane, actuator.body)
}

@discardableResult
public nonisolated(nonsending) func withDatabase<T>(
    _ database: any Database,
    lane: KeepTalkingDatabaseLane? = nil,
    _ actuator: KeepTalkingDiscardableActuator<any Database, T>
) async throws -> T {
    try await withDatabase(database, lane: lane, actuator.body)
}
