import FluentKit
import Foundation
import NIOConcurrencyHelpers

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
    public var actionRuns: KeepTalkingActionRunPool { identity.actionRuns }
    var grantCommits: KeepTalkingSignal<[KeepTalkingGrantCommit]> { identity.grantCommits }
    var localNodeChanges: KeepTalkingSignal<String> { identity.localNodeChanges }
    var agentCoordinator: AgentCoordinator { runtime.agentCoordinator }
    var actionCallCoordinator: ActionCallStateCoordinator { runtime.actionCallCoordinator }
    var mcpManager: MCPManager { runtime.mcpManager }
    var mcpCredentialStore: KeepTalkingMCPCredentialStore { runtime.mcpCredentialStore }
    var acpCredentialStore: KeepTalkingACPCredentialStore { runtime.acpCredentialStore }
    var skillManager: SkillManager { runtime.skillManager }
    var primitiveActionManager: PrimitiveActionManager { runtime.primitiveActionManager }
    var semanticRetrievalActionManager: SemanticRetrievalActionManager { runtime.semanticRetrievalActionManager }
    var filesystemActionManager: FilesystemActionManager { runtime.filesystemActionManager }
    var primitiveRegistry: KeepTalkingPrimitiveRegistry? { runtime.primitiveRegistry }
    var oneTimeBlobOutbox: KeepTalkingOneTimeBlobOutbox { runtime.oneTimeBlobOutbox }
    var oneTimeBlobAssembler: KeepTalkingOneTimeBlobAssembler { runtime.oneTimeBlobAssembler }
    var stagedFileStore: KeepTalkingStagingIOStore { runtime.stagedFileStore }
    #if os(macOS)
    var scopeManager: ScopeManager { runtime.scopeManager }
    var acpManager: ACPManager { runtime.acpManager }
    public var companionLink: KeepTalkingCompanionLink { runtime.companionLink }
    #endif
}

extension KeepTalkingIdentity: KeepTalkingBlobContext, KeepTalkingActionContext {
    public var identity: KeepTalkingIdentity { self }
}

public typealias KeepTalkingActuator<Context, T> = nonisolated(nonsending) (Context) async throws -> T
public typealias KeepTalkingSynchronousActuator<Context, T> = (Context) throws -> T
public typealias KeepTalkingClientActuator<T> = KeepTalkingActuator<KeepTalkingClient, T>
public typealias KeepTalkingDatabaseActuator<T> = KeepTalkingActuator<any Database, T>

@discardableResult
public nonisolated(nonsending) func withKeepTalkingClient<Context, T>(
    _ client: Context,
    lane: KeepTalkingDatabaseLane? = nil,
    _ body: KeepTalkingActuator<Context, T>
) async rethrows -> T {
    guard let lane else { return try await body(client) }

    return try await withDatabaseLane(lane) { try await body(client) }
}

@discardableResult
public func withKeepTalkingClient<Context, T>(
    _ client: Context,
    _ body: KeepTalkingSynchronousActuator<Context, T>
) rethrows -> T {
    try body(client)
}

/// For the blob exchange, in a conversation or over the direct links to the user's other devices.
public protocol KeepTalkingBlobExchangeContext: AnyObject, KeepTalkingConversationContext, KeepTalkingBlobContext {
    var onLog: KeepTalkingClient.LogHandler? { get }

    @discardableResult
    func trackBackgroundTask(
        priority: TaskPriority?, _ operation: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never>
    func blobArrived(_ blobID: String, in contextID: UUID)
}

extension KeepTalkingBlobExchangeContext {
    var blobPulls: KeepTalkingAttachmentPulls { identity.blobPulls }
    var blobChunkGate: KeepTalkingSerialGate { identity.blobChunkGate }

    @discardableResult
    func trackBackgroundTask(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        trackBackgroundTask(priority: nil, operation)
    }

    func debug(_ message: String) {
        onLog?("[\(contextID.uuidString.prefix(8))] \(message)")
    }
}

/// For operations that store what a conversation receives and keep it in sync.
public protocol KeepTalkingReceivingContext: KeepTalkingBlobExchangeContext, KeepTalkingActionContext {
    var config: KeepTalkingConfig { get }
    var signals: KeepTalkingClientSignals { get }
    var sync: KeepTalkingSyncExchange { get }
    /// Members online now, this node included.
    func onlineNodeIDs() -> Set<UUID>
    /// Threads what a sync brought in. A conversation without a client leaves
    /// that for when it opens.
    func threadSyncedMessages() async throws
}

extension KeepTalkingReceivingContext {
    public var voiceCallPresence: KeepTalkingVoiceCallPresenceRegistry { identity.voiceCallPresence }
    var voiceCalls: KeepTalkingVoiceCallRegistry { identity.voiceCalls }
    var catchUps: KeepTalkingCatchUpQueue { identity.catchUps }
    func claimNodeIDRegistration() -> Bool { identity.claimNodeIDRegistration() }
    func releaseNodeIDRegistration() { identity.releaseNodeIDRegistration() }
    var syncSummaries: KeepTalkingSyncSummaryCache { identity.syncSummaries }
    var threadingGate: KeepTalkingSerialGate { identity.threadingGate }
    var messageDeletionGate: KeepTalkingSerialGate { identity.messageDeletionGate }
    var outboxGate: KeepTalkingSerialGate { identity.outboxGate }
    var threadWorkspaces: KeepTalkingThreadWorkspaceManager { identity.threadWorkspaces }
    var nodeStatusWatermarks: KeepTalkingNodeStatusWatermarks { identity.nodeStatusWatermarks }
    var orphanAttachments: NIOLockedValueBox<BoundedMap<UUID, [KeepTalkingContextAttachmentDTO]>> {
        identity.orphanAttachments
    }

    func isNodeReachable(_ node: UUID) -> Bool {
        runtime.direct?.isLinked(to: node) == true || onlineNodeIDs().contains(node)
    }

    func notifyContextSync(_ event: KeepTalkingContextSyncEvent) {
        signals.contextSyncEvents.send(event)
    }
}

extension KeepTalkingClient: KeepTalkingReceivingContext {
    public var contextID: UUID { config.contextID }

    public func send(_ envelope: any KeepTalkingEnvelope) throws {
        guard let attachment = conversations?.attachment(for: contextID) else {
            throw KeepTalkingTransportError.notAttached
        }
        try attachment.send(envelope)
    }
}
