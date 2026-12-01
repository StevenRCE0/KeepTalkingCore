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
    case unknownTool(String)
    case invalidToolArguments(String)
    case actionNotHostedLocally(UUID)
    case relationNotTrustedOrOwned(UUID)
    case actionCallNotAuthorized(action: UUID, caller: UUID, context: UUID)
    case actionCallTimeout(UUID)
    /// Gave up waiting for a remote action-call result because the target node
    /// went offline while we were patiently waiting on it.
    case actionCallTargetOffline(requestID: UUID, targetNodeID: UUID)
    case actionCatalogTimeout(UUID)
    case contextSyncTimeout(UUID)
    case contextSyncRemoteFailure(
        requestID: UUID,
        responder: UUID,
        message: String
    )
    case localExecutorRegistrationTimedOut(
        actionID: UUID,
        source: String,
        actionName: String,
        timeoutSeconds: TimeInterval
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
    case malformedEncryptedRequestAck
    case malformedEncryptedActionCatalog
    case malformedEncryptedNodeStatus
    case unsupportedActionPayload
    case missingRelation
    case missingContextSecret(UUID)
    case missingContext(UUID?)
    case contextAlreadyExists(UUID)
    case invalidTurningPoint(UUID)
    case invalidContinuationMessage
    case notAuthorized
    case invalidTrustScope
    /// In-flight call/sync/request rejected because the client is being
    /// torn down (e.g. `disconnect()`).
    case clientDisconnected
    /// `connect()` while a connect is in flight or the client is connected.
    case alreadyConnected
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
            case .unknownTool(let functionName):
                return "Tool is not in the normalized action catalog: \(functionName)"
            case .invalidToolArguments(let raw):
                return "Tool arguments are not valid JSON object: \(raw)"
            case .actionNotHostedLocally(let actionID):
                return "Action is not hosted by this node: \(actionID)"
            case .relationNotTrustedOrOwned(let nodeID):
                return "No trusted/owned relation exists to node: \(nodeID)"
            case .messageTooLarge(let bytes, let limit):
                return
                    "Message content is \(bytes) bytes, above the \(limit)-byte limit a single envelope can carry."
            case .actionCallNotAuthorized(let actionID, let caller, let context):
                return "Action call is not authorized. action=\(actionID) caller=\(caller) context=\(context)"
            case .actionCallTimeout(let requestID):
                return "Timed out waiting for remote action call result: \(requestID)"
            case .actionCallTargetOffline(let requestID, let targetNodeID):
                return
                    "Target node \(targetNodeID.uuidString.lowercased()) went offline while waiting for action call result: \(requestID.uuidString.lowercased())"
            case .actionCatalogTimeout(let requestID):
                return "Timed out waiting for remote action catalog result: \(requestID)"
            case .contextSyncTimeout(let requestID):
                return "Timed out waiting for remote context sync result: \(requestID)"
            case .contextSyncRemoteFailure(
                let requestID,
                let responder,
                let message
            ):
                return
                    "Peer \(responder.uuidString.lowercased()) failed context sync request \(requestID.uuidString.lowercased()): \(message)"
            case .localExecutorRegistrationTimedOut(
                let actionID,
                let source,
                let actionName,
                let timeoutSeconds
            ):
                return
                    "Timed out registering \(source) executor '\(actionName)' (\(actionID.uuidString.lowercased())) after \(Int(timeoutSeconds))s."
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
            case .malformedEncryptedRequestAck:
                return "Encrypted request-ack envelope payload is malformed."
            case .malformedEncryptedActionCatalog:
                return "Encrypted action-catalog envelope payload is malformed."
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
            case .invalidTurningPoint(let messageID):
                return "Message cannot be used as a turning point (not found or is the first message): \(messageID)"
            case .invalidContinuationMessage:
                return "Agent turn continuation message is invalid or expired."
            case .notAuthorized:
                return "Operation not authorized."
            case .invalidTrustScope:
                return
                    "Trust scope must include at least one context (or use \"all contexts\")."
            case .clientDisconnected:
                return "Client is disconnecting; in-flight operation cancelled."
            case .alreadyConnected:
                return "The client is already connected or connecting."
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
    public typealias ActionApprovalHandler =
        @Sendable (KeepTalkingActionCallRequest, KeepTalkingAction, KeepTalkingContext) async -> Bool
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
    //
    // The client's whole push surface lives under `Signals/`: the
    // primitives, the `KeepTalkingClientSignals` box, its payload types, and
    // the `KeepTalkingClient+Signals.swift` forwarders that keep
    // `client.envelopes`, `client.lifecycle`, … reading alike no matter which
    // object owns the underlying primitive.
    public let signals: KeepTalkingClientSignals

    /// What the orchestrated prompt layout remembers of each context's last
    /// run (prefix digest, live rows, the request prefix a freeze reuses).
    let contextOrchestrationMemory = KeepTalkingContextOrchestrationMemoryStore()

    /// Producer-side sink for `log`, handed to the transport and the managers
    /// at init so no early line is lost.
    let onLog: LogHandler?
    /// Display name of *this* node's voice agent — the configured wake keyword,
    /// shown beside the node name when rendering the agent's `.realtime`
    /// transcript lines. The app sets it from its voice settings; nil (or a
    /// peer-authored line, whose wake keyword we don't know) falls back to "ai".
    public var localVoiceAgentName: String?

    /// Whether the host installed an agent configuration provider. A run
    /// can still fail with `aiNotConfigured` when the provider has nothing
    /// for its context.
    public var aiEnabled: Bool {
        agentConfigurationProvider != nil
    }

    public let logon: UUID
    /// Tracks which contexts have an ongoing joinable voice call, fed
    /// by inbound `voiceCallStarted` / `voiceCallEnded` envelopes. The
    /// app reads from this to glow the in-context Voice button when
    /// another participant has started a call but local self hasn't
    /// joined yet.
    public let voiceCallPresence: KeepTalkingVoiceCallPresenceRegistry
    /// In-memory voice-call bookkeeping, keyed by session id. Replaces the former
    /// `kt_voice_calls` table — voice calls are never persisted; only their
    /// transcript lines and the sealed `.voiceCallSeal` entry are durable.
    let voiceCalls = KeepTalkingVoiceCallRegistry()
    var activeVoiceSession: KeepTalkingVoiceSession?
    let config: KeepTalkingConfig
    /// The process-wide transport this client attaches its context to.
    let transport: KeepTalkingTransport
    let kvService: (any KeepTalkingKVService)?
    let wakeService: KeepTalkingWakeService?
    public let localStore: any KeepTalkingLocalStore
    public let keychain: any KeepTalkingKeychainStore
    let livenessState: KeepTalkingContextLivenessState
    let mcpManager: MCPManager
    let mcpCredentialStore: KeepTalkingMCPCredentialStore
    /// Keychain seam for ACP agent secrets. Cross-platform (unlike `acpManager`)
    /// so an action authored on iOS still keeps its environment out of the DB.
    let acpCredentialStore: KeepTalkingACPCredentialStore
    let skillManager: SkillManager
    let primitiveActionManager: PrimitiveActionManager
    let semanticRetrievalActionManager: SemanticRetrievalActionManager
    let filesystemActionManager: FilesystemActionManager
    #if os(macOS)
    let scopeManager: ScopeManager
    let acpManager: ACPManager
    public let companionLink: KeepTalkingCompanionLink
    #endif
    let blobStore: KeepTalkingBlobStore
    /// Per-thread isolated execution workspaces (scratch/output dirs used as the
    /// cwd for skill / provider-side ACT runs); reaped on thread archive/delete.
    let threadWorkspaces: KeepTalkingThreadWorkspaceManager
    var mcpHTTPAuthURLHandler: MCPHTTPAuthURLHandler?
    var acpAuthHandler: ACPAuthHandler?
    var actionApprovalHandler: ActionApprovalHandler?
    var actionCreationHandler: ActionCreationHandler?
    var primitiveActionPostResultHandler: PrimitiveActionPostResultHandler?
    let primitiveRegistry: KeepTalkingPrimitiveRegistry?
    var semanticSearchCallback: SemanticSearchCallback?
    var webSearchProvider: WebSearchProvider?
    var webFetchProvider: WebFetchProvider?
    /// Builds link previews on the send path; nil sends messages without them.
    var linkPreviewFetcher: (any KeepTalkingLinkPreviewFetching)?
    /// Supplies the agent configuration for work the node runs without one
    /// handed in (see `KeepTalkingAgentConfiguration`).
    var agentConfigurationProvider: AgentConfigurationProvider?
    var jsRuntime: (any KeepTalkingJSRuntime)?
    struct WorkspaceState: Sendable {
        var providers: [any KeepTalkingWorkspaceProviding] = []
        var liftCache: [String: KeepTalkingWorkspaceSection] = [:]
    }

    let workspaceState = NIOLockedValueBox(WorkspaceState())
    /// Background work `init` started against the store (the orphan-workspace
    /// reap and initial actor wiring). A host that shuts the store down under
    /// a live client awaits it first via `awaitStartupWork()`; the store
    /// cannot serve a query after shutdown.
    private var startupWork: Task<Void, Never>?
    private let backgroundTasks = NIOLockedValueBox<[UUID: Task<Void, Never>]>([:])

    // MARK: Agent coordination
    let agentCoordinator: AgentCoordinator
    /// Coordinates work this node runs ON BEHALF OF a caller (provider-side ACT
    /// today; task delegation on the roadmap) — cancel-only runs in the
    /// `agentCoordinator`, plus the orchestrator-summon seam.
    lazy var delegationCoordinator = KeepTalkingDelegationCoordinator(
        queue: agentCoordinator, log: { [log = signals.log] in log.send($0) })

    // MARK: Action Call state
    struct ActionCallState: Sendable {
        var pendingAcknowledgements: [UUID: CheckedContinuation<KeepTalkingRequestAck, Error>] = [:]
        var receivedAcknowledgements = BoundedMap<UUID, KeepTalkingRequestAck>(capacity: 32)
        var pendingResults: [UUID: CheckedContinuation<KeepTalkingActionCallResult, Error>] = [:]
        var receivedResults = BoundedMap<UUID, KeepTalkingActionCallResult>(capacity: 32)
        var inFlightIncoming: [UUID: Task<KeepTalkingActionCallResult, Never>] = [:]
        var completedIncoming = BoundedMap<UUID, KeepTalkingActionCallResult>(capacity: 32)
        /// Caller node per in-flight incoming action call — the authorization key for a
        /// cancel (only the original caller may cancel its run). Cleared on finalize.
        var incomingCallers: [UUID: UUID] = [:]
        /// Cancels that arrived before their target request (reorder / push-wake-first):
        /// target requestID → canceller node. Consumed when the request lands.
        var cancelledBeforeArrival = BoundedMap<UUID, UUID>(capacity: 256)
    }

    let actionCallState = NIOLockedValueBox(ActionCallState())

    // MARK: Action Catalog state
    struct ActionCatalogState: Sendable {
        var pendingResults: [UUID: CheckedContinuation<KeepTalkingActionCatalogResult, Error>] = [:]
    }

    let actionCatalogState = NIOLockedValueBox(ActionCatalogState())

    // MARK: Context Sync properties
    // One request/response registry per result type — each owns its pending
    // continuations + timeout (see KeepTalkingSyncResponseRegistry). Both
    // contextSyncing and transcriptSyncing dispatch through these.
    let syncSummaries = KeepTalkingSyncResponseRegistry<KeepTalkingContextSyncSummaryResult>()
    let syncMessages = KeepTalkingSyncResponseRegistry<KeepTalkingContextSyncMessagesResult>()
    let syncTranscriptSummaries = KeepTalkingSyncResponseRegistry<KeepTalkingContextSyncTranscriptSummaryResult>()
    let syncTranscriptLines = KeepTalkingSyncResponseRegistry<KeepTalkingContextSyncTranscriptLinesResult>()
    let syncSideNotePages = KeepTalkingSyncResponseRegistry<KeepTalkingContextSyncSideNotesPageResult>()
    let syncMessageDeletionPages = KeepTalkingSyncResponseRegistry<KeepTalkingContextSyncMessageDeletionsPageResult>()
    let contextSyncSingleFlight = KeepTalkingContextSyncSingleFlight()

    /// Serialises every rewrite of a context's thread rows — re-threading from
    /// turning points, chitter-chatter consumption, the boundary shrink a
    /// deletion makes — so two syncs completing at once, or a sync and a local
    /// mark, never both place the same thread and write it twice.
    let threadingGate = KeepTalkingSerialGate()

    /// Serialises tombstone merges per context. The set is read, unioned and
    /// written back, so a push and a summary merging at once would otherwise
    /// each drop the other's tombstones.
    let messageDeletionGate = KeepTalkingSerialGate()

    // MARK: Trust handshake state
    struct TrustState: Sendable {
        var pendingSessions: [UUID: KeepTalkingPendingTrustSession] = [:]
        var incomingHandler: KeepTalkingIncomingTrustHandler?
        /// Trust-request session ids this node has taken responsibility for.
        ///
        /// Claimed before the human-latency await so a redelivery cannot raise a
        /// second prompt, and — unlike a purely in-flight claim — kept after the
        /// decision settles. A trust request redelivered *after* acceptance is the
        /// same hazard as one redelivered during it: re-accepting mints a fresh
        /// ephemeral keypair and overwrites the pending session, so the initiator
        /// binds one transcript while this node holds another and the handshake
        /// strands. The claim is released only when the request failed before
        /// settling, so a genuine retry after a transient error still works.
        ///
        /// Growth is bounded in practice: entries are one per human-initiated trust
        /// request, for the lifetime of the client.
        var handledRequestSessionIDs: Set<UUID> = []
    }

    let trustState = NIOLockedValueBox(TrustState())

    // MARK: Blob request/response properties
    /// Attachment blobs this client is pulling, and from whom.
    let blobPulls = KeepTalkingBlobPullTracker()
    /// One-time blobs this node holds for their recipients to pull.
    let oneTimeBlobOutbox = KeepTalkingOneTimeBlobOutbox()

    /// Reassembles inbound one-time-blob (OTB) transfers — ephemeral, encrypted,
    /// point-to-point file payloads carried alongside action calls.
    let oneTimeBlobAssembler = KeepTalkingOneTimeBlobAssembler()

    /// Holds files peers have preflighted (staged) onto this node ahead of a
    /// tool call, keyed by handle. A real call references the handle for its
    /// input file object.
    let stagedFileStore = KeepTalkingStagingIOStore()

    /// The connection lifecycle: connect/disconnect state machine, transport
    /// binding, and the `lifecycle` / `presence` / `transportStats` signals.
    /// Resolved on the init thread so its first touch can't race.
    lazy var connection = KeepTalkingClientConnection(client: self)
    /// Cached async envelope dispatch table. Handlers capture `[weak self]`, and
    /// resolving on the init thread prevents concurrent first-use races.
    lazy var envelopeHandlers = buildEnvelopeHandlers()

    /// Newest node-status snapshot applied per sender and context.
    let nodeStatusWatermarks = KeepTalkingNodeStatusWatermarks()

    /// Inbound attachment DTOs whose parent message hasn't been persisted yet.
    /// Message and attachment arrive as *separate* envelopes, each handled in
    /// its own Task (see `KeepTalkingClientConnection`), so an attachment can land
    /// before its message. Rather than drop it (which left live-received
    /// attachments missing until a later full resync repopulated them via
    /// `saveContext`), buffer it here keyed by `parentMessageID` and re-drive
    /// when the parent message is saved.
    let orphanAttachments = NIOLockedValueBox(
        BoundedMap<UUID, [KeepTalkingContextAttachmentDTO]>(capacity: 256)
    )

    /// Creates a client for one context. AI runs take their models per run —
    /// see `KeepTalkingAgentConfiguration`.
    ///
    /// - Parameters:
    ///   - config: Session configuration for the local node.
    ///   - transport: The process-wide transport `connect()` attaches this
    ///                context to. The host app owns one and hands it to every
    ///                client; `.unavailable` (the default) suits a client
    ///                that only reads the store and never connects.
    ///   - kvService: Optional KV backend used for node discovery and metadata.
    ///   - wakeService: Optional push wake service peers' devices are woken
    ///                  through. Without one the client sends no pushes.
    ///   - stdioTransportLauncher: Optional stdio transport launcher used for
    ///     MCP stdio actions.
    ///   - skillScriptExecutor: Optional skill script executor used for skill
    ///     script tool calls.
    ///   - primitiveRegistry: Optional registry supplying the platform primitive
    ///                        actions available to agents on this host. When `nil`,
    ///                        no primitive actions are exposed.
    ///   - logon: Correlation identifier for the current client runtime.
    ///   - localStore: Local persistence backend for models and state. Required —
    ///                 constructing a store is asynchronous and a default argument
    ///                 cannot await, so callers build the store first and inject it.
    ///   - keychain: Secure backing store for secrets that must never live in the
    ///               model database — group chat secrets, node identity private
    ///               keys, and credentials. Defaults to an in-memory store, which
    ///               forgets every secret on process exit; shipping hosts should
    ///               pass a persistent implementation.
    public init(
        config: KeepTalkingConfig,
        transport: KeepTalkingTransport = .unavailable,
        kvService: (any KeepTalkingKVService)? = nil,
        wakeService: KeepTalkingWakeService? = nil,
        stdioTransportLauncher: (any MCPStdioTransportLaunching)? =
            DefaultMCPStdioTransportLauncher.current,
        skillScriptExecutor: (any SkillScriptExecuting)? =
            DefaultSkillScriptExecutor.current,
        primitiveRegistry: KeepTalkingPrimitiveRegistry? = nil,
        logon: UUID = UUID(),
        // No default: constructing a store is now async, and a default argument
        // cannot await. Callers build the store first and inject it.
        localStore: any KeepTalkingLocalStore,
        keychain: any KeepTalkingKeychainStore = KeepTalkingInMemoryKeychainStore()
    ) {
        self.transport = transport
        self.config = config
        self.kvService = kvService
        self.wakeService = wakeService
        self.localStore = localStore
        self.keychain = keychain
        self.logon = logon
        self.blobStore = KeepTalkingBlobStore.makeDefault(for: localStore)
        self.threadWorkspaces = KeepTalkingThreadWorkspaceManager.makeDefault(for: localStore)
        livenessState = KeepTalkingContextLivenessState(
            localNode: config.node
        )
        let signals = KeepTalkingClientSignals()
        self.signals = signals
        self.onLog = { [log = signals.log] in log.send($0) }
        self.agentCoordinator = AgentCoordinator(runs: signals.agentRuns)
        self.voiceCallPresence = KeepTalkingVoiceCallPresenceRegistry(
            state: signals.voiceCallPresenceByContext,
            changes: signals.voiceCallPresenceChanges
        )
        let mcpCredentialStore = KeepTalkingMCPCredentialStore(keychain: keychain)
        self.mcpCredentialStore = mcpCredentialStore
        let acpCredentialStore = KeepTalkingACPCredentialStore(keychain: keychain)
        self.acpCredentialStore = acpCredentialStore
        self.mcpManager = MCPManager(
            nodeConfig: config,
            stdioTransportLauncher: stdioTransportLauncher,
            credentialStore: mcpCredentialStore
        )
        #if !os(iOS) && !os(tvOS) && !os(watchOS) && !os(visionOS)
        // Start capturing the login shell's environment (PATH from Homebrew,
        // nvm, cargo, …) now, off this thread, so the first stdio MCP server,
        // ACP agent or skill spawn doesn't wait for it. Cached per process.
        KeepTalkingLoginShellEnvironment.prewarm()
        #endif

        self.skillManager = SkillManager(
            nodeConfig: config,
            scriptExecutor: skillScriptExecutor
        )
        self.primitiveRegistry = primitiveRegistry
        self.primitiveActionManager = PrimitiveActionManager(
            registry: primitiveRegistry
        )
        self.semanticRetrievalActionManager = SemanticRetrievalActionManager(
            database: localStore.database
        )
        self.filesystemActionManager = FilesystemActionManager()
        #if os(macOS)
        self.scopeManager = ScopeManager(sandbox: SeatbeltSandbox())
        self.companionLink = KeepTalkingCompanionLink.shared
        self.acpManager = ACPManager(
            nodeConfig: config,
            stdioTransportLauncher: stdioTransportLauncher,
            credentialStore: acpCredentialStore
        )
        #endif

        // All stored properties are initialized above; [weak self] is safe from here on.
        // Inject the one-time-blob transfer bridge: filesystem get-file streams a
        // host file straight to the caller, encrypted and point-to-point — no
        // context attachment, no broadcast, no record.
        filesystemActionManager.bridgeBox.bridge = FilesystemTransferBridge(
            sendOneTimeBlob: { [weak self] fileURL, filename, mimeType, recipient in
                guard let self else {
                    throw FilesystemActionManagerError.blobBridgeNotConfigured
                }
                return try await self.sendOneTimeBlob(
                    fileURL: fileURL,
                    filename: filename,
                    mimeType: mimeType,
                    to: recipient
                )
            }
        )

        // Clear any decrypted/ciphertext OTB temp dirs orphaned by a prior run.
        // Once per process: the sweep deletes shared roots, so a later client
        // doing it again would delete staged bytes the existing clients own.
        KeepTalkingClient.pruneStaleOneTimeBlobTempDirsOnce()
        // Resolve the lazy delegation coordinator on the init thread so its first
        // touch can't race two concurrent callers, then wire the orchestrator-
        // summon seam, actor log handlers, and orphan workspace reap inside
        // `startupWork` so `awaitStartupWork()` and `deinit` cover all of it.
        _ = delegationCoordinator
        let coordinator = delegationCoordinator
        let skills = skillManager
        let mcps = mcpManager
        let logHandler = onLog
        let logSignal = signals.log
        startupWork = Task { [weak client = self, coordinator, skills, mcps, logHandler, logSignal] in
            await skills.setLogHandler(logHandler)
            await mcps.setLogHandler(logHandler)
            await coordinator.setOrchestratorSummon {
                [weak client, logSignal] contextID, prompt, _ in
                guard !Task.isCancelled, let client else { return }
                do {
                    let context = try await client.requireContext(contextID)
                    _ = try await client.runAI(prompt: prompt, in: context)
                } catch is CancellationError {
                    return
                } catch {
                    logSignal.send(
                        "[delegation] orchestrator summon failed context=\(contextID.uuidString.lowercased()) error=\(error.localizedDescription)"
                    )
                }
            }
            guard !Task.isCancelled, let client else { return }
            await client.reapOrphanThreadWorkspaces()
        }

        // Resolve the lazy connection and cached envelope handlers on the init
        // thread for the same reason as the delegation coordinator.
        _ = connection
        _ = envelopeHandlers
    }

    deinit {
        startupWork?.cancel()
        connection.disconnect()
        // `connection`'s weak `client` reference is already nil once `deinit`
        // begins, so run owner-side teardown directly here too.
        cleanupAfterDisconnect()
    }

    public func isNodeOnline(_ node: UUID) -> Bool {
        livenessState.isNodeOnline(node)
    }

    public func onlineNodeIDs() -> Set<UUID> {
        livenessState.onlineNodeIDs()
    }

    public func setActionApprovalHandler(
        _ handler: ActionApprovalHandler?
    ) {
        actionApprovalHandler = handler
    }

    public func setActionCreationHandler(
        _ handler: ActionCreationHandler?
    ) {
        actionCreationHandler = handler
    }

    public func setPrimitiveActionPostResultHandler(
        _ handler: PrimitiveActionPostResultHandler?
    ) {
        primitiveActionPostResultHandler = handler
    }

    public func setSemanticSearchCallback(_ callback: SemanticSearchCallback?) {
        semanticSearchCallback = callback
        Task { [semanticRetrievalActionManager] in
            await semanticRetrievalActionManager.setSearchCallback(callback)
        }
    }

    public func setWebSearchProvider(_ provider: WebSearchProvider?) {
        webSearchProvider = provider
    }

    public func setWebFetchProvider(_ provider: WebFetchProvider?) {
        webFetchProvider = provider
    }

    /// Installs the host's answer to "which models run this?" for work the
    /// node starts on its own: delegated actions and tasks, plugin ACT turns,
    /// planner ACT agents, and `runAI` calls without a configuration. Called
    /// at the moment the work runs, so a model switch applies to the next
    /// piece of work with no reconnect.
    public func setAgentConfigurationProvider(_ provider: AgentConfigurationProvider?) {
        agentConfigurationProvider = provider
    }

    /// Installs (or removes) what fetches link previews for messages this node
    /// sends — people's and its agents' alike. Receivers never fetch: the
    /// preview travels with the message.
    public func setLinkPreviewFetcher(_ fetcher: (any KeepTalkingLinkPreviewFetching)?) {
        linkPreviewFetcher = fetcher
    }

    /// Installs (or removes) the JavaScript runtime that backs the
    /// `kt_evaluate_js` meta tool. When `nil`, the tool returns a
    /// "runtime not configured" error to the agent on call.
    public func setJSRuntime(_ runtime: (any KeepTalkingJSRuntime)?) {
        jsRuntime = runtime
    }

    func notifyContextSync(_ event: KeepTalkingContextSyncEvent) async {
        signals.contextSyncEvents.send(event)
    }

    func notifyBlobAvailabilityChange(contextID: UUID, blobID: String) {
        signals.blobAvailabilityChanges.send(.init(contextID: contextID, blobID: blobID))
        if contextID == config.contextID {
            trackBackgroundTask { [weak client = self] in
                guard !Task.isCancelled, let client else { return }
                await client.offerWorkspaceStagesIfArrived(blobID: blobID)
            }
        }
    }

    /// Creates the default local store, preferring SQLite and falling back to memory.
    public static func makeDefaultLocalStore() async throws
        -> any KeepTalkingLocalStore
    {
        do {
            return try await KeepTalkingModelStore.make()
        } catch {
            return try await KeepTalkingInMemoryStore.make()
        }
    }

    /// Attaches this context to the process-wide transport and persists
    /// local node state. `lifecycle` reports every step; see
    /// `KeepTalkingClientConnection` for the sequence. Throws
    /// `KeepTalkingClientError.alreadyConnected` when already connected or
    /// connecting.
    ///
    /// Registering local action executors is intentionally NOT part of connect:
    /// a failing executor (e.g. an HTTP MCP server that needs re-auth) must never
    /// block connecting or pop a blocking auth prompt as a side effect of
    /// connecting. Callers that want executors live should invoke
    /// `registerLocalActionsInExecutors()` explicitly (the App and CLI do, off
    /// the connection path); the daemon opts out.
    public func connect() async throws {
        try await connection.connect()
    }

    /// Detaches this context from the shared transport and fails any pending
    /// remote requests. Synchronous: `lifecycle` reads `idle` when it
    /// returns. Silent on an already-idle client.
    public func disconnect() {
        connection.disconnect()
        cleanupAfterDisconnect()
    }

    /// Installs a callback for HTTP-based MCP authorization flows.
    public func setMCPHTTPAuthURLHandler(_ handler: MCPHTTPAuthURLHandler?) {
        mcpHTTPAuthURLHandler = handler
    }

    /// Installs a callback that resolves ACP `auth_required` challenges by
    /// choosing one of the agent's advertised auth methods.
    ///
    /// Triggered in-band: the agent rejects `session/new` with -32000, this
    /// handler picks a method, `authenticate` runs and `session/new` is retried —
    /// the same shape as MCP driving OAuth off a 401/403. The choice is
    /// remembered in the keychain, so the owner is asked once, not once per call.
    public func setACPAuthHandler(_ handler: ACPAuthHandler?) {
        acpAuthHandler = handler
        #if os(macOS)
        Task { [acpManager] in
            await acpManager.setAuthHandler(handler)
        }
        #endif
    }

    /// Installs a factory supplying a per-action `HTTPClientAuthorizer` so the MCP
    /// transport performs OAuth in-protocol (driven by 401/403 challenges) instead
    /// of a bespoke preflight gate. The provider is invoked with the action ID and
    /// the HTTP MCP endpoint, and returns the authorizer (or nil to skip).
    public func setMCPAuthorizerProvider(
        _ provider: (@Sendable (UUID, URL) async -> (any HTTPClientAuthorizer)?)?
    ) async {
        await mcpManager.setAuthorizerProvider(provider)
    }

    #if os(macOS)
    /// Installs a callback invoked when the agent requests creation of a new scoped action.
    ///
    /// The handler receives the request details (descriptor, reason, duration) and returns
    /// whether the request is approved and with what grant duration.
    public func setActionCreationApprovalHandler(
        _ handler: ScopeManager.ActionCreationApprovalHandler?
    ) {
        Task { [scopeManager] in
            await scopeManager.setApprovalHandler(handler)
        }
    }
    #endif

    @discardableResult
    func trackBackgroundTask(
        priority: TaskPriority? = nil,
        _ operation: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        let taskID = UUID()
        let tasks = backgroundTasks
        return tasks.withLockedValue { map in
            let task = Task(priority: priority) {
                defer {
                    tasks.withLockedValue { _ = $0.removeValue(forKey: taskID) }
                }
                await operation()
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

    func failPendingRequestsAfterDisconnect() {
        failAllPendingActionCalls(error: KeepTalkingClientError.clientDisconnected)
        failAllPendingActionCatalogRequests(error: KeepTalkingClientError.clientDisconnected)
        failAllPendingContextSync(error: KeepTalkingClientError.clientDisconnected)
    }

    func cleanupAfterDisconnect() {
        failPendingRequestsAfterDisconnect()
        cancelBackgroundTasks()
        orphanAttachments.withLockedValue { $0.removeAll() }
    }

    /// This context's traffic on the shared transport, for diagnostics and UI.
    public func runtimeStats() -> KeepTalkingRuntimeStats {
        connection.runtimeStats()
    }

    /// How this context's room is doing now. `signals.lifecycle.current.transport`
    /// is the last *reported* status; this is the live one. Recovery is the
    /// shared transport's job, never a client's.
    public func transportStatus() -> KeepTalkingTransportStatus {
        connection.transportStatus()
    }

    /// Call when the app returns to the foreground: folds the room's live
    /// status into `lifecycle` and announces this node to the room. Does
    /// nothing unless connected.
    public func refreshTransport() {
        connection.refreshTransport()
    }

    func isConnectionActive(_ generation: UInt64) -> Bool {
        connection.isConnectionActive(generation)
    }

    func isConnectionLifecycleActive(_ generation: UInt64) -> Bool {
        connection.isConnectionLifecycleActive(generation)
    }

    func debug(_ message: String) {
        onLog?("[client \(config.contextID.uuidString.prefix(8))] \(message)")
    }

    /// Waits for the background work `init` started against the store. Call
    /// it before shutting a store down under a live client (tests do); the
    /// app never does, it drops the client with the store.
    public func awaitStartupWork() async {
        await startupWork?.value
    }

    /// Wipes all local persisted state — drops Fluent tables and clears every
    /// keychain entry the SDK owns (group secrets, identity private keys,
    /// login credentials). The transport must be disconnected before calling.
    public func eraseLocalState() async throws {
        try await localStore.reset()
        try await keychain.deleteAll()
    }

    // MARK: - HTTP MCP credentials

    /// Persists the keychain-only credentials (request headers + client secret)
    /// for an HTTP MCP action. Never written to the action's database payload.
    public func storeMCPCredentials(
        actionID: UUID,
        _ credentials: KeepTalkingMCPCredentials
    ) async throws {
        try await mcpCredentialStore.store(credentials, actionID: actionID)
    }

    /// Reads the stored credentials for an HTTP MCP action, or `nil` if none.
    public func loadMCPCredentials(
        actionID: UUID
    ) async throws -> KeepTalkingMCPCredentials? {
        try await mcpCredentialStore.load(actionID: actionID)
    }

    /// Updates only the OAuth client secret for an action, preserving headers.
    public func setMCPClientSecret(
        actionID: UUID,
        _ secret: String?
    ) async throws {
        try await mcpCredentialStore.setClientSecret(secret, actionID: actionID)
    }

    /// Removes any stored credentials for an HTTP MCP action.
    public func deleteMCPCredentials(actionID: UUID) async throws {
        try await mcpCredentialStore.delete(actionID: actionID)
    }

    #if os(macOS)
    /// Runs the ACP `initialize` handshake against a bundle's command without
    /// saving anything, so the add/edit form can verify the agent when the owner
    /// clicks Done. Throws with the agent's stderr when the command is wrong or
    /// is not an ACP agent; otherwise reports how the agent authenticates and
    /// what a session lets you configure (model, effort, …).
    public func preflightACPAgent(
        bundle: KeepTalkingACPBundle
    ) async throws -> KeepTalkingACPAgentProbe {
        try await acpManager.preflightInitialize(bundle: bundle)
    }
    #endif

    // MARK: - ACP agent credentials

    /// Persists the keychain-only credentials (secret environment + the auth
    /// method last used) for an ACP action. Never written to the action's
    /// database payload, and never synced to peers.
    public func storeACPCredentials(
        actionID: UUID,
        _ credentials: KeepTalkingACPCredentials
    ) async throws {
        try await acpCredentialStore.store(credentials, actionID: actionID)
    }

    /// Reads the stored credentials for an ACP action, or `nil` if none.
    public func loadACPCredentials(
        actionID: UUID
    ) async throws -> KeepTalkingACPCredentials? {
        try await acpCredentialStore.load(actionID: actionID)
    }

    /// Forgets the remembered auth method so the next call re-prompts, leaving
    /// the stored environment intact. The ACP equivalent of signing out.
    public func clearACPAuthMethod(actionID: UUID) async throws {
        try await acpCredentialStore.setMethodID(nil, actionID: actionID)
    }

    /// Removes any stored credentials for an ACP action.
    public func deleteACPCredentials(actionID: UUID) async throws {
        try await acpCredentialStore.delete(actionID: actionID)
    }
}
