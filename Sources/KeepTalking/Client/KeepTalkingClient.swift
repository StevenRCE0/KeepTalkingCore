import FluentKit
import Foundation
import MCP
import NIOConcurrencyHelpers

public enum KeepTalkingClientError: LocalizedError {
    case kvServiceNotConfigured
    case missingNode
    case missingAction
    case missingMapping(UUID)
    case aiNotConfigured
    case invalidToolArguments(String)
    case actionNotHostedLocally(UUID)
    case missingActionGrant(UUID)
    case blockingAuthorisationRequired
    case relationNotTrustedOrOwned(UUID)
    case actionCallTimeout(UUID)
    /// Gave up waiting for a remote action-call result because the target node
    /// went offline while we were patiently waiting on it.
    case actionCallTargetOffline(requestID: UUID, targetNodeID: UUID)
    case directChannelUnavailable
    case contextSyncTimeout(UUID)
    case contextSyncRemoteFailure(
        requestID: UUID,
        responder: UUID,
        message: String
    )
    case localExecutorRegistrationFailed(
        actionID: UUID,
        source: String,
        actionName: String,
        message: String
    )
    case localIdentityPrivateKeyMissing
    case remoteIdentityPublicKeyMissing(UUID)
    case remoteIdentityPublicKeyInvalid(UUID)
    case malformedEncryptedActionCall
    case malformedEncryptedNodeStatus
    case unsupportedActionPayload
    case missingRelation
    case missingContextSecret(UUID)
    case missingContext(UUID?)
    case contextAlreadyExists(UUID)
    case invalidContinuationMessage
    case notAuthorized
    /// In-flight call/sync/request rejected because the client is being
    /// torn down (e.g. `disconnect()`).
    case clientDisconnected
    case invalidSideNote(String)
    /// Message content exceeds what a single envelope can carry. Refused at
    /// creation: transport no longer fragments, so a message this large could
    /// never be delivered *or* replicated, and persisting it would leave an
    /// undeliverable outbox row and a sync page that cannot be served.
    case messageTooLarge(bytes: Int, limit: Int)

    public var errorDescription: String? {
        switch self {
            case .kvServiceNotConfigured:
                return "KV service is not configured."
            case .missingNode:
                return "KeepTalkingConfig.node is required for KV node registration."
            case .missingAction:
                return "Action is not found required for the operation."
            case .missingMapping(let mappingID):
                return "Mapping is not found: \(mappingID)"
            case .aiNotConfigured:
                return
                    "No AI model is configured for this conversation. Choose a provider and model for the main and ACT agents."
            case .invalidToolArguments(let raw):
                return "Tool arguments are not valid JSON object: \(raw)"
            case .actionNotHostedLocally(let actionID):
                return "Action is not hosted by this node: \(actionID)"
            case .missingActionGrant(let grantID):
                return "No action grant \(grantID) on this node."
            case .blockingAuthorisationRequired:
                return "Actions on this device always ask before they run."
            case .relationNotTrustedOrOwned(let nodeID):
                return "No trusted/owned relation exists to node: \(nodeID)"
            case .messageTooLarge(let bytes, let limit):
                return
                    "Message content is \(bytes) bytes, above the \(limit)-byte limit a single envelope can carry."
            case .actionCallTimeout(let requestID):
                return "Timed out waiting for remote action call result: \(requestID)"
            case .actionCallTargetOffline(let requestID, let targetNodeID):
                return
                    "Target node \(targetNodeID.uuidString.lowercased()) went offline while waiting for action call result: \(requestID.uuidString.lowercased())"
            case .directChannelUnavailable:
                return "Direct peer links aren't running on this device."
            case .contextSyncTimeout(let requestID):
                return "Timed out waiting for remote context sync result: \(requestID)"
            case .contextSyncRemoteFailure(
                let requestID,
                let responder,
                let message
            ):
                return
                    "Peer \(responder.uuidString.lowercased()) failed context sync request \(requestID.uuidString.lowercased()): \(message)"
            case .localExecutorRegistrationFailed(
                let actionID,
                let source,
                let actionName,
                let message
            ):
                return
                    "Failed registering \(source) executor '\(actionName)' (\(actionID.uuidString.lowercased())): \(message)"
            case .localIdentityPrivateKeyMissing:
                return "Local private identity key is missing."
            case .remoteIdentityPublicKeyMissing(let nodeID):
                return "No remote public key is known for node: \(nodeID)"
            case .remoteIdentityPublicKeyInvalid(let nodeID):
                return "Remote public key is invalid for node: \(nodeID)"
            case .malformedEncryptedActionCall:
                return "Encrypted action-call envelope payload is malformed."
            case .malformedEncryptedNodeStatus:
                return "Encrypted node-status envelope payload is malformed."
            case .unsupportedActionPayload:
                return "Action payload is unsupported by local executors."
            case .missingRelation:
                return "Missing relation."
            case .missingContextSecret(let contextID):
                return "Missing context secret for context: \(contextID)"
            case .missingContext(let contextID):
                return "Context not found: \(String(describing: contextID))"
            case .contextAlreadyExists(let contextID):
                return "Context already exists: \(contextID)"
            case .invalidContinuationMessage:
                return "Agent turn continuation message is invalid or expired."
            case .notAuthorized:
                return "Operation not authorized."
            case .clientDisconnected:
                return "Client is disconnecting; in-flight operation cancelled."
            case .invalidSideNote(let detail):
                return "Side note is invalid: \(detail)"
        }
    }
}

/// High-level entry point for messaging, node coordination, and action execution.
@dynamicMemberLookup
public final class KeepTalkingClient: @unchecked Sendable {
    public static let availablePrimitiveActions =
        KeepTalkingPrimitiveBundle.availablePrimitiveActions
    public typealias MCPHTTPAuthURLHandler =
        @Sendable (UUID, URL, String) async -> KeepTalkingMCPHTTPAuthResult
    /// Resolves an ACP agent's `auth_required` challenge by picking one of the
    /// methods it advertised. The ACP counterpart of `MCPHTTPAuthURLHandler`.
    public typealias ACPAuthHandler =
        @Sendable (UUID, [KeepTalkingACPAuthMethod]) async -> KeepTalkingACPAuthResult
    public typealias PrimitiveActionPostResultHandler =
        @Sendable (KeepTalkingPrimitiveBundle, KeepTalkingActionCall) -> Void
    /// Optional app-provided semantic ranking signal. Canonical scope
    /// enforcement and lexical retrieval remain SDK-owned.
    public typealias SemanticSearchCallback =
        @Sendable (String, Int) async throws -> [KeepTalkingSemanticSearchResult]
    /// App-side fulfilment of the built-in `actionCreation` capability: present
    /// the request (intention, context, caller) to the user for confirmation and
    /// curation, returning the created action's ID — or nil when the user
    /// declines or dismisses the flow.
    public typealias ActionCreationHandler =
        @Sendable (_ intention: String, _ contextID: UUID?, _ callerNodeID: UUID) async -> UUID?
    /// Callback that performs a web search. Used when the connector is in chat-completions
    /// mode (e.g. OpenRouter) where web search is a client-side function call rather than
    /// a built-in Responses API tool. Parameter: query string. Returns raw result text.
    public typealias WebSearchProvider = @Sendable (String) async throws -> String
    /// Callback that fetches a URL for the `web_fetch` tool. Parameter: URL string.
    /// Returns the page's readable text.
    public typealias WebFetchProvider = @Sendable (String) async throws -> String

    public typealias LogHandler = @Sendable (String) -> Void

    // MARK: - Signals
    public let signals: KeepTalkingClientSignals

    let contextOrchestrationMemory = KeepTalkingContextOrchestrationMemoryStore()

    public let onLog: LogHandler?
    public var localVoiceAgentName: String? {
        get { handlers.withLockedValue { $0.localVoiceAgentName } }
        set { handlers.withLockedValue { $0.localVoiceAgentName = newValue } }
    }

    public var aiEnabled: Bool {
        agentConfigurationProvider != nil
    }

    public let logon: UUID
    struct VoiceSessionSlot: Sendable {
        var session: KeepTalkingVoiceSession?
        var subscription: KeepTalkingSignalSubscription?
    }

    let voiceSessionSlot = NIOLockedValueBox(VoiceSessionSlot())
    var activeVoiceSession: KeepTalkingVoiceSession? {
        voiceSessionSlot.withLockedValue { $0.session }
    }
    public let config: KeepTalkingConfig
    /// Where this client was last activated.
    private let room = NIOLockedValueBox<KeepTalkingFollowedConversations?>(nil)
    let kvService: (any KeepTalkingKVService)?
    let wakeService: KeepTalkingWakeService?
    public let identity: KeepTalkingIdentity
    public var localStore: any KeepTalkingLocalStore { identity.localStore }
    struct ClientHandlers: @unchecked Sendable {
        var localVoiceAgentName: String?
        var mcpHTTPAuthURLHandler: MCPHTTPAuthURLHandler?
        var acpAuthHandler: ACPAuthHandler?
        var actionCreationHandler: ActionCreationHandler?
        var primitiveActionPostResultHandler: PrimitiveActionPostResultHandler?
        var semanticSearchCallback: SemanticSearchCallback?
        var webSearchProvider: WebSearchProvider?
        var webFetchProvider: WebFetchProvider?
        var linkPreviewFetcher: (any KeepTalkingLinkPreviewFetching)?
        var agentConfigurationProvider: AgentConfigurationProvider?
        var jsRuntime: (any KeepTalkingJSRuntime)?
        var workspaceSource: WorkspaceSource?

        var semanticSearchGeneration: UInt64 = 0
        var acpAuthGeneration: UInt64 = 0
        #if os(macOS)
        var actionCreationApprovalHandler: ScopeManager.ActionCreationApprovalHandler?
        var actionCreationApprovalGeneration: UInt64 = 0
        #endif
    }

    let handlers = NIOLockedValueBox(ClientHandlers())

    var mcpHTTPAuthURLHandler: MCPHTTPAuthURLHandler? {
        handlers.withLockedValue { $0.mcpHTTPAuthURLHandler }
    }
    var acpAuthHandler: ACPAuthHandler? {
        handlers.withLockedValue { $0.acpAuthHandler }
    }
    var actionCreationHandler: ActionCreationHandler? {
        handlers.withLockedValue { $0.actionCreationHandler }
    }
    var primitiveActionPostResultHandler: PrimitiveActionPostResultHandler? {
        handlers.withLockedValue { $0.primitiveActionPostResultHandler }
    }
    var semanticSearchCallback: SemanticSearchCallback? {
        handlers.withLockedValue { $0.semanticSearchCallback }
    }
    var webSearchProvider: WebSearchProvider? {
        handlers.withLockedValue { $0.webSearchProvider }
    }
    var webFetchProvider: WebFetchProvider? {
        handlers.withLockedValue { $0.webFetchProvider }
    }
    var linkPreviewFetcher: (any KeepTalkingLinkPreviewFetching)? {
        handlers.withLockedValue { $0.linkPreviewFetcher }
    }
    var agentConfigurationProvider: AgentConfigurationProvider? {
        handlers.withLockedValue { $0.agentConfigurationProvider }
    }
    var jsRuntime: (any KeepTalkingJSRuntime)? {
        handlers.withLockedValue { $0.jsRuntime }
    }
    var workspaceSource: WorkspaceSource? {
        handlers.withLockedValue { $0.workspaceSource }
    }

    private let backgroundTasks = NIOLockedValueBox<[UUID: Task<Void, Never>]>([:])

    // MARK: Context Sync properties
    public var sync: KeepTalkingSyncExchange { identity.syncExchange(for: contextID) }

    // MARK: Blob request/response properties

    public func blobPullStats() async -> KeepTalkingBlobPullStats {
        await blobPulls.stats
    }

    /// Creates a client for one context. AI runs take their models per run —
    /// see `KeepTalkingAgentConfiguration`.
    public init(
        config: KeepTalkingConfig,
        identity: KeepTalkingIdentity,
        kvService: (any KeepTalkingKVService)? = nil,
        wakeService: KeepTalkingWakeService? = nil,
        logon: UUID = UUID()
    ) {
        self.config = config
        self.identity = identity
        self.kvService = kvService
        self.wakeService = wakeService
        self.logon = logon
        let signals = KeepTalkingClientSignals()
        self.signals = signals
        self.onLog = { [log = signals.log] in log.send($0) }
        // Clear any decrypted/ciphertext OTB temp dirs orphaned by a prior run.
        // Once per process: the sweep deletes shared roots, so a later client
        // doing it again would delete staged bytes the existing clients own.
        KeepTalkingTransferActuator.pruneStaleOneTimeBlobTempDirsOnce()
        identity.startUpkeep()
    }

    deinit {
        cleanUp()
    }

    // MARK: - Activity

    /// The followed conversations, while this is the client active in its own.
    var conversations: KeepTalkingFollowedConversations? {
        guard let conversations = room.withLockedValue({ $0 }), conversations.isActive(self) else { return nil }
        return conversations
    }

    /// Whether this client takes what arrives. See
    /// ``KeepTalkingFollowedConversations/activate(_:)``.
    public var isActive: Bool { conversations != nil }

    /// Hands the conversation back. It stays followed, and receives without a
    /// client.
    public func deactivate() {
        conversations?.deactivate(self)
        cleanUp()
    }

    func activated(in conversations: KeepTalkingFollowedConversations) {
        room.withLockedValue { $0 = conversations }
    }

    private func cleanUp() {
        cancelBackgroundTasks()
        let call = voiceSessionSlot.withLockedValue { slot -> VoiceSessionSlot in
            defer { slot = VoiceSessionSlot() }
            return slot
        }
        call.subscription?.cancel()
        if call.session != nil { room.withLockedValue { $0 }?.setListening(false, in: contextID) }
    }

    func receive(_ envelope: any KeepTalkingEnvelope) {
        Task { await KeepTalkingTransferActuator.handleTransportEnvelope(envelope)(self) }
    }

    func sendDatagram(_ datagram: Data) throws {
        guard let attachment = conversations?.attachment(for: contextID) else {
            throw KeepTalkingTransportError.notAttached
        }
        try attachment.sendDatagram(datagram)
    }

    func setListening(_ on: Bool) {
        conversations?.setListening(on, in: contextID)
    }

    public func isNodeOnline(_ node: UUID) -> Bool {
        onlineNodeIDs().contains(node)
    }

    public func onlineNodeIDs() -> Set<UUID> {
        (conversations?.onlineNodeIDs(in: contextID) ?? []).union([config.node])
    }

    /// What reads and changes one of the conversation's workspaces right now; nil keeps it from the AI.
    public typealias WorkspaceSource =
        @Sendable (KeepTalkingContextWorkspaceRecord) async -> (any KeepTalkingWorkspaceProviding)?

    public func setWorkspaceSource(_ source: WorkspaceSource?) {
        handlers.withLockedValue { $0.workspaceSource = source }
    }

    public func setActionCreationHandler(
        _ handler: ActionCreationHandler?
    ) {
        handlers.withLockedValue { $0.actionCreationHandler = handler }
    }

    public func setPrimitiveActionPostResultHandler(
        _ handler: PrimitiveActionPostResultHandler?
    ) {
        handlers.withLockedValue { $0.primitiveActionPostResultHandler = handler }
    }

    public func setSemanticSearchCallback(_ callback: SemanticSearchCallback?) {
        let generation = handlers.withLockedValue { state -> UInt64 in
            state.semanticSearchCallback = callback
            state.semanticSearchGeneration &+= 1
            return state.semanticSearchGeneration
        }
        Task { [weak client = self, semanticRetrievalActionManager] in
            guard let client else { return }
            let decision = client.handlers.withLockedValue {
                state -> (shouldApply: Bool, callback: SemanticSearchCallback?) in
                guard state.semanticSearchGeneration == generation else {
                    return (false, nil)
                }
                return (true, state.semanticSearchCallback)
            }
            guard decision.shouldApply else { return }
            await semanticRetrievalActionManager.setSearchCallback(decision.callback)
        }
    }

    public func setWebSearchProvider(_ provider: WebSearchProvider?) {
        handlers.withLockedValue { $0.webSearchProvider = provider }
    }

    public func setWebFetchProvider(_ provider: WebFetchProvider?) {
        handlers.withLockedValue { $0.webFetchProvider = provider }
    }

    /// Supplies the agent configuration for work a node starts on its own.
    public typealias AgentConfigurationProvider =
        @Sendable (KeepTalkingAgentConfigurationRequest) async -> KeepTalkingAgentConfiguration?

    /// Installs the host's answer to "which models run this?" for work the
    /// node starts on its own: delegated actions and tasks, plugin ACT turns,
    /// planner ACT agents, and `runAI` calls without a configuration. Called
    /// at the moment the work runs, so a model switch applies to the next
    /// piece of work with no reconnect.
    public func setAgentConfigurationProvider(_ provider: AgentConfigurationProvider?) {
        handlers.withLockedValue { $0.agentConfigurationProvider = provider }
    }

    /// Installs (or removes) what fetches link previews for messages this node
    /// sends — people's and its agents' alike. Receivers never fetch: the
    /// preview travels with the message.
    public func setLinkPreviewFetcher(_ fetcher: (any KeepTalkingLinkPreviewFetching)?) {
        handlers.withLockedValue { $0.linkPreviewFetcher = fetcher }
    }

    /// Installs (or removes) the JavaScript runtime that backs the
    /// `kt_evaluate_js` meta tool. When `nil`, the tool returns a
    /// "runtime not configured" error to the agent on call.
    public func setJSRuntime(_ runtime: (any KeepTalkingJSRuntime)?) {
        handlers.withLockedValue { $0.jsRuntime = runtime }
    }

    public func threadSyncedMessages() async throws {
        try await KeepTalkingSyncActuator.threadAfterSync(in: contextID)(self)
    }

    public func blobArrived(_ blobID: String, in contextID: UUID) {
        signals.blobAvailabilityChanges.send(.init(contextID: contextID, blobID: blobID))
        if contextID == config.contextID {
            trackBackgroundTask { [weak self] in
                guard let self, !Task.isCancelled else { return }
                await KeepTalkingWorkspaceActuator.offerStagesIfArrived(blobID: blobID)(self)
            }
        }
    }

    /// Creates the default local store, preferring SQLite and falling back to memory.
    public static func makeDefaultLocalStore() async throws
        -> any KeepTalkingLocalStore
    {
        do {
            return try await KeepTalkingModelStore.make(role: .owner)
        } catch {
            return try await KeepTalkingInMemoryStore.make()
        }
    }

    /// Installs a callback for HTTP-based MCP authorization flows.
    public func setMCPHTTPAuthURLHandler(_ handler: MCPHTTPAuthURLHandler?) {
        handlers.withLockedValue { $0.mcpHTTPAuthURLHandler = handler }
    }

    /// Installs a callback that resolves ACP `auth_required` challenges by
    /// choosing one of the agent's advertised auth methods.
    ///
    /// Triggered in-band: the agent rejects `session/new` with -32000, this
    /// handler picks a method, `authenticate` runs and `session/new` is retried —
    /// the same shape as MCP driving OAuth off a 401/403. The choice is
    /// remembered in the keychain, so the owner is asked once, not once per call.
    public func setACPAuthHandler(_ handler: ACPAuthHandler?) {
        let generation = handlers.withLockedValue { state -> UInt64 in
            state.acpAuthHandler = handler
            state.acpAuthGeneration &+= 1
            return state.acpAuthGeneration
        }
        #if os(macOS)
        Task { [weak client = self, acpManager] in
            guard let client else { return }
            let decision = client.handlers.withLockedValue {
                state -> (shouldApply: Bool, handler: ACPAuthHandler?) in
                guard state.acpAuthGeneration == generation else {
                    return (false, nil)
                }
                return (true, state.acpAuthHandler)
            }
            guard decision.shouldApply else { return }
            await acpManager.setAuthHandler(decision.handler)
        }
        #endif
    }

    #if os(macOS)
    /// Installs a callback invoked when the agent requests creation of a new scoped action.
    ///
    /// The handler receives the request details (descriptor, reason, duration) and returns
    /// whether the request is approved and with what grant duration.
    public func setActionCreationApprovalHandler(
        _ handler: ScopeManager.ActionCreationApprovalHandler?
    ) {
        let generation = handlers.withLockedValue { state -> UInt64 in
            state.actionCreationApprovalHandler = handler
            state.actionCreationApprovalGeneration &+= 1
            return state.actionCreationApprovalGeneration
        }
        Task { [weak client = self, scopeManager] in
            guard let client else { return }
            let decision = client.handlers.withLockedValue {
                state -> (
                    shouldApply: Bool,
                    handler: ScopeManager.ActionCreationApprovalHandler?
                ) in
                guard state.actionCreationApprovalGeneration == generation else {
                    return (false, nil)
                }
                return (true, state.actionCreationApprovalHandler)
            }
            guard decision.shouldApply else { return }
            await scopeManager.setApprovalHandler(decision.handler)
        }
    }
    #endif

    @discardableResult
    public func trackBackgroundTask(
        priority: TaskPriority?,
        _ operation: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        let taskID = UUID()
        let tasks = backgroundTasks
        return tasks.withLockedValue { map in
            let task = Task(priority: priority) { [weak client = self] in
                defer {
                    tasks.withLockedValue { _ = $0.removeValue(forKey: taskID) }
                }
                if let client {
                    await withKeepTalkingClient(client) { _ in
                        await operation()
                    }
                } else {
                    await operation()
                }
            }
            map[taskID] = task
            return task
        }
    }

    func cancelBackgroundTasks() {
        let tasks = backgroundTasks.withLockedValue { map -> [Task<Void, Never>] in
            defer { map.removeAll() }
            return Array(map.values)
        }
        for task in tasks {
            task.cancel()
        }
    }

    /// This context's traffic on the shared transport, for diagnostics and UI.
    public func runtimeStats() -> KeepTalkingRuntimeStats {
        conversations?.attachment(for: contextID)?.stats() ?? .zero
    }

    public func transportStatus() -> KeepTalkingTransportStatus {
        conversations?.attachment(for: contextID)?.status() ?? .offline
    }

    /// Waits for the upkeep the identity started against the store. Call
    /// it before shutting a store down under a live client (tests do); the
    /// app never does, it drops the client with the store.
    public func awaitStartupWork() async {
        await identity.startUpkeep().value
    }

    /// Wipes all local persisted state — drops Fluent tables and clears every
    /// keychain entry the SDK owns (group secrets, identity private keys,
    /// login credentials). The transport must be disconnected before calling.
    public func eraseLocalState() async throws {
        try await localStore.reset()
        try await keychain.deleteAll()
    }
}
