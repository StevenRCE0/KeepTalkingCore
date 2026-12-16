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
    let threadWorkspaces: KeepTalkingThreadWorkspaceManager

    let syncSummaries = KeepTalkingSyncSummaryCache()
    let threadingGate = KeepTalkingSerialGate()
    let messageDeletionGate = KeepTalkingSerialGate()
    let blobPulls = KeepTalkingAttachmentPulls()
    let nodeStatusWatermarks = KeepTalkingNodeStatusWatermarks()
    let orphanAttachments = NIOLockedValueBox(
        BoundedMap<UUID, [KeepTalkingContextAttachmentDTO]>(capacity: 256)
    )

    private let makeRuntime: @Sendable () -> KeepTalkingActionRuntime
    private let runtimeSlot = NIOLockedValueBox<KeepTalkingActionRuntime?>(nil)

    public init(
        node: UUID,
        localStore: any KeepTalkingLocalStore,
        keychain: any KeepTalkingKeychainStore = KeepTalkingInMemoryKeychainStore(),
        stdioTransportLauncher: (any MCPStdioTransportLaunching)? = DefaultMCPStdioTransportLauncher.current,
        skillScriptExecutor: (any SkillScriptExecuting)? = DefaultSkillScriptExecutor.current,
        primitiveRegistry: KeepTalkingPrimitiveRegistry? = nil,
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        let keychain = KeepTalkingCachedKeychainStore(keychain)
        self.node = node
        self.localStore = localStore
        self.keychain = keychain
        blobStore = KeepTalkingBlobStore.makeDefault(for: localStore)
        queues = KeepTalkingQueues(localStore: localStore)
        threadWorkspaces = KeepTalkingThreadWorkspaceManager.makeDefault(for: localStore)
        makeRuntime = {
            KeepTalkingActionRuntime(
                node: node,
                localStore: localStore,
                keychain: keychain,
                stdioTransportLauncher: stdioTransportLauncher,
                skillScriptExecutor: skillScriptExecutor,
                primitiveRegistry: primitiveRegistry,
                onLog: onLog
            )
        }
    }

    public var database: any Database { localStore.database }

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
        keychain: any KeepTalkingKeychainStore,
        primitiveRegistry: KeepTalkingPrimitiveRegistry? = nil,
        onLog: (@Sendable (String) -> Void)? = nil
    ) async throws -> KeepTalkingIdentity {
        let path = databaseURL.standardizedFileURL
        let opening = openIdentities.withLockedValue { slots -> Task<KeepTalkingIdentity, any Error> in
            if let identity = slots[path]?.identity { return Task { identity } }
            if let opening = slots[path]?.opening { return opening }
            let opening = Task {
                let identity = KeepTalkingIdentity(
                    node: node,
                    localStore: try await KeepTalkingModelStore.make(databaseURL: path),
                    keychain: keychain,
                    primitiveRegistry: primitiveRegistry,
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
