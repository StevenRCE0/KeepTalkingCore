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
/// Each has one room there for as long as it's followed. An open client takes
/// what arrives; without one, ``KeepTalkingBackgroundConversation`` does.
/// Clients connect through ``transport``, so opening and closing one never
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

    private static let syncInterval: Duration = .seconds(5 * 60)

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
        var client: ClientRoom?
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

    /// `openClient` connects a client to a conversation that needs one.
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

    /// For the clients of these conversations.
    public var transport: KeepTalkingTransport { KeepTalkingTransport(multiplexer: self) }

    // MARK: - Following

    /// Follows `contextIDs` in one update, and catches up in their order.
    /// Ones already followed stay as they are.
    public func follow(_ contextIDs: [UUID]) async throws {
        identity.catchUps.rank(contextIDs)
        try await followRooms(contextIDs)
        startPeriodicSync()
    }

    public func unfollow(_ contextID: UUID) {
        let room = state.withLockedValue { $0.rooms.removeValue(forKey: contextID) }
        room?.background.pause()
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
                previous?.background.pause()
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
        let (isCurrent, background) = state.withLockedValue {
            state -> (Bool, KeepTalkingBackgroundConversation?) in
            guard state.rooms[room.contextID]?.secret == room.secret else { return (false, nil) }
            state.rooms[room.contextID]?.attachment = attachment
            let installed = state.rooms[room.contextID]
            return (true, installed?.client == nil ? installed?.background : nil)
        }
        guard isCurrent else { return attachment.detach() }
        background?.resume()
        handle(.statusChanged(attachment.status()), in: room.contextID)
        handle(.presenceChanged(attachment.presence()), in: room.contextID)
        if background == nil { handle(.readyToSend, in: room.contextID) }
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
        if let client = room.client { return client.events(event) }
        switch event {
            case .envelope(let envelope, _):
                receive(envelope, in: contextID, background: room.background)
            case .peerRerouted(let node):
                room.background.catchUp(with: [node])
            case .readyToSend:
                Task { await KeepTalkingMessagingActuator.drainOutbox()(room.background) }
            case .log(let line):
                signals.log.send(line)
            case .datagram, .presenceChanged, .statusChanged:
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
        let (arrived, background) = state.withLockedValue {
            state -> (Set<UUID>, KeepTalkingBackgroundConversation?) in
            guard let room = state.rooms[contextID], room.attachment != nil,
                presence.revision >= room.presence.revision
            else {
                return ([], nil)
            }
            state.rooms[contextID]?.presence = presence
            return (
                presence.online.subtracting(room.presence.online),
                room.client == nil ? room.background : nil
            )
        }
        statuses.mutate { statuses in
            guard let previous = statuses[contextID], previous.onlineNodeIDs != presence.online else {
                return ((), false)
            }
            statuses[contextID]?.onlineNodeIDs = presence.online
            return ((), true)
        }
        identity.voiceCallPresence.retainOnline(presence.online.union([identity.node]), in: contextID)
        guard !arrived.isEmpty else { return }
        background?.catchUp(with: arrived, arrived: true)
        for node in arrived { arrivals.send(.init(contextID: contextID, nodeID: node)) }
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
        state.withLockedValue { $0.rooms[contextID]?.held[heldKey] = envelope }
    }

    private func deliverToClient(_ envelope: any KeepTalkingEnvelope, in contextID: UUID) {
        state.withLockedValue { $0.rooms[contextID]?.forClient.append(envelope) }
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
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.syncInterval)
                    guard !Task.isCancelled, let self else { return }
                    let idle = state.withLockedValue { state in
                        state.rooms.values.filter { $0.client == nil }.map(\.background)
                    }
                    for background in idle {
                        background.catchUp()
                        await KeepTalkingMessagingActuator.drainOutbox()(background)
                    }
                }
            }
        }
    }
}

// MARK: - Clients

extension KeepTalkingFollowedConversations: KeepTalkingTransportMultiplexer {
    /// A client's place in a followed room.
    final class ClientRoom: KeepTalkingTransportAttachment {
        let contextID: UUID
        let events: KeepTalkingTransportEventHandler
        private let conversations: KeepTalkingFollowedConversations

        init(
            contextID: UUID, conversations: KeepTalkingFollowedConversations,
            events: @escaping KeepTalkingTransportEventHandler
        ) {
            self.contextID = contextID
            self.conversations = conversations
            self.events = events
        }

        private func attachment() throws -> any KeepTalkingTransportAttachment {
            guard let attachment = conversations.attachment(for: self) else {
                throw KeepTalkingTransportError.notAttached
            }
            return attachment
        }

        func detach() { conversations.release(self) }
        func send(_ envelope: any KeepTalkingEnvelope) throws { try attachment().send(envelope) }
        func sendDatagram(_ datagram: Data) throws { try attachment().sendDatagram(datagram) }
        func setListening(_ on: Bool) { try? attachment().setListening(on) }
        func presence() -> KeepTalkingRoomPresence { (try? attachment().presence()) ?? .init() }
        func status() -> KeepTalkingTransportStatus {
            (try? attachment().status()) ?? KeepTalkingTransportStatus(state: .connecting, path: nil)
        }
        func stats() -> KeepTalkingRuntimeStats { (try? attachment().stats()) ?? .zero }
    }

    func attach(
        _ rooms: [KeepTalkingTransportRoom],
        events: @escaping @Sendable (UUID, KeepTalkingTransportEvent) -> Void
    ) async throws -> [any KeepTalkingTransportAttachment] {
        try await followRooms(rooms.map(\.contextID))
        return try rooms.map { room in
            let client = ClientRoom(contextID: room.contextID, conversations: self) { events(room.contextID, $0) }
            let taken = state.withLockedValue { state -> Room? in
                guard let room = state.rooms[client.contextID] else { return nil }
                state.rooms[client.contextID]?.client = client
                state.rooms[client.contextID]?.held = [:]
                state.rooms[client.contextID]?.forClient = []
                return room
            }
            guard let taken else { throw KeepTalkingTransportError.notAttached }
            taken.background.pause()
            if let attachment = taken.attachment {
                let status = attachment.status()
                client.events(.statusChanged(status))
                client.events(.presenceChanged(taken.presence))
                if status.canSend { client.events(.readyToSend) }
            }
            for envelope in taken.forClient + taken.held.values {
                client.events(.envelope(envelope, from: nil))
            }
            return client
        }
    }

    fileprivate func attachment(for client: ClientRoom) -> (any KeepTalkingTransportAttachment)? {
        state.withLockedValue { state in
            guard let room = state.rooms[client.contextID], room.client === client else { return nil }
            return room.attachment
        }
    }

    fileprivate func release(_ client: ClientRoom) {
        let room = state.withLockedValue { state -> Room? in
            guard let room = state.rooms[client.contextID], room.client === client else { return nil }
            state.rooms[client.contextID]?.client = nil
            return room
        }
        guard let attachment = room?.attachment else { return }
        attachment.setListening(false)
        room?.background.resume()
    }

    func attachPair(
        _ room: KeepTalkingTransportPairRoom,
        events: @escaping KeepTalkingTransportPairEventHandler
    ) async throws -> any KeepTalkingTransportPairAttachment {
        try await upstream.multiplexer.attachPair(room, events: events)
    }

    func observeNetworkChanges(_ id: UUID, _ observer: (@Sendable () async -> Void)?) {
        upstream.multiplexer.observeNetworkChanges(id, observer)
    }
}
