import Foundation
import NIOConcurrencyHelpers

public final class KeepTalkingActionRuntime: Sendable {
    let mcpCredentialStore: KeepTalkingMCPCredentialStore
    let acpCredentialStore: KeepTalkingACPCredentialStore
    let mcpManager: MCPManager
    let skillManager: SkillManager
    let primitiveRegistry: KeepTalkingPrimitiveRegistry?
    let primitiveActionManager: PrimitiveActionManager
    let semanticRetrievalActionManager: SemanticRetrievalActionManager
    let filesystemActionManager: FilesystemActionManager
    #if os(macOS)
    let scopeManager: ScopeManager
    let acpManager: ACPManager
    let companionLink: KeepTalkingCompanionLink
    #endif
    let oneTimeBlobOutbox = KeepTalkingOneTimeBlobOutbox()
    let oneTimeBlobAssembler = KeepTalkingOneTimeBlobAssembler()
    let oneTimeBlobPulls = KeepTalkingOneTimeBlobPulls()
    let stagedFileStore = KeepTalkingStagingIOStore()
    let actionCallCoordinator = ActionCallStateCoordinator()
    let agentCoordinator = AgentCoordinator()
    /// Skill calls from other devices run one at a time per conversation.
    let skillCallGate = KeepTalkingSerialGate()
    private let directSlot = NIOLockedValueBox(DirectSlot())

    let onLog: (@Sendable (String) -> Void)?

    private struct DirectSlot {
        weak var channel: (any KeepTalkingDirectChannel)?
    }

    public init(
        node: UUID,
        localStore: any KeepTalkingLocalStore,
        keychain: any KeepTalkingKeychainStore,
        stdioTransportLauncher: (any MCPStdioTransportLaunching)? = DefaultMCPStdioTransportLauncher.current,
        skillScriptExecutor: (any SkillScriptExecuting)? = DefaultSkillScriptExecutor.current,
        primitiveRegistry: KeepTalkingPrimitiveRegistry? = nil,
        actionHealth: KeepTalkingStateSignal<[UUID: MCPActionHealth]> = KeepTalkingStateSignal([:]),
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.onLog = onLog
        let config = KeepTalkingConfig(node: node)
        mcpCredentialStore = KeepTalkingMCPCredentialStore(keychain: keychain)
        acpCredentialStore = KeepTalkingACPCredentialStore(keychain: keychain)
        mcpManager = MCPManager(
            nodeConfig: config,
            stdioTransportLauncher: stdioTransportLauncher,
            credentialStore: mcpCredentialStore,
            actionHealth: actionHealth
        )
        #if !os(iOS) && !os(tvOS) && !os(watchOS) && !os(visionOS)
        KeepTalkingLoginShellEnvironment.prewarm()
        #endif
        skillManager = SkillManager(nodeConfig: config, scriptExecutor: skillScriptExecutor)
        self.primitiveRegistry = primitiveRegistry
        primitiveActionManager = PrimitiveActionManager(registry: primitiveRegistry)
        semanticRetrievalActionManager = SemanticRetrievalActionManager(database: localStore.database)
        filesystemActionManager = FilesystemActionManager()
        #if os(macOS)
        scopeManager = ScopeManager(sandbox: SeatbeltSandbox())
        companionLink = KeepTalkingCompanionLink.shared
        acpManager = ACPManager(
            nodeConfig: config,
            stdioTransportLauncher: stdioTransportLauncher,
            credentialStore: acpCredentialStore
        )
        #endif
        Task { [mcpManager] in
            await mcpManager.setActionToolsChangedHandler { actionID in
                await KeepTalkingActionCatalogCache.shared.invalidate(nodeID: node, contextID: nil)
                onLog?("[ai] catalog invalidated: tools changed action=\(actionID.uuidString.lowercased())")
            }
        }
        if let onLog {
            Task { [skillManager, mcpManager] in
                await skillManager.setLogHandler(onLog)
                await mcpManager.setLogHandler(onLog)
            }
        }
    }

    var direct: (any KeepTalkingDirectChannel)? {
        directSlot.withLockedValue { $0.channel }
    }

    func requireDirect() throws -> any KeepTalkingDirectChannel {
        guard let direct else { throw KeepTalkingClientError.directChannelUnavailable }

        return direct
    }

    func attach(_ channel: any KeepTalkingDirectChannel) {
        directSlot.withLockedValue { $0.channel = channel }
    }

    func detach(_ channel: any KeepTalkingDirectChannel) {
        directSlot.withLockedValue { slot in
            guard slot.channel === channel else { return }
            slot.channel = nil
        }
    }
}
