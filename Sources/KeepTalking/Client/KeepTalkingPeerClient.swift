#if canImport(IrohLib)
import FluentKit
import Foundation
import NIOConcurrencyHelpers

public enum KeepTalkingPeerClientError: LocalizedError {
    case notStarted
    case stopped
    case catalogTimeout(UUID)
    case inviteNotForThisDevice
    case inviteExpired
    case inviteFromThisDevice
    case inviteRefused
    case inviteDeclined
    case alreadyTrusted
    case alreadyTrustedByInviter
    case noExecutor
    case notOwnedDevice(UUID)
    case hostOffline(UUID)
    case remoteActionRefused(String)

    public var errorDescription: String? {
        switch self {
            case .notStarted: return "The peer client isn't running."
            case .stopped: return "The peer client stopped."
            case .catalogTimeout(let id): return "No catalog answer for request \(id)."
            case .inviteNotForThisDevice: return "The invite was made for another device."
            case .inviteExpired: return "The invite has expired."
            case .inviteFromThisDevice: return "This invite was made on this device."
            case .inviteRefused: return "The invite was already used or withdrawn."
            case .inviteDeclined: return "The inviter declined."
            case .alreadyTrusted: return "This device already trusts the inviter. Revoke that trust to connect again."
            case .alreadyTrustedByInviter:
                return "The inviter already trusts this device. They need to revoke that trust to connect again."
            case .noExecutor: return "No executor is ready on this device."
            case .notOwnedDevice(let id): return "\(id) isn't one of this account's devices."
            case .hostOffline(let id): return "\(id) can't be reached."
            case .remoteActionRefused(let reason): return reason
        }
    }
}

public final class KeepTalkingPeerClient: @unchecked Sendable {
    public enum Revocation: Sendable {
        case dryRun
        case revoke
    }

    typealias Host = KeepTalkingIrohDirectHost
    public typealias Executor = @Sendable (_ contextID: UUID) async -> KeepTalkingClient?

    static let noContext = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    public let identity: KeepTalkingIdentity
    public var localNodeID: UUID { identity.node }
    public let signals = KeepTalkingPeerSignals()

    var localStore: any KeepTalkingLocalStore { identity.localStore }
    var keychain: any KeepTalkingKeychainStore { identity.keychain }
    let runtime: KeepTalkingActionRuntime
    private let transport: KeepTalkingTransport
    private let configuration: Host.Configuration
    private let executor: Executor
    let wakeService: KeepTalkingWakeService?
    let inviteBook: KeepTalkingPeerInviteBook
    let state = NIOLockedValueBox(State())
    private let recentLines = NIOLockedValueBox<[String]>([])
    let transactionDigestResults = KeepTalkingSyncResponseRegistry<KeepTalkingDirectTransactionDigestResult>()
    let transactionPageResults = KeepTalkingSyncResponseRegistry<KeepTalkingDirectTransactionPageResult>()
    let remoteActionResults = KeepTalkingSyncResponseRegistry<KeepTalkingRemoteActionResult>()

    struct State {
        var host: Host?
        var events: Task<Void, Never>?
        var relationships: [UUID: KeepTalkingRelationship] = [:]
        var catalogWaiters: [UUID: CheckedContinuation<(KeepTalkingActionCatalogResult, Host.Path), any Error>] = [:]
        var revocation: Revocation = .dryRun
        var work: [UUID: Task<Void, Never>] = [:]
        var settledInvites: [UUID: SettledInvite] = [:]
        var acceptances: [UUID: Task<Void, Never>] = [:]
        var ownedStates: [UUID: KeepTalkingOwnedDeviceState] = [:]
        var ownedStatePending = false
        var deviceWakeHandles: [KeepTalkingPushWakeHandle] = []
        var actionRunsSubscription: KeepTalkingSignalSubscription?
        var actionRunsPending = false
        var aliasContextsSubscription: KeepTalkingSignalSubscription?
        var aliasContextsPending = false
        var sharedActionRuns: [KeepTalkingActionRun] = []
        var actionRunRevisions: [UUID: UInt64] = [:]
        var peerReloads: UInt64 = 0
        var stopped = false
    }

    init(
        identity: KeepTalkingIdentity,
        transport: KeepTalkingTransport,
        configuration: Host.Configuration,
        wakeService: KeepTalkingWakeService? = nil,
        executor: @escaping Executor
    ) {
        self.identity = identity
        self.transport = transport
        self.configuration = configuration
        runtime = identity.runtime
        self.wakeService = wakeService
        self.executor = executor
        inviteBook = KeepTalkingPeerInviteBook(
            nodeID: identity.node,
            keychain: identity.keychain
        ) { [signals] in signals.invites.send($0) }
    }

    public convenience init(
        identity: KeepTalkingIdentity,
        transport: KeepTalkingTransport,
        relayURL: String?,
        wakeService: KeepTalkingWakeService?,
        executor: @escaping Executor
    ) {
        self.init(
            identity: identity,
            transport: transport,
            configuration: .init(relayURL: relayURL),
            wakeService: wakeService,
            executor: executor
        )
    }

    public var revocation: Revocation {
        get { state.withLockedValue { $0.revocation } }
        set { state.withLockedValue { $0.revocation = newValue } }
    }

    // MARK: - Lifecycle

    public func start() async throws {
        guard state.withLockedValue({ $0.host == nil && !$0.stopped }) else { return }
        signals.lifecycle.send(.init(state: .starting))
        do {
            let host = Host(localNodeID: localNodeID, configuration: configuration, pairTransport: transport)
            let installed = state.withLockedValue { state -> Bool in
                guard state.host == nil, !state.stopped else { return false }
                state.host = host
                state.events = Task { [weak self, events = host.events] in
                    for await event in events {
                        await self?.handle(event, from: host)
                    }
                }

                return true
            }
            guard installed else { return }
            transport.multiplexer.observeNetworkChanges(localNodeID) { [weak host] in
                await host?.networkChanged()
            }
            try await host.start()
            runtime.attach(self)
            shareActionRuns()
            try await reloadPeers()
            await seedTransactions()
            applyWaitingAliases()
            await processUnappliedTransactions()
            await resumeInvites()
            signals.lifecycle.send(.init(state: .running))
        } catch {
            signals.lifecycle.send(.init(state: .failed(error.localizedDescription)))
            throw error
        }
    }

    public func stop() async {
        let (host, events, waiters, work) = state.withLockedValue { state in
            state.stopped = true
            defer {
                state.host = nil
                state.events = nil
                state.catalogWaiters = [:]
                state.work = [:]
                state.acceptances = [:]
                state.settledInvites = [:]
                state.ownedStates = [:]
            }

            return (
                state.host, state.events, Array(state.catalogWaiters.values),
                Array(state.work.values) + Array(state.acceptances.values)
            )
        }
        waiters.forEach { $0.resume(throwing: KeepTalkingPeerClientError.stopped) }
        runtime.detach(self)
        state.withLockedValue { state in
            defer {
                state.actionRunsSubscription = nil
                state.aliasContextsSubscription = nil
            }
            return [state.actionRunsSubscription, state.aliasContextsSubscription]
        }.forEach { $0?.cancel() }
        runtime.actionCallCoordinator.failAllPending(error: KeepTalkingPeerClientError.stopped)
        transactionDigestResults.close(error: KeepTalkingPeerClientError.stopped)
        transactionPageResults.close(error: KeepTalkingPeerClientError.stopped)
        remoteActionResults.close(error: KeepTalkingPeerClientError.stopped)
        signals.ownedDeviceStates.send([:])
        dropActionRuns(exceptFrom: [])
        events?.cancel()
        for task in work {
            task.cancel()
            await task.value
        }
        transport.multiplexer.observeNetworkChanges(localNodeID, nil)
        await host?.shutdown()
        signals.lifecycle.send(.init(state: .stopped))
    }

    public func reloadPeers() async throws {
        let reload = state.withLockedValue { state -> UInt64 in
            state.peerReloads += 1
            return state.peerReloads
        }
        let entries = try await KeepTalkingNodesActuator.directPeers(
            localNodeID: localNodeID,
            keychain: keychain
        )(localStore.database)
        let host = state.withLockedValue { state -> Host? in
            guard state.peerReloads == reload else { return nil }
            state.relationships = Dictionary(entries.map { ($0.nodeID, $0.relationship) }, uniquingKeysWith: { $1 })
            state.ownedStates = state.ownedStates.filter { state.relationships[$0.key] == .owner }

            return state.host
        }
        guard let host else { return }
        host.setPeers(
            entries.map {
                Host.Peer(
                    nodeID: $0.nodeID,
                    remotePublicKey: $0.remotePublicKey,
                    localPrivateKey: $0.localPrivateKey,
                    keepWarm: $0.relationship == .owner
                )
            }
        )
        publishOnline(host)
        log("allowlist: \(entries.count) peer(s)")
        signals.ownedDeviceStates.send(ownedDeviceStates)
        localStateChanged()
    }

    // MARK: - Catalog

    public func requestActionCatalog(
        from nodeID: UUID,
        queries: [KeepTalkingActionCatalogQuery],
        contextID: UUID? = nil,
        timeout: Duration = .seconds(15)
    ) async throws -> KeepTalkingActionCatalogResult {
        try await catalog(from: nodeID, queries: queries, contextID: contextID, timeout: timeout).0
    }

    func catalog(
        from nodeID: UUID,
        queries: [KeepTalkingActionCatalogQuery],
        contextID: UUID?,
        timeout: Duration
    ) async throws -> (KeepTalkingActionCatalogResult, Host.Path) {
        let request = KeepTalkingActionCatalogRequest(
            contextID: contextID ?? Self.noContext,
            callerNodeID: localNodeID,
            targetNodeID: nodeID,
            queries: queries
        )
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            self?.failCatalog(request.id, KeepTalkingPeerClientError.catalogTimeout(request.id))
        }
        defer { timer.cancel() }

        return try await withCheckedThrowingContinuation { continuation in
            let registered = state.withLockedValue { state -> Bool in
                guard !state.stopped else { return false }
                state.catalogWaiters[request.id] = continuation

                return true
            }
            guard registered else {
                continuation.resume(throwing: KeepTalkingPeerClientError.stopped)
                return
            }
            do {
                try send(request, to: nodeID)
            } catch {
                failCatalog(request.id, error)
            }
        }
    }

    private func resolveCatalog(_ result: KeepTalkingActionCatalogResult, via path: Host.Path) {
        let waiter = state.withLockedValue { $0.catalogWaiters.removeValue(forKey: result.requestID) }
        waiter?.resume(returning: (result, path))
    }

    private func failCatalog(_ requestID: UUID, _ error: any Error) {
        let waiter = state.withLockedValue { $0.catalogWaiters.removeValue(forKey: requestID) }
        waiter?.resume(throwing: error)
    }

    // MARK: - Sending and receiving

    func send(_ envelope: any KeepTalkingEnvelope, to nodeID: UUID) throws {
        let payload = try KeepTalkingEnvelopePacket.encode(envelope)
        try requireHost().send(payload, to: nodeID, lane: envelope.kind.lane)
    }

    private func requireHost() throws -> Host {
        guard let host = state.withLockedValue({ $0.host }) else { throw KeepTalkingPeerClientError.notStarted }

        return host
    }

    private func handle(_ event: Host.Event, from host: Host) async {
        switch event {
            case .received(let nodeID, _, let payload, let path):
                receive(payload, from: nodeID, via: path)
            case .trustFailed(let nodeID, let failure):
                await trustFailed(nodeID, failure)
            case .trusted(let nodeID, let path):
                log("\(Self.short(nodeID)) trusted via \(path.rawValue)")
                spawn { client in
                    client.sendActionRuns(to: nodeID)
                    await client.sendOwnedState(to: nodeID)
                    await client.syncTransactions(with: nodeID)
                    await client.processUnappliedTransactions()
                    await client.requestMissingAliasImages()
                }
            case .closed(let nodeID, let reason):
                log("\(Self.short(nodeID)) direct link closed: \(reason)")
            case .dialFailed(let nodeID, let reason):
                log("\(Self.short(nodeID)) dial failed: \(reason)")
        }
        publishOnline(host)
    }

    private func receive(_ payload: Data, from nodeID: UUID, via path: Host.Path) {
        guard let envelope = try? KeepTalkingEnvelopePacket.decode(payload) else {
            log("undecodable envelope from \(Self.short(nodeID))")
            return
        }
        guard let gate = envelope.kind.directPeerGate else {
            log("refused \(envelope.kind.rawValue) from \(Self.short(nodeID)): not a direct kind")
            return
        }
        guard let relationship = state.withLockedValue({ $0.relationships[nodeID] }), gate.admits(relationship)
        else {
            log("refused \(envelope.kind.rawValue) from \(Self.short(nodeID)): relationship")
            return
        }
        switch envelope {
            case let request as KeepTalkingActionCatalogRequest:
                guard request.callerNodeID == nodeID, request.targetNodeID == localNodeID else {
                    log("refused catalog request from \(Self.short(nodeID)): mismatched nodes")
                    return
                }
                spawn { client in
                    let result = await client.answerCatalog(request)
                    do {
                        try client.send(result, to: nodeID)
                    } catch {
                        client.log("catalog answer to \(Self.short(nodeID)) failed: \(error.localizedDescription)")
                    }
                }
            case let result as KeepTalkingActionCatalogResult:
                guard result.callerNodeID == localNodeID, result.targetNodeID == nodeID else {
                    log("refused catalog result from \(Self.short(nodeID)): mismatched nodes")
                    return
                }
                resolveCatalog(result, via: path)
            case let request as KeepTalkingActionCallRequest:
                guard request.callerNodeID == nodeID, request.targetNodeID == localNodeID else {
                    log("refused call request from \(Self.short(nodeID)): mismatched nodes")
                    return
                }
                spawn { await $0.runIncomingCall(request, from: nodeID) }
            case let acknowledgement as KeepTalkingRequestAck:
                guard acknowledgement.kind == .actionCall, acknowledgement.callerNodeID == localNodeID,
                    acknowledgement.targetNodeID == nodeID
                else {
                    log("refused call acknowledgement from \(Self.short(nodeID)): mismatched nodes")
                    return
                }
                _ = runtime.actionCallCoordinator.resolveAcknowledgement(acknowledgement)
            case let result as KeepTalkingActionCallResult:
                guard result.callerNodeID == localNodeID, result.targetNodeID == nodeID else {
                    log("refused call result from \(Self.short(nodeID)): mismatched nodes")
                    return
                }
                runtime.prefetchOneTimeBlobs(result.outputTransfers ?? [], from: nodeID)
                _ = runtime.actionCallCoordinator.resolveResult(result)
            case let blob as KeepTalkingOneTimeBlobEnvelope:
                switch blob {
                    case .pull(let transferID, let fromChunk, let count):
                        spawn { await $0.serveOneTimeBlob(transferID, fromChunk: fromChunk, count: count, to: nodeID) }
                    case .unavailable(let transferID):
                        spawn { await $0.runtime.oneTimeBlobUnavailable(transferID, from: nodeID) }
                }
            case let chunk as KeepTalkingOneTimeBlobChunk:
                spawn { await $0.runtime.receiveOneTimeBlobChunk(chunk, from: nodeID) }
            case let transfer as KeepTalkingBlobTransferEnvelope:
                guard transfer.context == contextID, transfer.sender == nodeID else {
                    log("refused blob transfer from \(Self.short(nodeID)): mismatched nodes")
                    return
                }
                spawn { await KeepTalkingTransferActuator.handleBlobTransferEnvelope(transfer)($0) }
            case let chunk as KeepTalkingBlobChunkEnvelope:
                guard chunk.context == contextID, chunk.sender == nodeID else {
                    log("refused blob chunk from \(Self.short(nodeID)): mismatched nodes")
                    return
                }
                spawn { await KeepTalkingTransferActuator.handleBlobChunk(chunk)($0) }
            case let request as KeepTalkingOwnedContextJoinRequest:
                spawn { await $0.answerJoinRequest(request, from: nodeID) }
            case let bundle as KeepTalkingOwnedContextJoinBundle:
                spawn { await $0.acceptJoins(bundle, from: nodeID) }
            case let sync as KeepTalkingDirectTransactionSyncEnvelope:
                spawn { await $0.receiveTransactionSync(sync, from: nodeID) }
            case let ownedState as KeepTalkingOwnedDeviceState:
                spawn { await $0.receiveOwnedState(ownedState, from: nodeID) }
            case let executions as KeepTalkingOwnedDeviceExecutions:
                receiveActionRuns(executions, from: nodeID)
            case let remoteAction as KeepTalkingRemoteActionEnvelope:
                spawn { await $0.receiveRemoteAction(remoteAction, from: nodeID) }
            case let share as KeepTalkingPlanShareEnvelope:
                signals.planShares.send(KeepTalkingPlanShareDelivery(nodeID: nodeID, envelope: share))
            default:
                log("no direct handler for \(envelope.kind.rawValue) via \(path.rawValue)")
        }
    }

    // MARK: - Actions

    /// Nil for a conversation this device doesn't hold.
    func executor(for contextID: UUID) async -> KeepTalkingClient? {
        guard (try? await KeepTalkingContext.find(contextID, on: localStore.database)) != nil else { return nil }

        return await executor(contextID)
    }

    private func answerCatalog(_ request: KeepTalkingActionCatalogRequest) async -> KeepTalkingActionCatalogResult {
        await KeepTalkingActionsActuator.answerDirectActionCatalogRequest(request)(identity)
    }

    private func runIncomingCall(_ request: KeepTalkingActionCallRequest, from nodeID: UUID) async {
        guard let client = await executor(for: request.contextID) else {
            log("call \(Self.short(request.id)) from \(Self.short(nodeID)) refused: no executor")
            try? send(
                KeepTalkingActionsActuator.actionCallErrorResult(request, error: KeepTalkingPeerClientError.noExecutor),
                to: nodeID
            )
            return
        }
        await withKeepTalkingClient(client) { kt in
            KeepTalkingTransferActuator.prefetchOneTimeBlobs(for: request)(kt)
            do {
                try await KeepTalkingActionsActuator.handleIncomingActionCallRequest(request)(kt)
            } catch {
                log("call \(Self.short(request.id)) from \(Self.short(nodeID)) failed: \(error.localizedDescription)")
            }
        }
    }

    private func serveOneTimeBlob(_ transferID: UUID, fromChunk: Int, count: Int, to nodeID: UUID) async {
        do {
            try await runtime.serveOneTimeBlob(transferID, fromChunk: fromChunk, count: count, to: nodeID, over: self)
        } catch KeepTalkingOneTimeBlobError.unavailable {
            try? send(KeepTalkingOneTimeBlobEnvelope.unavailable(transferID: transferID), to: nodeID)
        } catch {
            log(
                "one-time blob \(Self.short(transferID)) to \(Self.short(nodeID)) failed: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Owned contexts

    static let maxJoinsPerRequest = 200

    private func answerJoinRequest(_ request: KeepTalkingOwnedContextJoinRequest, from nodeID: UUID) async {
        do {
            let database = localStore.database
            var joins: [KeepTalkingOwnedContextJoin] = []
            for contextID in request.contextIDs.prefix(Self.maxJoinsPerRequest) {
                guard let context = try await KeepTalkingContext.find(contextID, on: database),
                    let secret = try await keychain.get(.groupSecret(contextID: contextID)), !secret.isEmpty
                else { continue }
                let name = try? await KeepTalkingNodesActuator.alias(for: .context(contextID))(database)
                joins.append(
                    KeepTalkingOwnedContextJoin(
                        contextID: contextID,
                        groupSecret: secret,
                        name: name ?? nil,
                        updatedAt: context.updatedAt
                    )
                )
            }
            try send(KeepTalkingOwnedContextJoinBundle(joins: joins), to: nodeID)
            log("sent \(joins.count) conversation(s) to \(Self.short(nodeID))")
        } catch {
            log("answering \(Self.short(nodeID))'s join request failed: \(error.localizedDescription)")
        }
    }

    private func acceptJoins(_ bundle: KeepTalkingOwnedContextJoinBundle, from nodeID: UUID) async {
        do {
            let database = localStore.database
            let wanted = try await wantedJoins()
            for join in bundle.joins where wanted.contains(join.contextID) && !join.groupSecret.isEmpty {
                guard try await KeepTalkingContext.find(join.contextID, on: database) == nil else { continue }
                signals.ownedContextChanges.send(.joined(join))
                log("joining \(Self.short(join.contextID)) from \(Self.short(nodeID))")
            }
        } catch {
            log("accepting conversations from \(Self.short(nodeID)) failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Trust

    private func trustFailed(_ nodeID: UUID, _ failure: Host.TrustFailure) async {
        switch revocation {
            case .dryRun:
                log("would revoke \(Self.short(nodeID)): \(failure.rawValue)")
            case .revoke:
                do {
                    try await KeepTalkingNodesActuator.revokeDirectTrust(
                        of: nodeID,
                        localNodeID: localNodeID
                    )(localStore.database)
                    log("revoked \(Self.short(nodeID)): \(failure.rawValue)")
                    try await reloadPeers()
                } catch {
                    log("revoking \(Self.short(nodeID)) failed: \(error.localizedDescription)")
                }
        }
    }

    // MARK: - Helpers

    private func publishOnline(_ host: Host) {
        let online = Set(host.snapshot().filter { $0.phase == .trusted || $0.sfuPhase == .trusted }.map(\.nodeID))
        _ = signals.onlinePeerNodeIDs.send(online)
        dropActionRuns(exceptFrom: online)
    }

    @discardableResult
    func spawn(_ operation: @escaping @Sendable (KeepTalkingPeerClient) async -> Void) -> Task<Void, Never> {
        state.withLockedValue { state in
            guard !state.stopped else { return Task {} }
            let id = UUID()
            let task = Task { [weak self] in
                guard let self else { return }
                await operation(self)
                _ = self.state.withLockedValue { $0.work.removeValue(forKey: id) }
            }
            state.work[id] = task
            return task
        }
    }

    func onlineOwners() -> [UUID] {
        let online = signals.onlinePeerNodeIDs.current
        return state.withLockedValue { state in
            state.relationships.filter { $0.value == .owner && online.contains($0.key) }.map(\.key)
        }
    }

    func isOwner(_ nodeID: UUID) -> Bool {
        state.withLockedValue { $0.relationships[nodeID] } == .owner
    }

    func log(_ text: String) {
        signals.log.send("[peer] \(text)")
        recentLines.withLockedValue { lines in
            lines.append(text)
            if lines.count > 300 { lines.removeFirst(lines.count - 300) }
        }
    }

    static func short(_ nodeID: UUID) -> String {
        String(nodeID.uuidString.prefix(8))
    }
}

extension KeepTalkingPeerClient: KeepTalkingDirectChannel {
    func isLinked(to nodeID: UUID) -> Bool {
        signals.onlinePeerNodeIDs.current.contains(nodeID)
    }
}

// MARK: - Lab

@_spi(TransportLab)
public struct KeepTalkingPeerLabSnapshot: Sendable {
    public struct Peer: Sendable, Identifiable {
        public var id: UUID { nodeID }
        public let nodeID: UUID
        public let relationship: String
        public let localEndpointID: String?
        public let remoteEndpointID: String?
        public let epochs: [UInt64]
        public let direct: String
        public let side: String?
        public let directPath: String?
        public let sfu: String
        public let forcedSFU: Bool
    }

    public let currentEpoch: UInt64
    public let relayURL: String?
    public let protocolVersion: UInt8
    public let peers: [Peer]
    public let clientLog: [String]
    public let hostLog: [String]
}

@_spi(TransportLab)
public struct KeepTalkingPeerCatalogProbe: Sendable {
    public let roundTrip: Duration
    public let path: String?
    public let queries: Int
    public let items: Int
    public let failedItems: Int
    public let error: String?
}

@_spi(TransportLab)
public enum KeepTalkingPeerLabFault: String, Sendable, CaseIterable, Identifiable {
    case wrongPublicKey
    case wrongProtocolVersion
    case garbageOnPairTopic

    public var id: String { rawValue }
}

@_spi(TransportLab)
extension KeepTalkingPeerClient {
    public func labSnapshot() -> KeepTalkingPeerLabSnapshot? {
        let (host, relationships) = state.withLockedValue { ($0.host, $0.relationships) }
        guard let host else { return nil }
        let peers = host.snapshot()
            .sorted { $0.nodeID.uuidString < $1.nodeID.uuidString }
            .map { status in
                KeepTalkingPeerLabSnapshot.Peer(
                    nodeID: status.nodeID,
                    relationship: relationships[status.nodeID]?.rawValue ?? "unknown",
                    localEndpointID: status.localEndpointID.map(Self.hex),
                    remoteEndpointID: status.remoteEndpointID.map(Self.hex),
                    epochs: status.epochs,
                    direct: status.phase.rawValue,
                    side: status.side,
                    directPath: status.isDirect.map { $0 ? "direct ip" : "relay" },
                    sfu: status.sfuPhase.rawValue,
                    forcedSFU: status.forcedSFU
                )
            }

        return KeepTalkingPeerLabSnapshot(
            currentEpoch: host.currentEpoch,
            relayURL: configuration.relayURL,
            protocolVersion: KeepTalkingDirectCrypto.protocolVersion,
            peers: peers,
            clientLog: recentLines.withLockedValue { $0 },
            hostLog: host.recentLog()
        )
    }

    public func labDial(_ nodeID: UUID) throws {
        try labHost().dial(nodeID)
    }

    public func labDrop(_ nodeID: UUID) throws {
        try labHost().drop(nodeID)
    }

    public func labSetForcedSFU(_ forced: Bool, for nodeID: UUID) throws {
        try labHost().setForcedSFU(forced, for: nodeID)
    }

    public func labInject(_ fault: KeepTalkingPeerLabFault, to nodeID: UUID) throws {
        let mapped: Host.Fault =
            switch fault {
                case .wrongPublicKey: .wrongPublicKey
                case .wrongProtocolVersion: .wrongProtocolVersion
                case .garbageOnPairTopic: .garbageOnPairTopic
            }
        try labHost().inject(mapped, to: nodeID)
    }

    public func labProbeCatalog(_ nodeID: UUID, contextID: UUID? = nil) async -> KeepTalkingPeerCatalogProbe {
        let queries = (try? await Self.catalogQueries(for: nodeID, on: localStore.database)) ?? []
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let (result, path) = try await catalog(
                from: nodeID,
                queries: queries,
                contextID: contextID,
                timeout: .seconds(15)
            )

            return KeepTalkingPeerCatalogProbe(
                roundTrip: clock.now - started,
                path: path.rawValue,
                queries: queries.count,
                items: result.items.count,
                failedItems: result.items.filter(\.isError).count,
                error: result.isError ? (result.errorMessage ?? "error") : nil
            )
        } catch {
            return KeepTalkingPeerCatalogProbe(
                roundTrip: clock.now - started,
                path: nil,
                queries: queries.count,
                items: 0,
                failedItems: 0,
                error: error.localizedDescription
            )
        }
    }

    private func labHost() throws -> Host {
        guard let host = state.withLockedValue({ $0.host }) else { throw KeepTalkingPeerClientError.notStarted }

        return host
    }

    private static func catalogQueries(
        for nodeID: UUID,
        on database: any Database
    ) async throws -> [KeepTalkingActionCatalogQuery] {
        try await KeepTalkingAction.query(on: database)
            .filter(\.$node.$id == nodeID)
            .all()
            .compactMap { action -> KeepTalkingActionCatalogQuery? in
                guard let actionID = action.id else { return nil }
                switch action.payload {
                    case .mcpBundle: return .init(actionID: actionID, kind: .mcpTools)
                    case .plugin: return .init(actionID: actionID, kind: .pluginKind)
                    case .skill: return .init(actionID: actionID, kind: .skillMetadata)
                    case .filesystem: return .init(actionID: actionID, kind: .filesystemTools)
                    default: return nil
                }
            }
    }

    private static func hex(_ bytes: Data) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
#endif
