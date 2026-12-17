import Foundation
import NIOConcurrencyHelpers

/// How a followed conversation is doing, with or without a client.
public struct KeepTalkingConversationStatus: Sendable, Equatable {
    public var transport = KeepTalkingTransportStatus(state: .connecting, path: nil)
    public var onlineNodeIDs: Set<UUID> = []
}

public struct KeepTalkingConversationArrival: Sendable, Equatable {
    public let contextID: UUID
    public let nodeID: UUID
}

/// Every conversation this identity follows, on one transport.
///
/// Each has one room there for as long as it's followed, which keeps who is
/// online and syncs. An active client takes what arrives; without one,
/// ``KeepTalkingBackgroundConversation`` does. Activating a client never
/// touches the network.
public final class KeepTalkingFollowedConversations: Sendable {
    public let identity: KeepTalkingIdentity
    /// What arrives for conversations without a client.
    public let signals = KeepTalkingClientSignals()
    public let statuses = KeepTalkingStateSignal<[UUID: KeepTalkingConversationStatus]>([:])
    public let arrivals = KeepTalkingSignal<KeepTalkingConversationArrival>()

    private let upstream: KeepTalkingTransport
    private let makeConfig: @Sendable (UUID) -> KeepTalkingConfig
    private let openClient: @Sendable (UUID) async throws -> Void
    private let state = NIOLockedValueBox(State())
    private let periodicSync = NIOLockedValueBox<Task<Void, Never>?>(nil)
    private let localNodeChanges = NIOLockedValueBox<KeepTalkingSignalSubscription?>(nil)

    private static let heartbeat: Duration = .seconds(30)
    /// Heartbeats between syncs of a conversation that isn't on screen.
    private static let offScreenSyncs = 10

    /// Kinds kept for the next client, newest per sender and document.
    private struct HeldKey: Hashable {
        let kind: KeepTalkingEnvelopeKind
        let sender: UUID
        let schema: String
    }

    private struct Room {
        let secret: Data
        let background: KeepTalkingBackgroundConversation
        /// Nil until the transport has taken the room.
        var attachment: (any KeepTalkingTransportAttachment)?
        weak var client: KeepTalkingClient?
        /// The client's last heartbeat is still at work.
        var isBeating = false
        var presence = KeepTalkingRoomPresence()
        var held: [HeldKey: any KeepTalkingEnvelope] = [:]
        /// Waiting for the client being opened for them.
        var forClient: [any KeepTalkingEnvelope] = []
    }

    private struct State {
        var rooms: [UUID: Room] = [:]
        var isClosed = false
        var isAnnouncing = false
    }

    /// `openClient` activates a client in a conversation that needs one.
    public init(
        identity: KeepTalkingIdentity,
        transport: KeepTalkingTransport,
        config: @escaping @Sendable (UUID) -> KeepTalkingConfig,
        openClient: @escaping @Sendable (UUID) async throws -> Void
    ) {
        self.identity = identity
        upstream = transport
        makeConfig = config
        self.openClient = openClient
        let subscription = identity.localNodeChanges.observe { [weak self] in self?.announceLocalNode($0) }
        localNodeChanges.withLockedValue { $0 = subscription }
    }

    // MARK: - Following

    /// Follows `contextIDs` in one update, and catches up in their order.
    /// Ones already followed stay as they are.
    public func follow(_ contextIDs: [UUID]) async throws {
        identity.catchUps.rank(contextIDs)
        try await followRooms(contextIDs)
        startPeriodicSync()
    }

    public func unfollow(_ contextID: UUID) {
        let room = state.withLockedValue { state in
            let room = state.rooms.removeValue(forKey: contextID)
            room?.background.close()
            return room
        }
        room?.attachment?.detach()
        statuses.mutate { ((), $0.removeValue(forKey: contextID) != nil) }
    }

    /// Leaves every room, for good.
    public func close() {
        periodicSync.withLockedValue { $0?.cancel() }
        localNodeChanges.withLockedValue { $0?.cancel() }
        let contextIDs = state.withLockedValue { state in
            state.isClosed = true
            return Array(state.rooms.keys)
        }
        contextIDs.forEach(unfollow)
    }

    /// Re-reads every room's status, which may have moved while the process
    /// was suspended.
    public func refresh() {
        let attachments = state.withLockedValue { state in
            state.rooms.compactMap { id, room in room.attachment.map { (id, $0) } }
        }
        for (contextID, attachment) in attachments { noteStatus(attachment.status(), in: contextID) }
    }

    private func followRooms(_ contextIDs: [UUID]) async throws {
        var rooms: [KeepTalkingTransportRoom] = []
        for contextID in contextIDs {
            let background = KeepTalkingBackgroundConversation(config: makeConfig(contextID), conversations: self)
            let secret: Data
            do {
                secret = try await KeepTalkingNodesActuator.ensureGroupChatSecret(for: contextID)(background)
            } catch {
                background.debug("not followed: \(error.localizedDescription)")
                if contextIDs.count == 1 { throw error }
                continue
            }
            let (isNew, replaced) = state.withLockedValue {
                state -> (Bool, (any KeepTalkingTransportAttachment)?) in
                guard !state.isClosed, state.rooms[contextID]?.secret != secret else { return (false, nil) }
                let previous = state.rooms[contextID]
                previous?.background.close()
                state.rooms[contextID] = Room(secret: secret, background: background, client: previous?.client)
                return (true, previous?.attachment)
            }
            guard isNew else { continue }
            replaced?.detach()
            statuses.mutate { statuses in
                statuses[contextID] = KeepTalkingConversationStatus()
                return ((), true)
            }
            rooms.append(KeepTalkingTransportRoom(contextID: contextID, nodeID: identity.node, secret: secret))
        }
        guard !rooms.isEmpty else { return }
        do {
            let attachments = try await upstream.multiplexer.attach(rooms) { [weak self] contextID, event in
                self?.handle(event, in: contextID)
            }
            for (room, attachment) in zip(rooms, attachments) { install(attachment, for: room) }
        } catch {
            rooms.forEach { unfollow($0.contextID) }
            throw error
        }
    }

    private func install(_ attachment: any KeepTalkingTransportAttachment, for room: KeepTalkingTransportRoom) {
        let background = state.withLockedValue { state -> KeepTalkingBackgroundConversation? in
            guard state.rooms[room.contextID]?.secret == room.secret else { return nil }
            // Before anyone can be seen arriving, who is then synced with.
            let background = state.rooms[room.contextID]?.background
            background?.open()
            state.rooms[room.contextID]?.attachment = attachment
            return background
        }
        guard let background else { return attachment.detach() }
        handle(.statusChanged(attachment.status()), in: room.contextID)
        handle(.presenceChanged(attachment.presence()), in: room.contextID)
        Task { await KeepTalkingMessagingActuator.drainOutbox()(background) }
    }

    // MARK: - Reading

    public func onlineNodeIDs(in contextID: UUID) -> Set<UUID> {
        state.withLockedValue { $0.rooms[contextID]?.presence.online ?? [] }
    }

    public func isNodeOnline(_ nodeID: UUID) -> Bool {
        state.withLockedValue { state in
            state.rooms.values.contains { $0.presence.online.contains(nodeID) }
        }
    }

    /// Every followed conversation, for operations that speak to each.
    public var conversations: [any KeepTalkingReceivingContext] {
        state.withLockedValue { $0.rooms.values.map(\.background) }
    }

    public func conversation(_ contextID: UUID) -> (any KeepTalkingReceivingContext)? {
        state.withLockedValue { $0.rooms[contextID]?.background }
    }

    func attachment(for contextID: UUID) -> (any KeepTalkingTransportAttachment)? {
        state.withLockedValue { $0.rooms[contextID]?.attachment }
    }

    // MARK: - What the transport reports

    private func handle(_ event: KeepTalkingTransportEvent, in contextID: UUID) {
        if case .presenceChanged(let presence) = event {
            notePresence(presence, in: contextID)
        } else if case .statusChanged(let status) = event {
            noteStatus(status, in: contextID)
        }
        guard let room = state.withLockedValue({ $0.rooms[contextID] }) else { return }
        switch event {
            case .envelope(let envelope, _):
                if let client = room.client { return client.receive(envelope) }
                receive(envelope, in: contextID, background: room.background)
            case .datagram(let datagram):
                _ = room.client?.activeVoiceSession?.receiveDatagram(datagram)
            case .peerRerouted(let node):
                bringUpToDate(room, with: [node])
            case .readyToSend:
                Task { await KeepTalkingMessagingActuator.drainOutbox()(room.background) }
            case .log(let line):
                signals.log.send(line)
            case .presenceChanged, .statusChanged:
                break
        }
    }

    private func noteStatus(_ status: KeepTalkingTransportStatus, in contextID: UUID) {
        statuses.mutate { statuses in
            guard let previous = statuses[contextID], previous.transport != status else { return ((), false) }
            statuses[contextID]?.transport = status
            return ((), true)
        }
    }

    private func notePresence(_ presence: KeepTalkingRoomPresence, in contextID: UUID) {
        let (arrived, room) = state.withLockedValue { state -> (Set<UUID>, Room?) in
            guard let room = state.rooms[contextID], room.attachment != nil,
                presence.revision >= room.presence.revision
            else { return ([], nil) }
            state.rooms[contextID]?.presence = presence
            return (presence.online.subtracting(room.presence.online).subtracting([identity.node]), room)
        }
        guard let room else { return }
        statuses.mutate { statuses in
            guard let previous = statuses[contextID], previous.onlineNodeIDs != presence.online else {
                return ((), false)
            }
            statuses[contextID]?.onlineNodeIDs = presence.online
            return ((), true)
        }
        identity.voiceCallPresence.retainOnline(presence.online.union([identity.node]), in: contextID)
        guard !arrived.isEmpty else { return }
        bringUpToDate(room, with: arrived)
        for node in arrived { arrivals.send(.init(contextID: contextID, nodeID: node)) }
    }

    private func bringUpToDate(_ room: Room, with nodes: Set<UUID>) {
        guard let client = room.client else { return room.background.catchUp(with: nodes, arrived: true) }
        client.trackBackgroundTask(priority: .utility) { [weak client] in
            guard let client else { return }
            await KeepTalkingNodesActuator.bringUpToDate(with: nodes)(client)
        }
    }

    /// Stores what needs no client, opens one for what does, and keeps shared
    /// document state for the next one.
    private func receive(
        _ envelope: any KeepTalkingEnvelope,
        in contextID: UUID,
        background: KeepTalkingBackgroundConversation
    ) {
        let heldKey: HeldKey
        switch envelope {
            case let response as KeepTalkingEncryptedAgentTurnContinuationResponseEnvelope:
                guard response.payload.recipientNodeID == identity.node else { return }
                return deliverToClient(envelope, in: contextID)
            case let stage as KeepTalkingWorkspaceStagePayload:
                heldKey = HeldKey(kind: stage.kind, sender: stage.stage.holder, schema: stage.stage.schema)
            case let catalog as KeepTalkingWorkspaceCatalogPayload:
                heldKey = HeldKey(kind: catalog.kind, sender: catalog.from, schema: "")
            case let resources as KeepTalkingWorkspaceResourcesPayload:
                heldKey = HeldKey(kind: resources.kind, sender: resources.from, schema: "")
            case is KeepTalkingWorkspaceDeltaPayload, is KeepTalkingWorkspaceViewportPayload:
                return
            default:
                return background.receive(envelope)
        }
        keep(envelope, in: contextID) { $0.held[heldKey] = envelope }
    }

    /// False when a client became active meanwhile, and got it instead.
    @discardableResult
    private func keep(
        _ envelope: any KeepTalkingEnvelope, in contextID: UUID, with body: (inout Room) -> Void
    ) -> Bool {
        let client = state.withLockedValue { state -> KeepTalkingClient? in
            guard var room = state.rooms[contextID], room.client == nil else { return state.rooms[contextID]?.client }
            body(&room)
            state.rooms[contextID] = room
            return nil
        }
        client?.receive(envelope)
        return client == nil
    }

    private func deliverToClient(_ envelope: any KeepTalkingEnvelope, in contextID: UUID) {
        guard keep(envelope, in: contextID, with: { $0.forClient.append(envelope) }) else { return }
        Task {
            do {
                try await openClient(contextID)
            } catch {
                signals.log.send(
                    "[client \(contextID.uuidString.prefix(8))] not opened for \(envelope.kind.rawValue): \(error.localizedDescription)"
                )
            }
        }
    }

    /// Tells every conversation somebody is online in. Whoever comes online
    /// later is greeted then.
    private func announceLocalNode(_ reason: String) {
        let isFirst = state.withLockedValue { state in
            defer { state.isAnnouncing = true }
            return !state.isAnnouncing
        }
        guard isFirst else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            let backgrounds = state.withLockedValue { state in
                state.isAnnouncing = false
                return state.rooms.values
                    .filter { !$0.presence.online.subtracting([identity.node]).isEmpty }
                    .map(\.background)
            }
            for background in backgrounds {
                await withKeepTalkingClient(background, lane: .background) { kt in
                    await KeepTalkingNodesActuator.broadcastLocalNodeState(reason: reason)(kt)
                }
            }
        }
    }

    private func startPeriodicSync() {
        periodicSync.withLockedValue { task in
            guard task == nil else { return }
            task = Task { [weak self] in
                var beats = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.heartbeat)
                    guard !Task.isCancelled, let self else { return }
                    beats += 1
                    beat(syncsAll: beats % Self.offScreenSyncs == 0)
                }
            }
        }
    }

    private func beat(syncsAll: Bool) {
        let onScreen = identity.catchUps.onScreen
        for (contextID, room) in state.withLockedValue({ $0.rooms }) {
            let syncs = syncsAll || contextID == onScreen
            if let client = room.client {
                guard !room.isBeating else { continue }
                state.withLockedValue { $0.rooms[contextID]?.isBeating = true }
                client.trackBackgroundTask(priority: .utility) { [weak self, weak client] in
                    if let client { await KeepTalkingNodesActuator.heartbeat(syncs: syncs)(client) }
                    self?.state.withLockedValue { $0.rooms[contextID]?.isBeating = false }
                }
            } else if syncs {
                room.background.catchUp()
                Task { await KeepTalkingMessagingActuator.drainOutbox()(room.background) }
            }
        }
    }
}

// MARK: - Clients

extension KeepTalkingFollowedConversations {
    /// Opens a conversation: from now on `client` takes what arrives, and what
    /// was kept for it. Catching up follows on its own, at low priority.
    public func activate(_ client: KeepTalkingClient) async throws {
        guard !client.isActive else { return }
        let contextID = client.contextID
        _ = try await KeepTalkingContextActuator.requireContext(contextID)(identity.database)
        try await followRooms([contextID])
        startPeriodicSync()
        try await KeepTalkingNodesActuator.persistMyNode()(client)
        try Task.checkCancellation()

        client.activated(in: self)
        let kept = state.withLockedValue { state -> [any KeepTalkingEnvelope]? in
            guard let room = state.rooms[contextID] else { return nil }
            state.rooms[contextID]?.client = client
            state.rooms[contextID]?.held = [:]
            state.rooms[contextID]?.forClient = []
            return room.forClient + room.held.values
        }
        // The list was closed meanwhile; whoever asked can ask the next one.
        guard let kept else { throw CancellationError() }
        kept.forEach(client.receive)
        client.trackBackgroundTask(priority: .utility) { [weak client] in
            guard let client else { return }
            await KeepTalkingNodesActuator.settleIn()(client)
        }
    }

    /// Takes up a conversation from elsewhere: keeps its secret and moves to
    /// the room it names. A client active in it stays active.
    public func join(_ contextID: UUID, secret: Data) async throws {
        try await KeepTalkingNodesActuator.setGroupChatSecret(secret, for: contextID)(identity)
        try await followRooms([contextID])
        startPeriodicSync()
    }

    func activeClient(in contextID: UUID) -> KeepTalkingClient? {
        state.withLockedValue { $0.rooms[contextID]?.client }
    }

    func isActive(_ client: KeepTalkingClient) -> Bool {
        activeClient(in: client.contextID) === client
    }

    func deactivate(_ client: KeepTalkingClient) {
        state.withLockedValue { state in
            guard state.rooms[client.contextID]?.client === client else { return }
            state.rooms[client.contextID]?.client = nil
        }
    }

    func setListening(_ on: Bool, in contextID: UUID) {
        attachment(for: contextID)?.setListening(on)
    }
}
