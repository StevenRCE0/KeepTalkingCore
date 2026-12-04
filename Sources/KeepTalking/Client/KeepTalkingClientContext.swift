import FluentKit
import Foundation

@dynamicMemberLookup
public struct KeepTalkingClientContext: Sendable {
    public let client: KeepTalkingClient

    public init(_ client: KeepTalkingClient) {
        self.client = client
    }

    public subscript<T>(dynamicMember keyPath: KeyPath<KeepTalkingClient, T>) -> T {
        client[keyPath: keyPath]
    }

    public var database: any Database {
        client.localStore.database
    }
}

extension KeepTalkingClient {
    public var context: KeepTalkingClientContext {
        KeepTalkingClientContext(self)
    }
}

public typealias KeepTalkingClientActuator<T> = nonisolated(nonsending) (KeepTalkingClientContext) async throws -> T
public typealias KeepTalkingClientSyncActuator<T> = (KeepTalkingClientContext) throws -> T
public typealias KeepTalkingDatabaseActuator<T> = nonisolated(nonsending) (any Database) async throws -> T

@discardableResult
public nonisolated(nonsending) func withKeepTalkingClient<T>(
    _ context: KeepTalkingClientContext,
    lane: KeepTalkingDatabaseLane? = nil,
    _ body: KeepTalkingClientActuator<T>
) async rethrows -> T {
    guard let lane else { return try await body(context) }

    return try await withDatabaseLane(lane) { try await body(context) }
}

@discardableResult
public func withKeepTalkingClient<T>(
    _ context: KeepTalkingClientContext,
    _ body: KeepTalkingClientSyncActuator<T>
) rethrows -> T {
    try body(context)
}
