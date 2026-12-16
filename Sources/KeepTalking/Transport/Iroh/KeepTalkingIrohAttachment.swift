#if canImport(IrohLib)
import Foundation
import NIOConcurrencyHelpers

/// One context's room on a `KeepTalkingIrohTransportHost`, from attach to
/// detach: what a client sends through and hears from.
///
/// Every payload is sealed with the room's topic key (`KeepTalkingIrohTopic`):
/// envelopes as a `KeepTalkingEnvelopePacket`, blob chunks included.
/// No context or node id travels in the clear. Inbound frames arrive through
/// the SFU or a peer link and count only if they open.
///
/// The attachment holds no client state; it only reports what the host sees:
/// - who is online, and whose traffic moved to another route;
/// - the room's status;
/// - the room becoming able to take sends.
final class KeepTalkingIrohAttachment: KeepTalkingTransportAttachment, KeepTalkingTransportPairAttachment,
    @unchecked Sendable
{
    let host: KeepTalkingIrohTransportHost
    let room: KeepTalkingTransportRoom
    let topic: KeepTalkingIrohTopic
    private let output: Output

    private enum Output {
        case context(KeepTalkingTransportEventHandler)
        case pair(KeepTalkingTransportPairEventHandler)
    }

    private struct State {
        var isAttached = true
        var envelopesSent = 0
        var envelopesReceived = 0
        var datagramsSent = 0
        var datagramsReceived = 0
        var lastStatus: KeepTalkingTransportStatus?
        var presence = KeepTalkingRoomPresence()
    }

    private let state = NIOLockedValueBox(State())

    init(
        host: KeepTalkingIrohTransportHost, room: KeepTalkingTransportRoom,
        events: @escaping KeepTalkingTransportEventHandler
    ) {
        self.host = host
        self.room = room
        self.topic = KeepTalkingIrohTopic(contextID: room.contextID, secret: room.secret)
        self.output = .context(events)
    }

    init(
        host: KeepTalkingIrohTransportHost,
        pairRoom: KeepTalkingTransportPairRoom,
        events: @escaping KeepTalkingTransportPairEventHandler
    ) {
        let room = KeepTalkingTransportRoom(
            contextID: pairRoom.contextID,
            nodeID: pairRoom.localNodeID,
            secret: pairRoom.secret
        )
        self.host = host
        self.room = room
        self.topic = KeepTalkingIrohTopic(contextID: room.contextID, secret: room.secret)
        self.output = .pair(events)
    }

    private var isAttached: Bool {
        state.withLockedValue { $0.isAttached }
    }

    /// Marks this attachment superseded when a newer attachment replaces the same topic.
    func markSuperseded() {
        state.withLockedValue { $0.isAttached = false }
    }

    /// A detached attachment is silent.
    private func emit(_ event: KeepTalkingTransportEvent) {
        guard isAttached else { return }
        switch output {
            case .context(let events):
                events(event)
            case .pair(let events):
                switch event {
                    case .readyToSend: events(.readyToSend)
                    case .statusChanged(let status): events(.statusChanged(status))
                    case .log(let line): events(.log(line))
                    case .envelope, .datagram, .presenceChanged, .peerRerouted: break
                }
        }
    }

    private func log(_ message: String) {
        emit(.log("[iroh \(room.contextID.uuidString.prefix(8))] \(message)"))
    }

    // MARK: - KeepTalkingTransportAttachment

    func detach() {
        let wasAttached = state.withLockedValue { state -> Bool in
            defer { state.isAttached = false }
            return state.isAttached
        }
        guard wasAttached else { return }
        host.detach(self, topic: topic.topic)
    }

    func send(_ envelope: any KeepTalkingEnvelope) throws {
        guard isAttached else { throw KeepTalkingTransportError.notAttached }
        let packet = try KeepTalkingEnvelopePacket.encode(envelope)
        do {
            try host.publish(
                .envelope,
                topic: topic.topic,
                payload: try topic.seal(packet),
                to: envelope.targetPeerNodeID,
                lane: envelope.kind.delivery.lane
            )
        } catch KeepTalkingIrohTransportHost.HostError.frameTooLarge(let bytes, let limit) {
            throw KeepTalkingTransportError.envelopeTooLarge(kind: envelope.kind, bytes: bytes, limit: limit)
        } catch let error as KeepTalkingIrohTransportHost.HostError {
            throw Self.transportError(error)
        }
        state.withLockedValue { $0.envelopesSent += 1 }
    }

    func send(_ frame: Data, lane: KeepTalkingEnvelopeDelivery.Lane) throws {
        guard isAttached else { throw KeepTalkingTransportError.notAttached }
        do {
            try host.publish(.envelope, topic: topic.topic, payload: try topic.seal(frame), to: nil, lane: lane)
        } catch let error as KeepTalkingIrohTransportHost.HostError {
            throw Self.transportError(error)
        }
        state.withLockedValue { $0.envelopesSent += 1 }
    }

    func sendDatagram(_ datagram: Data) throws {
        guard isAttached else { throw KeepTalkingTransportError.notAttached }
        do {
            try host.sendDatagram(topic: topic.topic, payload: datagram)
        } catch let error as KeepTalkingIrohTransportHost.HostError {
            throw Self.transportError(error)
        }
        state.withLockedValue { $0.datagramsSent += 1 }
    }

    func status() -> KeepTalkingTransportStatus {
        guard isAttached else { return .offline }

        return reportStatus()
    }

    func stats() -> KeepTalkingRuntimeStats {
        guard isAttached else { return .zero }
        var stats = host.roomStats(of: topic.topic)
        report(stats.status)
        state.withLockedValue { state in
            stats.envelopesSent = state.envelopesSent
            stats.envelopesReceived = state.envelopesReceived
            stats.datagramsSent = state.datagramsSent
            stats.datagramsReceived = state.datagramsReceived
        }

        return stats
    }

    private static func transportError(_ error: KeepTalkingIrohTransportHost.HostError) -> KeepTalkingTransportError {
        switch error {
            case .notAttached, .stopped:
                return .notAttached
            case .noRoute, .notMember, .frameTooLarge, .sfuInfo, .malformedFrame, .dialTimedOut:
                return .noRoute
        }
    }

    // MARK: - From the host

    func sfuJoined() {
        log("SFU snapshot received")
        emit(.readyToSend)
        reportStatus()
    }

    func sfuStateChanged() {
        reportStatus()
    }

    /// Looks at who is online now and reports a change. `moved` names members
    /// whose route changed; one that was online all along may have missed
    /// something.
    func presenceMayHaveChanged(moved: Set<UUID> = []) {
        let (changed, rerouted) = state.withLockedValue { state -> (KeepTalkingRoomPresence?, Set<UUID>) in
            guard state.isAttached else { return (nil, []) }
            let online = host.onlineNodes(of: topic.topic).subtracting([room.nodeID])
            let rerouted = moved.intersection(online).intersection(state.presence.online)
            guard online != state.presence.online else { return (nil, rerouted) }
            state.presence = .init(online: online, revision: state.presence.revision + 1)
            return (state.presence, rerouted)
        }
        if let changed { emit(.presenceChanged(changed)) }
        for node in rerouted {
            log("route to \(node.uuidString.prefix(8)) changed")
            emit(.peerRerouted(node))
        }
        reportStatus()
    }

    func presence() -> KeepTalkingRoomPresence {
        state.withLockedValue { $0.presence }
    }

    func setListening(_ on: Bool) {
        guard isAttached else { return }
        host.setListening(on, topic: topic.topic, sink: self)
    }

    func memberLeft(_ node: UUID) {
        log("member \(node.uuidString.prefix(8)) left")
        reportStatus()
    }

    func routeMayHaveChanged() {
        reportStatus()
    }

    func deliver(
        _ kind: KeepTalkingIrohTransportHost.FrameKind,
        payload: Data,
        from node: UUID?,
        route: KeepTalkingIrohTransportHost.Route
    ) {
        // The host consumes hellos; they belong to no topic.
        guard kind == .envelope, isAttached else { return }
        guard let opened = topic.open(payload) else {
            log("unopenable envelope via \(route.rawValue)")
            return
        }
        if case .pair(let events) = output {
            state.withLockedValue { $0.envelopesReceived += 1 }
            events(.frame(opened))
            return
        }
        guard let envelope = try? KeepTalkingEnvelopePacket.decode(opened) else {
            log("undecodable envelope packet")
            return
        }
        if let inner = envelope.transportContextID, inner != room.contextID {
            log("dropped envelope for another context")
            return
        }
        state.withLockedValue { $0.envelopesReceived += 1 }
        emit(.envelope(envelope, from: node))
    }

    /// Datagrams arrive as their sender sealed them (the voice session's
    /// key); they're not sealed again with the topic.
    func deliverRealtime(_ payload: Data, from node: UUID?) {
        guard isAttached else { return }
        state.withLockedValue { $0.datagramsReceived += 1 }
        emit(.datagram(payload))
    }

    @discardableResult
    private func reportStatus() -> KeepTalkingTransportStatus {
        report(host.roomStatus(of: topic.topic))
    }

    /// Reports a status change, and `readyToSend` when the room goes from
    /// unable to able to send. Every read of the status lands here, so a
    /// change no host callback announced is reported by the next read.
    @discardableResult
    private func report(_ status: KeepTalkingTransportStatus) -> KeepTalkingTransportStatus {
        let (changed, becameSendable) = state.withLockedValue { state -> (Bool, Bool) in
            let previous = state.lastStatus
            guard previous != status else { return (false, false) }
            state.lastStatus = status
            return (true, status.canSend && previous?.canSend != true)
        }
        if changed { emit(.statusChanged(status)) }
        if becameSendable { emit(.readyToSend) }

        return status
    }
}
#endif
