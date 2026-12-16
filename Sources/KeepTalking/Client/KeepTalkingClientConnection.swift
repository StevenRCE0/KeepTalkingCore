import Foundation
import NIOConcurrencyHelpers

/// The client's connection lifecycle, carved out of `KeepTalkingClient`.
///
/// The transport is process-wide (``KeepTalkingTransport``) and outlives the
/// client. Connecting **attaches** this client's context to it as a room;
/// disconnecting **detaches**. Nothing here starts, stops or restarts a
/// transport, and detaching is cheap, so teardown is synchronous.
///
/// The connection owns:
/// - the generation-tracked connect/disconnect state machine;
/// - the room's attachment and its events;
/// - the sync each member coming online runs;
/// - the two state signals derived from it: `lifecycle` and `presence`.
///
/// The state machine is a lock, not an actor, on purpose: an actor would make
/// `disconnect()` async (the app and CLI call it synchronously) and put an
/// executor hop in the realtime voice-datagram path. Everything the lock
/// guards lives in `State`, which is only reachable inside `withLockedValue`;
/// a helper that needs the lock held takes `inout State`, so "lock held" is
/// enforced by the type rather than a comment.
final class KeepTalkingClientConnection: Sendable {
    private let config: KeepTalkingConfig
    private let signals: KeepTalkingClientSignals
    private let transport: KeepTalkingTransport

    var lifecycle: KeepTalkingStateSignal<KeepTalkingClientLifecycle> { signals.lifecycle }
    var presence: KeepTalkingStateSignal<KeepTalkingClientPresence> { signals.presence }

    /// Everything the lifecycle lock guards.
    private struct State: Sendable {
        weak var client: KeepTalkingClient?
        var generation: UInt64 = 0
        var activeConnectGeneration: UInt64?
        var isConnected = false
        var attachment: (any KeepTalkingTransportAttachment)?
        var status: KeepTalkingTransportStatus = .offline
        var maintenanceTask: Task<Void, Never>?
        var postConnectTask: Task<Void, Never>?
        var presenceRevision: UInt64 = 0
        /// What arrived before the attachment was in place.
        var earlyEvents: [KeepTalkingTransportEvent] = []
        var eventTasks: [UUID: Task<Void, Never>] = [:]

        /// `generation` is the connect currently being brought up.
        func isCurrentConnect(_ generation: UInt64) -> Bool {
            self.generation == generation && activeConnectGeneration == generation
        }

        var isLive: Bool {
            activeConnectGeneration == generation || isConnected
        }

        func isLifecycleActive(_ generation: UInt64) -> Bool {
            self.generation == generation && isLive
        }

        /// Hands back every task to cancel and forgets them.
        mutating func takeTasks() -> [Task<Void, Never>] {
            defer {
                maintenanceTask = nil
                postConnectTask = nil
                earlyEvents.removeAll()
                eventTasks.removeAll()
            }
            var tasks = [maintenanceTask, postConnectTask].compactMap { $0 }
            tasks.append(contentsOf: eventTasks.values)
            return tasks
        }
    }

    private let state: NIOLockedValueBox<State>

    private var currentClient: KeepTalkingClient? {
        state.withLockedValue { $0.client }
    }

    init(client: KeepTalkingClient) {
        self.state = NIOLockedValueBox(State(client: client))
        self.config = client.config
        self.signals = client.signals
        self.transport = client.transport
    }

    // MARK: - Sending

    /// The room's attachment, while connecting or connected.
    private func attachment() throws -> any KeepTalkingTransportAttachment {
        guard let attachment = state.withLockedValue({ $0.attachment }) else {
            throw KeepTalkingTransportError.notAttached
        }
        return attachment
    }

    func send(_ envelope: any KeepTalkingEnvelope) throws {
        try attachment().send(envelope)
    }

    func sendDatagram(_ datagram: Data) throws {
        try attachment().sendDatagram(datagram)
    }

    func setListening(_ on: Bool) {
        try? attachment().setListening(on)
    }

    /// The room's status now; `.offline` when not attached.
    func transportStatus() -> KeepTalkingTransportStatus {
        (try? attachment().status()) ?? .offline
    }

    func runtimeStats() -> KeepTalkingRuntimeStats {
        (try? attachment().stats()) ?? .zero
    }

    // MARK: - Transport events

    @discardableResult
    private func trackEventTask(
        generation: UInt64,
        onDrop: (@Sendable () -> Void)? = nil,
        _ operation: @escaping @Sendable (KeepTalkingClient) async -> Void
    ) -> Task<Void, Never>? {
        let taskID = UUID()
        let stateBox = state
        return stateBox.withLockedValue { state in
            guard state.isLifecycleActive(generation) else { return nil }
            let task = Task {
                defer {
                    stateBox.withLockedValue { _ = $0.eventTasks.removeValue(forKey: taskID) }
                }
                guard !Task.isCancelled,
                    let client = stateBox.withLockedValue({ $0.isLifecycleActive(generation) ? $0.client : nil })
                else {
                    onDrop?()

                    return
                }

                await withKeepTalkingClient(client) { kt in
                    await operation(kt)
                }
            }
            state.eventTasks[taskID] = task
            return task
        }
    }

    /// Events from one attachment, tagged with the generation that attached
    /// it: anything from a superseded attachment is dropped.
    private func handle(_ event: KeepTalkingTransportEvent, generation: UInt64) {
        let isEarly = state.withLockedValue { state in
            guard state.isCurrentConnect(generation), state.attachment == nil else { return false }
            state.earlyEvents.append(event)
            return true
        }
        guard !isEarly, isConnectionLifecycleActive(generation) else { return }
        switch event {
            case .envelope(let envelope, _):
                trackEventTask(generation: generation) { kt in
                    await KeepTalkingTransferActuator.handleTransportEnvelope(envelope)(kt)
                }
            case .datagram(let datagram):
                guard let client = currentClient else { return }
                _ = client.activeVoiceSession?.receiveDatagram(datagram)
            case .presenceChanged(let presence):
                notePresence(presence, generation: generation)
            case .peerRerouted(let node):
                trackEventTask(generation: generation) { kt in
                    await KeepTalkingNodesActuator.dispatchMaintenance(
                        .nodesOnline([node]), generation: generation
                    )(kt)
                }
            case .readyToSend:
                trackEventTask(generation: generation) { kt in
                    await KeepTalkingMessagingActuator.drainOutbox()(kt)
                }
            case .statusChanged(let status):
                noteTransportStatus(status)
            case .log(let line):
                signals.log.send(line)
        }
    }

    private func notePresence(_ room: KeepTalkingRoomPresence, generation: UInt64) {
        let online = room.online.subtracting([config.node])
        let arrived = state.withLockedValue { state -> Set<UUID> in
            guard state.isLifecycleActive(generation), room.revision >= state.presenceRevision else { return [] }
            state.presenceRevision = room.revision
            var known = presence.current.onlineNodeIDs
            let arrived = online.subtracting(known)
            for node in known.subtracting(online).sorted(by: { $0.uuidString < $1.uuidString }) {
                known.remove(node)
                presence.send(.init(onlineNodeIDs: known, change: .offline(node)))
            }
            for node in arrived.sorted(by: { $0.uuidString < $1.uuidString }) {
                known.insert(node)
                presence.send(.init(onlineNodeIDs: known, change: .online(node)))
            }
            return arrived
        }
        currentClient?.voiceCallPresence.retainOnline(online.union([config.node]), in: config.contextID)
        guard !arrived.isEmpty else { return }
        trackEventTask(generation: generation) { kt in
            await KeepTalkingNodesActuator.dispatchMaintenance(.nodesOnline(arrived), generation: generation)(kt)
        }
    }

    // MARK: - Lifecycle state machine

    /// Reserves the next generation for a connect, or returns nil when one is
    /// already in flight or live.
    private func reserveConnect(_ state: inout State) -> UInt64? {
        guard state.activeConnectGeneration == nil, !state.isConnected else { return nil }
        state.generation &+= 1
        state.activeConnectGeneration = state.generation
        state.status = KeepTalkingTransportStatus(state: .connecting, path: nil)
        publishLifecycle(state, .connecting, cause: .connectRequested)
        return state.generation
    }

    private func ensureCurrentConnect(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard state.withLockedValue({ $0.isCurrentConnect(generation) }) else {
            throw CancellationError()
        }
    }

    func isConnectionActive(_ generation: UInt64) -> Bool {
        state.withLockedValue { $0.generation == generation && $0.isConnected }
    }

    func isConnectionLifecycleActive(_ generation: UInt64) -> Bool {
        state.withLockedValue { $0.isLifecycleActive(generation) }
    }

    /// Keeps the attachment, and takes in what it reported on the way, if
    /// `generation` is still the connect in flight; otherwise the caller
    /// detaches it.
    private func install(
        _ attachment: any KeepTalkingTransportAttachment,
        generation: UInt64
    ) -> Bool {
        let early = state.withLockedValue { state -> [KeepTalkingTransportEvent]? in
            guard state.isCurrentConnect(generation) else { return nil }
            defer { state.earlyEvents = [] }
            state.attachment = attachment
            state.presenceRevision = 0
            return state.earlyEvents
        }
        guard let early else { return false }
        early.forEach { handle($0, generation: generation) }
        return true
    }

    private func commitConnect(_ generation: UInt64) -> Bool {
        let status = transportStatus()
        return state.withLockedValue { state in
            guard state.isCurrentConnect(generation), let client = state.client else { return false }
            state.activeConnectGeneration = nil
            state.isConnected = true
            state.status = status
            state.maintenanceTask = KeepTalkingNodesActuator.makeMaintenanceTask(generation: generation)(client)
            state.postConnectTask = makePostConnectTask(generation: generation, kvService: client.kvService)
            publishLifecycle(state, .connected, cause: .connected)
            return true
        }
    }

    /// Ends the current generation: hands back the attachment and tasks to
    /// release outside the lock. Nil when there's nothing live to end.
    private func reserveDisconnect(
        _ state: inout State,
        ifConnecting expectedGeneration: UInt64?,
        cause: KeepTalkingClientLifecycle.Cause
    ) -> (attachment: (any KeepTalkingTransportAttachment)?, tasks: [Task<Void, Never>])? {
        if let expectedGeneration {
            guard state.isCurrentConnect(expectedGeneration) else { return nil }
        } else {
            guard state.isLive else { return nil }
        }
        state.generation &+= 1
        state.activeConnectGeneration = nil
        state.isConnected = false
        state.status = .offline
        defer { state.attachment = nil }
        publishLifecycle(state, .disconnecting, cause: cause)
        return (state.attachment, state.takeTasks())
    }

    /// Emits a lifecycle value from a locked `State`. Delivery is
    /// asynchronous, so emitting under the lock is safe.
    private func publishLifecycle(
        _ state: State,
        _ phase: KeepTalkingClientLifecycle.Phase,
        cause: KeepTalkingClientLifecycle.Cause
    ) {
        let live = phase == .connecting || phase == .connected
        lifecycle.send(
            .init(
                phase: phase,
                generation: state.generation,
                transport: live ? state.status : .offline,
                cause: cause
            )
        )
    }

    private func noteTransportStatus(_ status: KeepTalkingTransportStatus) {
        state.withLockedValue { state in
            guard state.isLive, state.status != status else { return }
            state.status = status
            // While connecting, the status is the connect's own business and
            // `connected` carries the live reading at commit.
            guard lifecycle.current.phase == .connected else { return }
            publishLifecycle(state, .connected, cause: .transportChanged)
        }
    }

    /// Re-reads the room after the process was suspended, when its status
    /// may have moved with no event to say so.
    func refreshTransport() {
        guard let attachment = state.withLockedValue({ $0.isConnected ? $0.attachment : nil }) else { return }
        noteTransportStatus(attachment.status())
    }

    // MARK: - Connect / disconnect

    /// Attaches the context to the process-wide transport and persists local
    /// node state.
    func connect() async throws {
        try Task.checkCancellation()
        guard currentClient != nil else { throw KeepTalkingClientError.clientDisconnected }
        guard let generation = state.withLockedValue({ reserveConnect(&$0) }) else {
            throw KeepTalkingClientError.alreadyConnected
        }
        try await performConnect(generation)
    }

    /// The connect sequence for an already reserved generation.
    private func performConnect(_ generation: UInt64) async throws {
        do {
            guard let client = currentClient else { throw KeepTalkingClientError.clientDisconnected }
            #if os(macOS)
            await client.acpManager.setAuthHandler(client.acpAuthHandler)
            #endif
            try await withKeepTalkingClient(client) { kt in
                try ensureCurrentConnect(generation)
                _ = try await KeepTalkingContextActuator.requireContext(
                    config.contextID
                )(kt.database)
                let secret = try await KeepTalkingNodesActuator.ensureGroupChatSecret(
                    for: config.contextID
                )(kt)
                try ensureCurrentConnect(generation)

                kt.sync.open(generation: generation)
                let attachment = try await transport.multiplexer.attach(
                    [KeepTalkingTransportRoom(contextID: config.contextID, nodeID: config.node, secret: secret)],
                    events: { [weak connection = self] _, event in
                        connection?.handle(event, generation: generation)
                    }
                )[0]
                guard install(attachment, generation: generation) else {
                    attachment.detach()
                    throw CancellationError()
                }
                try await KeepTalkingNodesActuator.persistMyNode()(kt)
                // Maintenance and post-connect tasks start here and inherit this binding.
                guard commitConnect(generation) else { throw CancellationError() }
            }
        } catch {
            endConnection(ifConnecting: generation, cause: .connectFailed(error.localizedDescription))
            throw error
        }
    }

    /// Detaches the context and fails any pending remote requests. Cheap and
    /// synchronous: the shared transport stays up for every other context.
    func disconnect() {
        endConnection(ifConnecting: nil, cause: .disconnectRequested)
    }

    /// Ends the live generation (or, with `ifConnecting`, only that connect
    /// in flight): detaches, cancels the connection's tasks, fails pending
    /// requests, and reads `disconnecting → idle`.
    private func endConnection(ifConnecting generation: UInt64?, cause: KeepTalkingClientLifecycle.Cause) {
        let reserved = state.withLockedValue {
            reserveDisconnect(&$0, ifConnecting: generation, cause: cause)
        }
        guard let reserved else { return }
        let (attachment, tasks) = reserved
        tasks.forEach { $0.cancel() }
        attachment?.detach()
        if let client = currentClient {
            client.cleanupAfterDisconnect()
        }
        state.withLockedValue { state in
            publishLifecycle(state, .idle, cause: cause == .disconnectRequested ? .tornDown : cause)
            resetPresence()
        }
    }

    /// Moves a live client to a new room: the context's secret changed (a
    /// join replaced it), and the secret addresses the room. Detach and
    /// attach again on the same client, so nothing that captured it is lost.
    func reattachIfConnected() async throws {
        guard let client = currentClient else { throw KeepTalkingClientError.clientDisconnected }
        let reserved = state.withLockedValue {
            state -> (UInt64, (any KeepTalkingTransportAttachment)?, [Task<Void, Never>])? in
            guard state.isConnected else { return nil }
            defer { state.attachment = nil }
            state.isConnected = false
            state.generation &+= 1
            state.activeConnectGeneration = state.generation
            state.status = KeepTalkingTransportStatus(state: .connecting, path: nil)
            publishLifecycle(state, .connecting, cause: .connectRequested)
            return (state.generation, state.attachment, state.takeTasks())
        }
        guard let reserved else { return }
        let (generation, attachment, tasks) = reserved
        tasks.forEach { $0.cancel() }
        // Outside our lock: a detach can report to other rooms' clients.
        attachment?.detach()
        client.failPendingRequestsAfterDisconnect()
        resetPresence()
        try await performConnect(generation)
    }

    /// The next connect then sees everyone come online again, which is what
    /// syncs after a reconnect.
    private func resetPresence() {
        if !presence.current.onlineNodeIDs.isEmpty {
            presence.send(.init(onlineNodeIDs: [], change: .reset))
        }
    }

    // MARK: - Connected tasks

    private func makePostConnectTask(
        generation: UInt64,
        kvService: (any KeepTalkingKVService)?
    ) -> Task<Void, Never> {
        Task { [weak connection = self, state, config, signals] in
            guard let connection,
                let client = state.withLockedValue({
                    ($0.generation == generation && $0.isConnected) ? $0.client : nil
                })
            else { return }
            await withKeepTalkingClient(client) { kt in
                await KeepTalkingNodesActuator.dispatchMaintenance(
                    .connected,
                    generation: generation
                )(kt)
                guard !Task.isCancelled, connection.isConnectionActive(generation), kvService != nil,
                    kt.identity.claimNodeIDRegistration()
                else { return }
                do {
                    try await KeepTalkingNodesActuator.registerCurrentNodeID()(kt)
                } catch {
                    kt.identity.releaseNodeIDRegistration()
                    guard !Task.isCancelled else { return }
                    signals.log.send(
                        "[client \(config.contextID.uuidString.prefix(8))] [kv] KV registration failed: \(error)")
                }
            }
        }
    }
}
