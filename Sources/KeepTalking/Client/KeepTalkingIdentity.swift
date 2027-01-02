import FluentKit
import Foundation
import NIOConcurrencyHelpers

/// What every conversation of one node shares: its database, keys, executors
/// and files. One per database path in a process.
public final class KeepTalkingIdentity: Sendable {
    public let node: UUID
    public let localStore: any KeepTalkingLocalStore
    public let keychain: any KeepTalkingKeychainStore
    public let blobStore: KeepTalkingBlobStore
    public let queues: KeepTalkingQueues
    public let stored: KeepTalkingStoredSignals
    public let actionRuns = KeepTalkingActionRunPool()
    public let conversationStatuses = KeepTalkingBatchSignal<UUID, KeepTalkingConversationStatus>()
    public let actionHealth = KeepTalkingStateSignal<[UUID: MCPActionHealth]>([:])
    public let grantCommits = KeepTalkingSignal<[KeepTalkingGrantCommit]>()
    /// Why this device's shared state changed, for whoever tells others.
    public let localNodeChanges = KeepTalkingSignal<String>()
    let threadWorkspaces: KeepTalkingThreadWorkspaceManager

    let syncSummaries = KeepTalkingSyncSummaryCache()
    private let syncExchanges = NIOLockedValueBox<[UUID: KeepTalkingSyncExchange]>([:])
    let threadingGate = KeepTalkingSerialGate()
    let messageDeletionGate = KeepTalkingSerialGate()
    let outboxGate = KeepTalkingSerialGate()
    let blobChunkGate = KeepTalkingSerialGate()
    let blobPulls = KeepTalkingAttachmentPulls()
    let nodeStatusWatermarks = KeepTalkingNodeStatusWatermarks()
    /// Who is in a call, in every conversation.
    public let voiceCallPresence = KeepTalkingVoiceCallPresenceRegistry()
    let voiceCalls = KeepTalkingVoiceCallRegistry()
    public let catchUps = KeepTalkingCatchUpQueue()
    let orphanAttachments = NIOLockedValueBox(
        BoundedMap<UUID, [KeepTalkingContextAttachmentDTO]>(capacity: 256)
    )

    private let makeRuntime: @Sendable () -> KeepTalkingActionRuntime
    private let runtimeSlot = NIOLockedValueBox<KeepTalkingActionRuntime?>(nil)
    private let upkeep = NIOLockedValueBox<Task<Void, Never>?>(nil)
    private let hasRegisteredNodeID = NIOLockedValueBox(false)

    public init(
        node: UUID,
        localStore: any KeepTalkingLocalStore,
        keychain: any KeepTalkingKeychainStore = KeepTalkingInMemoryKeychainStore(),
        stdioTransportLauncher: (any MCPStdioTransportLaunching)? = DefaultMCPStdioTransportLauncher.current,
        skillScriptExecutor: (any SkillScriptExecuting)? = DefaultSkillScriptExecutor.current,
        primitiveRegistry: KeepTalkingPrimitiveRegistry? = nil,
        blobsHeldElsewhere: @escaping @Sendable () async throws -> Set<String> = { [] },
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        let keychain = KeepTalkingCachedKeychainStore(keychain)
        self.node = node
        self.localStore = localStore
        self.keychain = keychain
        blobStore = KeepTalkingBlobStore.makeDefault(for: localStore, blobsHeldElsewhere: blobsHeldElsewhere)
        queues = KeepTalkingQueues(localStore: localStore)
        stored = KeepTalkingStoredSignals(store: localStore)
        threadWorkspaces = KeepTalkingThreadWorkspaceManager.makeDefault(for: localStore)
        let actionHealth = self.actionHealth
        makeRuntime = {
            KeepTalkingActionRuntime(
                node: node,
                localStore: localStore,
                keychain: keychain,
                stdioTransportLauncher: stdioTransportLauncher,
                skillScriptExecutor: skillScriptExecutor,
                primitiveRegistry: primitiveRegistry,
                actionHealth: actionHealth,
                onLog: onLog
            )
        }
    }

    public var database: any Database { localStore.database }

    /// The conversation's one exchange, whoever has it open.
    func syncExchange(for contextID: UUID) -> KeepTalkingSyncExchange {
        syncExchanges.withLockedValue { exchanges in
            if let exchange = exchanges[contextID] { return exchange }
            let exchange = KeepTalkingSyncExchange()
            exchanges[contextID] = exchange
            return exchange
        }
    }

    /// Clears out what earlier launches left behind, once.
    @discardableResult
    func startUpkeep() -> Task<Void, Never> {
        upkeep.withLockedValue { upkeep in
            if let upkeep { return upkeep }
            let task = Task.detached(priority: .utility) { [database, threadWorkspaces] in
                await KeepTalkingMaintenance.runStartup(
                    database: database,
                    threadWorkspaces: threadWorkspaces
                )
            }
            upkeep = task
            return task
        }
    }

    /// Whether the caller should register the node ID; once per launch.
    func claimNodeIDRegistration() -> Bool {
        hasRegisteredNodeID.withLockedValue { registered in
            defer { registered = true }
            return !registered
        }
    }

    func releaseNodeIDRegistration() {
        hasRegisteredNodeID.withLockedValue { $0 = false }
    }

    public var runtime: KeepTalkingActionRuntime {
        runtimeSlot.withLockedValue { slot in
            if let slot { return slot }
            let runtime = makeRuntime()
            slot = runtime
            return runtime
        }
    }
}

extension KeepTalkingIdentity {
    private struct Slot {
        weak var identity: KeepTalkingIdentity?
        var opening: Task<KeepTalkingIdentity, any Error>?
    }

    private static let openIdentities = NIOLockedValueBox<[URL: Slot]>([:])

    /// The identity kept at `databaseURL`, opened and migrated on first use.
    /// Asking again returns the same one for as long as anybody holds it.
    public static func open(
        node: UUID,
        databaseURL: URL,
        role: KeepTalkingStoreRole,
        keychain: any KeepTalkingKeychainStore,
        primitiveRegistry: KeepTalkingPrimitiveRegistry? = nil,
        blobsHeldElsewhere: @escaping @Sendable () async throws -> Set<String> = { [] },
        onLog: (@Sendable (String) -> Void)? = nil
    ) async throws -> KeepTalkingIdentity {
        let path = databaseURL.standardizedFileURL
        let opening = openIdentities.withLockedValue { slots -> Task<KeepTalkingIdentity, any Error> in
            if let identity = slots[path]?.identity { return Task { identity } }
            if let opening = slots[path]?.opening { return opening }
            let opening = Task {
                let identity = KeepTalkingIdentity(
                    node: node,
                    localStore: try await KeepTalkingModelStore.make(databaseURL: path, role: role),
                    keychain: keychain,
                    primitiveRegistry: primitiveRegistry,
                    blobsHeldElsewhere: blobsHeldElsewhere,
                    onLog: onLog
                )
                openIdentities.withLockedValue { $0[path] = Slot(identity: identity) }
                return identity
            }
            slots[path] = Slot(opening: opening)
            return opening
        }
        do {
            return try await opening.value
        } catch {
            openIdentities.withLockedValue { slots in
                if slots[path]?.opening == opening { slots[path] = nil }
            }
            throw error
        }
    }
}
