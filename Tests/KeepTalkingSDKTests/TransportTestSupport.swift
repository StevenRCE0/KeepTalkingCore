import Foundation
import NIOConcurrencyHelpers

@testable import KeepTalkingSDK

/// A process-wide transport that only does what tests tell it to. Every
/// attach hands out a `FakeAttachment` the test can drive.
final class FakeMultiplexer: KeepTalkingTransportMultiplexer, @unchecked Sendable {
    private let lock = NSLock()
    private var attachments: [FakeAttachment] = []
    private var attachedTogether: [Int] = []
    var attachError: (any Error)?
    var attachGate: TestGate?
    /// What a fresh attachment reports.
    var initialStatus = KeepTalkingTransportStatus(state: .ready, path: .sfu)
    /// Runs before a fresh attachment takes an envelope; throwing refuses it.
    var beforeSend: (@Sendable (FakeAttachment) throws -> Void)?

    var transport: KeepTalkingTransport { KeepTalkingTransport(multiplexer: self) }

    var attachCount: Int { lock.withLock { attachments.count } }
    var current: FakeAttachment? { lock.withLock { attachments.last } }
    var all: [FakeAttachment] { lock.withLock { attachments } }

    /// How many rooms each attach brought.
    var batches: [Int] { lock.withLock { attachedTogether } }

    func attachment(for contextID: UUID) -> FakeAttachment? {
        lock.withLock { attachments.last { $0.room.contextID == contextID } }
    }

    func attach(
        _ rooms: [KeepTalkingTransportRoom],
        events: @escaping @Sendable (UUID, KeepTalkingTransportEvent) -> Void
    ) async throws -> [any KeepTalkingTransportAttachment] {
        if let attachError { throw attachError }
        let new = rooms.map { room in
            let attachment = FakeAttachment(
                room: room, events: { events(room.contextID, $0) }, status: initialStatus)
            attachment.beforeSend = beforeSend
            return attachment
        }
        lock.withLock {
            attachments += new
            attachedTogether.append(rooms.count)
        }
        if let attachGate { await attachGate.wait() }
        try Task.checkCancellation()
        return new
    }

    func attachPair(
        _ room: KeepTalkingTransportPairRoom,
        events: @escaping KeepTalkingTransportPairEventHandler
    ) async throws -> any KeepTalkingTransportPairAttachment {
        throw KeepTalkingTransportError.unavailable
    }
}

final class FakeAttachment: KeepTalkingTransportAttachment, @unchecked Sendable {
    let room: KeepTalkingTransportRoom
    private let events: KeepTalkingTransportEventHandler
    private let lock = NSLock()
    private var currentStatus: KeepTalkingTransportStatus
    private var sentEnvelopes: [any KeepTalkingEnvelope] = []
    private var sentDatagrams: [Data] = []
    private var detaches = 0
    private var currentPresence = KeepTalkingRoomPresence()
    private var listening = false
    var sendError: (any Error)?
    var beforeSend: (@Sendable (FakeAttachment) throws -> Void)?

    init(
        room: KeepTalkingTransportRoom, events: @escaping KeepTalkingTransportEventHandler,
        status: KeepTalkingTransportStatus
    ) {
        self.room = room
        self.events = events
        self.currentStatus = status
    }

    var detachCount: Int { lock.withLock { detaches } }
    var envelopes: [any KeepTalkingEnvelope] { lock.withLock { sentEnvelopes } }
    var datagrams: [Data] { lock.withLock { sentDatagrams } }

    /// Delivers `event` to the client as the transport would.
    func emit(_ event: KeepTalkingTransportEvent) {
        events(event)
    }

    var isListening: Bool { lock.withLock { listening } }

    /// Changes who is online and reports it.
    func online(_ nodes: Set<UUID>) {
        let presence = lock.withLock {
            currentPresence = .init(online: nodes, revision: currentPresence.revision + 1)
            return currentPresence
        }
        events(.presenceChanged(presence))
    }

    func presence() -> KeepTalkingRoomPresence {
        lock.withLock { currentPresence }
    }

    func setListening(_ on: Bool) {
        lock.withLock { listening = on }
    }

    /// Moves the room's status and reports it.
    func report(_ status: KeepTalkingTransportStatus) {
        lock.withLock { currentStatus = status }
        events(.statusChanged(status))
    }

    func detach() {
        lock.withLock { detaches += 1 }
    }

    func send(_ envelope: any KeepTalkingEnvelope) throws {
        if let sendError { throw sendError }
        try beforeSend?(self)
        lock.withLock { sentEnvelopes.append(envelope) }
    }

    func sendDatagram(_ datagram: Data) throws {
        lock.withLock { sentDatagrams.append(datagram) }
    }

    func status() -> KeepTalkingTransportStatus {
        lock.withLock { currentStatus }
    }

    func stats() -> KeepTalkingRuntimeStats {
        lock.withLock {
            KeepTalkingRuntimeStats(envelopesSent: sentEnvelopes.count, status: currentStatus)
        }
    }
}

extension KeepTalkingClient {
    /// Follows this client's conversation on `multiplexer` and activates it there.
    @discardableResult
    func activate(on multiplexer: FakeMultiplexer) async throws -> KeepTalkingFollowedConversations {
        let conversations = KeepTalkingFollowedConversations(
            identity: identity,
            transport: multiplexer.transport,
            config: { [config] in config.withContextID($0) },
            openClient: { _ in }
        )
        try await conversations.activate(self)
        return conversations
    }
}

final class FakePairSFU: KeepTalkingTransportMultiplexer, @unchecked Sendable {
    private let rooms = NIOLockedValueBox<[UUID: [FakePairAttachment]]>([:])
    private let networkObservers = NIOLockedValueBox<[UUID: @Sendable () async -> Void]>([:])

    var networkObserverCount: Int { networkObservers.withLockedValue { $0.count } }

    func observeNetworkChanges(_ id: UUID, _ observer: (@Sendable () async -> Void)?) {
        networkObservers.withLockedValue { $0[id] = observer }
    }

    func changeNetwork() async {
        for observer in networkObservers.withLockedValue({ Array($0.values) }) { await observer() }
    }

    var transport: KeepTalkingTransport { KeepTalkingTransport(multiplexer: self) }

    var roomIDs: [UUID] { rooms.withLockedValue { Array($0.keys) } }

    func attach(
        _ rooms: [KeepTalkingTransportRoom],
        events: @escaping @Sendable (UUID, KeepTalkingTransportEvent) -> Void
    ) async throws -> [any KeepTalkingTransportAttachment] {
        throw KeepTalkingTransportError.unavailable
    }

    func attachPair(
        _ room: KeepTalkingTransportPairRoom,
        events: @escaping KeepTalkingTransportPairEventHandler
    ) async throws -> any KeepTalkingTransportPairAttachment {
        let attachment = FakePairAttachment(sfu: self, roomID: room.contextID, events: events)
        rooms.withLockedValue { $0[room.contextID, default: []].append(attachment) }
        events(.readyToSend)

        return attachment
    }

    func publish(_ frame: Data, from sender: FakePairAttachment) {
        let others = rooms.withLockedValue { rooms in
            rooms[sender.roomID, default: []].filter { $0 !== sender && !$0.isDetached }
        }
        others.forEach { $0.deliver(frame) }
    }

    func inject(_ frame: Data, into roomID: UUID) {
        let members = rooms.withLockedValue { $0[roomID, default: []].filter { !$0.isDetached } }
        members.forEach { $0.deliver(frame) }
    }
}

final class FakePairAttachment: KeepTalkingTransportPairAttachment, @unchecked Sendable {
    let roomID: UUID
    private weak var sfu: FakePairSFU?
    private let events: KeepTalkingTransportPairEventHandler
    private let detached = NIOLockedValueBox(false)

    init(sfu: FakePairSFU, roomID: UUID, events: @escaping KeepTalkingTransportPairEventHandler) {
        self.sfu = sfu
        self.roomID = roomID
        self.events = events
    }

    var isDetached: Bool { detached.withLockedValue { $0 } }

    func detach() {
        detached.withLockedValue { $0 = true }
    }

    func send(_ frame: Data, lane: KeepTalkingEnvelopeLane) throws {
        guard !isDetached else { throw KeepTalkingTransportError.notAttached }
        sfu?.publish(frame, from: self)
    }

    func status() -> KeepTalkingTransportStatus {
        KeepTalkingTransportStatus(state: .ready, path: .sfu)
    }

    func deliver(_ frame: Data) {
        guard !isDetached else { return }
        events(.frame(frame))
    }
}
