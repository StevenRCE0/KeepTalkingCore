import FluentKit
import Foundation

public protocol KeepTalkingOperationContext: Sendable {
    var identity: KeepTalkingIdentity { get }
}

extension KeepTalkingOperationContext {
    public var database: any Database { identity.database }
    public var keychain: any KeepTalkingKeychainStore { identity.keychain }
    public var node: UUID { identity.node }
    public var queues: KeepTalkingQueues { identity.queues }
}

public protocol KeepTalkingConversationContext: KeepTalkingOperationContext {
    var contextID: UUID { get }
    func send(_ envelope: any KeepTalkingEnvelope) throws
}

public protocol KeepTalkingBlobContext: KeepTalkingOperationContext {}

extension KeepTalkingBlobContext {
    public var blobStore: KeepTalkingBlobStore { identity.blobStore }
}

/// For operations that reach the running actions.
public protocol KeepTalkingActionContext: KeepTalkingOperationContext {}

extension KeepTalkingActionContext {
    public var runtime: KeepTalkingActionRuntime { identity.runtime }
}

extension KeepTalkingIdentity: KeepTalkingBlobContext, KeepTalkingActionContext {
    public var identity: KeepTalkingIdentity { self }
}

public typealias KeepTalkingActuator<Context, T> = nonisolated(nonsending) (Context) async throws -> T
public typealias KeepTalkingSynchronousActuator<Context, T> = (Context) throws -> T
public typealias KeepTalkingClientActuator<T> = KeepTalkingActuator<KeepTalkingClient, T>
public typealias KeepTalkingDatabaseActuator<T> = KeepTalkingActuator<any Database, T>

@discardableResult
public nonisolated(nonsending) func withKeepTalkingClient<T>(
    _ client: KeepTalkingClient,
    lane: KeepTalkingDatabaseLane? = nil,
    _ body: KeepTalkingClientActuator<T>
) async rethrows -> T {
    guard let lane else { return try await body(client) }

    return try await withDatabaseLane(lane) { try await body(client) }
}

@discardableResult
public func withKeepTalkingClient<T>(
    _ client: KeepTalkingClient,
    _ body: KeepTalkingSynchronousActuator<KeepTalkingClient, T>
) rethrows -> T {
    try body(client)
}

extension KeepTalkingClient: KeepTalkingConversationContext, KeepTalkingBlobContext, KeepTalkingActionContext {
    public var contextID: UUID { config.contextID }

    public func send(_ envelope: any KeepTalkingEnvelope) throws {
        try connection.send(envelope)
    }
}
