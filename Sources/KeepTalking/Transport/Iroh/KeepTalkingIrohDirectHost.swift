#if canImport(IrohLib)
import Crypto
import Foundation
import IrohLib
import NIOConcurrencyHelpers
#if canImport(os)
import os
#else
import Logging
#endif

final class KeepTalkingIrohDirectAddressBook: Sendable {
    private let entries = NIOLockedValueBox<[Data: [String]]>([:])

    func register(_ endpointID: Data, addresses: [String]) {
        entries.withLockedValue { $0[endpointID] = addresses }
    }

    func remove(_ endpointID: Data) {
        entries.withLockedValue { _ = $0.removeValue(forKey: endpointID) }
    }

    func addresses(of endpointID: Data) -> [String] {
        entries.withLockedValue { $0[endpointID] ?? [] }
    }
}

final class KeepTalkingIrohDirectHost: @unchecked Sendable {
    typealias Lane = KeepTalkingEnvelopeLane
    typealias Frame = KeepTalkingIrohDirectFrame
    typealias Session = KeepTalkingIrohDirectSession

    struct Configuration: Sendable {
        var relayURL: String?
        var relayQUICPort: UInt16?
        var dialTimeout: Duration = .seconds(15)
        var handshakeTimeout: Duration = .seconds(10)
        var redialBackoff: Duration = .seconds(30)
        var pairHelloInterval: Duration = .seconds(2)
        var warmInterval: Duration = .seconds(10)
        var epochLength: Duration = .seconds(86_400)
        var epochGrace: Duration = .seconds(7_200)
        var addressBook: KeepTalkingIrohDirectAddressBook?
    }

    struct Peer: Sendable {
        var nodeID: UUID
        var relayURL: String?
        var remotePublicKey: Data
        var localPrivateKey: Curve25519.KeyAgreement.PrivateKey
        var keepWarm = false

        var localPublicKey: Data { Data(localPrivateKey.publicKey.rawRepresentation) }

        func sameKeys(as other: Peer) -> Bool {
            nodeID == other.nodeID && remotePublicKey == other.remotePublicKey
                && localPublicKey == other.localPublicKey
        }
    }

    enum Path: String, Sendable {
        case direct
        case sfu
    }

    enum TrustFailure: String, Sendable, Equatable {
        case cannotOpen
        case wrongConfirm
        case peerCouldNotOpen
    }

    enum Event: Sendable {
        case trusted(UUID, path: Path)
        case closed(UUID, reason: String)
        case dialFailed(UUID, reason: String)
        case received(UUID, lane: Lane, payload: Data, path: Path)
        case trustFailed(UUID, TrustFailure)
    }

    enum Phase: String, Sendable {
        case idle
        case dialing
        case handshaking
        case trusted
    }

    struct PeerStatus: Sendable, Equatable {
        var nodeID: UUID
        var phase: Phase
        var side: String?
        var isDirect: Bool?
        var sfuPhase: Phase = .idle
        var forcedSFU = false
        var epochs: [UInt64] = []
        var localEndpointID: Data?
        var remoteEndpointID: Data?
    }

    enum DirectError: LocalizedError {
        case stopped
        case unknownPeer(UUID)
        case queueFull(UUID)
        case dialTimedOut(Duration)
        case noLink(UUID)
        case inviteUnanswered

        var errorDescription: String? {
            switch self {
                case .stopped: return "The direct host is stopped."
                case .unknownPeer(let node): return "Node \(node) isn't an allowed direct peer."
                case .queueFull(let node): return "The queue to \(node) is full."
                case .dialTimedOut(let after): return "No answer within \(after)."
                case .noLink(let node): return "No link to \(node) to inject into."
                case .inviteUnanswered: return "The inviter didn't answer."
            }
        }
    }

    static let queueBudget = 4 << 20
    static let maxEvents = 300
    #if canImport(os)
    static let logger = Logger(subsystem: "KeepTalkingSDK", category: "direct")
    #else
    static let logger = Logging.Logger(label: "KeepTalkingSDK.direct")
    #endif

    let localNodeID: UUID
    let configuration: Configuration
    let pairTransport: KeepTalkingTransport
    let events: AsyncStream<Event>
    let state = NIOLockedValueBox(State())
    let clock = ContinuousClock()

    private let eventSink: AsyncStream<Event>.Continuation

    enum Side: String {
        case dialed
        case accepted
    }

    struct Slot: Hashable, Sendable {
        var nodeID: UUID
        var epoch: UInt64
    }

    struct QueueKey: Hashable {
        var nodeID: UUID
        var lane: Lane
    }

    struct Queue {
        var frames: [Data] = []
        var bytes = 0
    }

    struct State {
        var started = false
        var isShutDown = false
        var peers: [UUID: Peer] = [:]
        var bound: [Slot: Bound] = [:]
        var binding: Set<Slot> = []
        var links: [UUID: Link] = [:]
        var dialing: Set<UUID> = []
        var redialAt: [UUID: ContinuousClock.Instant] = [:]
        var forcedSFU: Set<UUID> = []
        var pairs: [UUID: PairLink] = [:]
        var pairsAttaching: Set<UUID> = []
        var queues: [QueueKey: Queue] = [:]
        var tasks: [Task<Void, Never>] = []
        var invites: Task<InviteListener, any Error>?
        var log: [String] = []

        func peer(for nodeID: UUID) -> Peer? {
            peers[nodeID]
        }

        func directTrusted(_ nodeID: UUID) -> Bool {
            links[nodeID]?.session.isTrusted == true
        }

        func hasQueued(_ nodeID: UUID) -> Bool {
            Lane.allCases.contains { queues[QueueKey(nodeID: nodeID, lane: $0)]?.frames.isEmpty == false }
        }

        func bounds(of nodeID: UUID, preferring epoch: UInt64) -> [Bound] {
            bound.values
                .filter { $0.slot.nodeID == nodeID }
                .sorted { lhs, rhs in
                    if (lhs.slot.epoch == epoch) != (rhs.slot.epoch == epoch) { return lhs.slot.epoch == epoch }

                    return lhs.slot.epoch > rhs.slot.epoch
                }
        }

        mutating func drain(_ nodeID: UUID, lane: Lane) -> [Data] {
            let key = QueueKey(nodeID: nodeID, lane: lane)
            guard var queue = queues[key], !queue.frames.isEmpty else { return [] }
            var taken = 0
            var bytes = 0
            for frame in queue.frames {
                if taken > 0 && bytes + frame.count > Frame.batchBytes { break }
                bytes += frame.count
                taken += 1
            }
            let payloads = Array(queue.frames.prefix(taken))
            queue.frames.removeFirst(taken)
            queue.bytes -= bytes
            queues[key] = queue

            return payloads
        }

        mutating func requeue(_ payloads: [Data], for nodeID: UUID, lane: Lane) {
            guard !payloads.isEmpty, peers[nodeID] != nil else { return }
            let key = QueueKey(nodeID: nodeID, lane: lane)
            var queue = queues[key, default: Queue()]
            queue.frames.insert(contentsOf: payloads, at: 0)
            queue.bytes += payloads.reduce(0) { $0 + $1.count }
            queues[key] = queue
        }
    }

    final class Bound: @unchecked Sendable {
        let slot: Slot
        let peer: Peer
        let endpoint: Endpoint
        let localID: Data
        let remoteID: Data
        private let accept = NIOLockedValueBox<Task<Void, Never>?>(nil)

        init(slot: Slot, peer: Peer, endpoint: Endpoint, localID: Data, remoteID: Data) {
            self.slot = slot
            self.peer = peer
            self.endpoint = endpoint
            self.localID = localID
            self.remoteID = remoteID
        }

        func adopt(_ task: Task<Void, Never>) {
            accept.withLockedValue { $0 = task }
        }

        func close() async {
            accept.withLockedValue { $0 }?.cancel()
            try? await endpoint.close()
        }
    }

    final class Link: @unchecked Sendable {
        let connection: Connection
        let session: Session
        let side: Side
        let peer: Peer
        let bound: Bound
        let doorbells: [Lane: AsyncStream<Void>.Continuation]
        let bells: [Lane: AsyncStream<Void>]
        private let box = NIOLockedValueBox(Box())

        private struct Box {
            var own: [Data] = []
            var tasks: [Task<Void, Never>] = []
            var tornDown = false
        }

        init(connection: Connection, session: Session, side: Side, peer: Peer, bound: Bound) {
            self.connection = connection
            self.session = session
            self.side = side
            self.peer = peer
            self.bound = bound
            var doorbells: [Lane: AsyncStream<Void>.Continuation] = [:]
            var bells: [Lane: AsyncStream<Void>] = [:]
            for lane in Lane.allCases {
                let (bell, doorbell) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
                doorbells[lane] = doorbell
                bells[lane] = bell
            }
            self.doorbells = doorbells
            self.bells = bells
        }

        var dialerID: Data { side == .dialed ? bound.localID : bound.remoteID }

        func enqueueOwn(_ frame: Data) {
            box.withLockedValue { $0.own.append(frame) }
            doorbells[.control]?.yield()
        }

        func takeOwn() -> [Data] {
            box.withLockedValue { box in
                defer { box.own = [] }

                return box.own
            }
        }

        func adopt(_ tasks: [Task<Void, Never>]) {
            let rejected = box.withLockedValue { box -> Bool in
                guard !box.tornDown else { return true }
                box.tasks += tasks

                return false
            }
            if rejected { tasks.forEach { $0.cancel() } }
        }

        func tearDown(code: Frame.CloseCode, reason: String) {
            let tasks = box.withLockedValue { box -> [Task<Void, Never>]? in
                guard !box.tornDown else { return nil }
                box.tornDown = true
                defer { box.tasks = [] }

                return box.tasks
            }
            guard let tasks else { return }
            session.close()
            doorbells.values.forEach { $0.finish() }
            try? connection.close(errorCode: code.rawValue, reason: Data(reason.utf8))
            tasks.forEach { $0.cancel() }
        }
    }

    init(localNodeID: UUID, configuration: Configuration, pairTransport: KeepTalkingTransport = .unavailable) {
        self.localNodeID = localNodeID
        self.configuration = configuration
        self.pairTransport = pairTransport
        (events, eventSink) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .bufferingNewest(1024))
    }

    // MARK: - Lifecycle

    func start() async throws {
        let first = try state.withLockedValue { state -> Bool in
            if state.isShutDown { throw DirectError.stopped }
            guard !state.started else { return false }
            state.started = true
            state.tasks.append(Task { await self.maintenanceLoop() })

            return true
        }
        guard first else { return }
        reconcileEndpoints()
        syncPairs()
    }

    func shutdown() async {
        let (bounds, links, pairs, tasks) = state.withLockedValue { state in
            state.isShutDown = true
            let bounds = Array(state.bound.values)
            let links = Array(state.links.values)
            let pairs = Array(state.pairs.values)
            let tasks = state.tasks
            state.bound = [:]
            state.links = [:]
            state.pairs = [:]
            state.tasks = []
            state.queues = [:]

            return (bounds, links, pairs, tasks)
        }
        tasks.forEach { $0.cancel() }
        await closeInvites()
        links.forEach { $0.tearDown(code: .normal, reason: "shutdown") }
        pairs.forEach { $0.tearDown() }
        for bound in bounds {
            configuration.addressBook?.remove(bound.localID)
            await bound.close()
        }
        eventSink.finish()
        log("direct host shut down")
    }

    var currentEpoch: UInt64 {
        wantedEpochs().first ?? 0
    }

    func wantedEpochs(at date: Date = Date()) -> [UInt64] {
        KeepTalkingDirectCrypto.epochs(at: date, length: configuration.epochLength, grace: configuration.epochGrace)
    }

    private func maintenanceLoop() async {
        let interval = configuration.warmInterval
        while !Task.isCancelled {
            try? await Task.sleep(for: interval)
            reconcileEndpoints()
            warmPass()
        }
    }

    // MARK: - Endpoints

    func reconcileEndpoints() {
        let epochs = wantedEpochs()
        let (toBind, toClose) = state.withLockedValue { state -> ([(Slot, Peer)], [Bound]) in
            guard state.started, !state.isShutDown else { return ([], []) }
            var wanted: Set<Slot> = []
            for peer in state.peers.values {
                for epoch in epochs { wanted.insert(Slot(nodeID: peer.nodeID, epoch: epoch)) }
            }
            var toClose: [Bound] = []
            for (slot, bound) in state.bound {
                guard wanted.contains(slot), state.peers[slot.nodeID]?.sameKeys(as: bound.peer) == true else {
                    state.bound[slot] = nil
                    toClose.append(bound)
                    continue
                }
            }
            let toBind =
                wanted
                .filter { state.bound[$0] == nil && !state.binding.contains($0) }
                .compactMap { slot in state.peers[slot.nodeID].map { (slot, $0) } }
            toBind.forEach { state.binding.insert($0.0) }

            return (toBind, toClose)
        }
        for bound in toClose { retire(bound) }
        for (slot, peer) in toBind {
            Task { await self.bind(slot, peer: peer) }
        }
    }

    private func bind(_ slot: Slot, peer: Peer) async {
        defer { state.withLockedValue { _ = $0.binding.remove(slot) } }
        do {
            let localSeed = try KeepTalkingDirectCrypto.endpointSeed(
                localPrivateKey: peer.localPrivateKey,
                remotePublicKey: peer.remotePublicKey,
                ownerNodeID: localNodeID,
                otherNodeID: peer.nodeID,
                epoch: slot.epoch
            )
            let remoteSeed = try KeepTalkingDirectCrypto.endpointSeed(
                localPrivateKey: peer.localPrivateKey,
                remotePublicKey: peer.remotePublicKey,
                ownerNodeID: peer.nodeID,
                otherNodeID: localNodeID,
                epoch: slot.epoch
            )
            let remoteID = try SecretKey.fromBytes(bytes: remoteSeed).public().toBytes()
            let relayMode =
                try configuration.relayURL.map { try RelayMode.customFromUrls(urls: [$0]) } ?? .disabled()
            let endpoint = try await Endpoint.bind(
                options: EndpointOptions(
                    preset: presetMinimal(),
                    secretKey: localSeed,
                    alpns: [Frame.alpn],
                    relayMode: relayMode
                )
            )
            do {
                if let relayURL = configuration.relayURL, let port = configuration.relayQUICPort {
                    try await endpoint.insertRelay(config: RelayConfig(url: relayURL, quicPort: port, authToken: nil))
                }
            } catch {
                try? await endpoint.close()
                throw error
            }
            let bound = Bound(
                slot: slot, peer: peer, endpoint: endpoint, localID: endpoint.id().toBytes(), remoteID: remoteID)
            let installed = state.withLockedValue { state -> Bool in
                guard state.started, !state.isShutDown, state.bound[slot] == nil,
                    state.peers[slot.nodeID]?.sameKeys(as: peer) == true,
                    wantedEpochs().contains(slot.epoch)
                else { return false }
                state.bound[slot] = bound

                return true
            }
            guard installed else {
                try? await endpoint.close()
                return
            }
            bound.adopt(Task { await self.acceptLoop(bound) })
            configuration.addressBook?.register(bound.localID, addresses: endpoint.addr().directAddresses())
            log("bound \(Self.short(bound.localID)) for \(peer.nodeID.uuidString.prefix(8)) epoch \(slot.epoch)")
            let wanted = state.withLockedValue { $0.hasQueued(peer.nodeID) } || peer.keepWarm
            if wanted { ensureLink(to: peer.nodeID) }
        } catch {
            log("binding for \(peer.nodeID.uuidString.prefix(8)) failed: \(error.localizedDescription)")
        }
    }

    private func retire(_ bound: Bound) {
        let links = state.withLockedValue { state in state.links.values.filter { $0.bound === bound } }
        for link in links { close(link, code: .normal, reason: "endpoint retired") }
        configuration.addressBook?.remove(bound.localID)
        Task { await bound.close() }
        log(
            "retired \(Self.short(bound.localID)) for \(bound.slot.nodeID.uuidString.prefix(8)) epoch \(bound.slot.epoch)"
        )
    }

    // MARK: - Allowlist

    func setPeers(_ peers: [Peer]) {
        let doomed = state.withLockedValue { state -> [Link] in
            state.peers = Dictionary(peers.map { ($0.nodeID, $0) }, uniquingKeysWith: { $1 })
            let allowed = Set(state.peers.keys)
            state.queues = state.queues.filter { allowed.contains($0.key.nodeID) }
            state.forcedSFU.formIntersection(allowed)
            var doomed: [Link] = []
            for (nodeID, link) in state.links {
                guard let peer = state.peers[nodeID], peer.sameKeys(as: link.peer) else {
                    state.links[nodeID] = nil
                    doomed.append(link)
                    continue
                }
            }

            return doomed
        }
        for link in doomed {
            link.tearDown(code: .notAllowed, reason: "no longer allowed")
            emit(.closed(link.peer.nodeID, reason: "no longer allowed"))
        }
        reconcileEndpoints()
        syncPairs()
        warmPass()
    }

    func warmPass() {
        let warm = state.withLockedValue { state -> [UUID] in
            guard state.started, !state.isShutDown else { return [] }

            return state.peers.values.filter(\.keepWarm).map(\.nodeID)
        }
        for nodeID in warm {
            ensureLink(to: nodeID)
            wakePair(nodeID)
        }
    }

    func setForcedSFU(_ forced: Bool, for nodeID: UUID) {
        let link = state.withLockedValue { state -> Link? in
            guard state.peers[nodeID] != nil else { return nil }
            if forced {
                state.forcedSFU.insert(nodeID)
            } else {
                state.forcedSFU.remove(nodeID)
            }

            return forced ? state.links[nodeID] : nil
        }
        if let link { close(link, code: .normal, reason: "forced onto the SFU") }
        if forced { wakePair(nodeID) }
    }

    // MARK: - Sending

    func send(_ payload: Data, to nodeID: UUID, lane: Lane) throws {
        let (doorbell, directTrusted, hasPair) = try state.withLockedValue {
            state -> (AsyncStream<Void>.Continuation?, Bool, Bool) in
            guard !state.isShutDown else { throw DirectError.stopped }
            guard state.peers[nodeID] != nil else { throw DirectError.unknownPeer(nodeID) }
            let key = QueueKey(nodeID: nodeID, lane: lane)
            var queue = state.queues[key, default: Queue()]
            guard queue.bytes + payload.count <= Self.queueBudget else { throw DirectError.queueFull(nodeID) }
            queue.frames.append(payload)
            queue.bytes += payload.count
            state.queues[key] = queue

            return (state.links[nodeID]?.doorbells[lane], state.directTrusted(nodeID), state.pairs[nodeID] != nil)
        }
        doorbell?.yield()
        if doorbell == nil { ensureLink(to: nodeID) }
        if !directTrusted { wakePair(nodeID) }
        if !hasPair { syncPairs() }
    }

    func dial(_ nodeID: UUID) throws {
        try state.withLockedValue { state in
            guard !state.isShutDown else { throw DirectError.stopped }
            guard state.peers[nodeID] != nil else { throw DirectError.unknownPeer(nodeID) }
            state.redialAt[nodeID] = nil
        }
        ensureLink(to: nodeID)
    }

    func redial(_ nodeID: UUID) throws {
        drop(nodeID)
        try dial(nodeID)
    }

    func networkChanged() async {
        let bounds = state.withLockedValue { state -> [Bound] in
            guard state.started, !state.isShutDown else { return [] }
            state.redialAt = [:]

            return Array(state.bound.values)
        }
        for bound in bounds { await bound.endpoint.networkChange() }
        await inviteNetworkChanged()
        warmPass()
    }

    func drop(_ nodeID: UUID) {
        guard let link = state.withLockedValue({ $0.links[nodeID] }) else { return }
        close(link, code: .normal, reason: "dropped")
    }

    // MARK: - Faults

    enum Fault: Sendable {
        case wrongPublicKey
        case wrongProtocolVersion
        case garbageOnPairTopic
    }

    func inject(_ fault: Fault, to nodeID: UUID) throws {
        let (link, pair) = state.withLockedValue { ($0.links[nodeID], $0.pairs[nodeID]) }
        switch fault {
            case .wrongPublicKey:
                guard let link, link.session.isTrusted else { throw DirectError.noLink(nodeID) }
                let stray = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
                let key = try KeepTalkingDirectCrypto.sendKey(
                    ephemeral: KeepTalkingDirectCrypto.makeEphemeral(),
                    recipientPublicKey: Data(stray),
                    senderNodeID: localNodeID,
                    recipientNodeID: nodeID
                )
                let sealer = KeepTalkingDirectCrypto.Sealer(key: key, startingAt: 1 << 40)
                let kind = Frame.Kind.envelope
                link.enqueueOwn(
                    Frame.encode(kind, try sealer.seal(Data("stale".utf8), authenticating: kind.associatedData)))
                log("injected a frame sealed to a wrong public key into \(nodeID.uuidString.prefix(8))")
            case .wrongProtocolVersion:
                guard let link else { throw DirectError.noLink(nodeID) }
                var header = link.session.streamHeader(lane: .control)
                header[header.startIndex + 1] &+= 1
                let bytes = header
                link.adopt([
                    Task {
                        guard let stream = try? await link.connection.openUni() else { return }
                        try? await stream.writeAll(buf: bytes)
                        try? await stream.finish()
                    }
                ])
                log(
                    "injected a stream with protocol version \(bytes[bytes.startIndex + 1]) into \(nodeID.uuidString.prefix(8))"
                )
            case .garbageOnPairTopic:
                guard let pair else { throw DirectError.noLink(nodeID) }
                try pair.attachment.send(Data((0..<96).map { _ in UInt8.random(in: 0...255) }), lane: .control)
                log("injected garbage on the pair topic of \(nodeID.uuidString.prefix(8))")
        }
    }

    // MARK: - Status

    func snapshot() -> [PeerStatus] {
        let current = currentEpoch

        return state.withLockedValue { state in
            state.peers.values.map { peer in
                let bounds = state.bounds(of: peer.nodeID, preferring: current)
                let preferred = bounds.first { $0.slot.epoch == current } ?? bounds.first
                var status = PeerStatus(
                    nodeID: peer.nodeID,
                    phase: state.dialing.contains(peer.nodeID) ? .dialing : .idle,
                    forcedSFU: state.forcedSFU.contains(peer.nodeID),
                    epochs: bounds.map(\.slot.epoch).sorted(),
                    localEndpointID: preferred?.localID,
                    remoteEndpointID: preferred?.remoteID
                )
                if let link = state.links[peer.nodeID] {
                    status.phase = link.session.isTrusted ? .trusted : .handshaking
                    status.side = link.side.rawValue
                    status.isDirect = link.connection.paths().first { $0.isSelected }.map { !$0.isRelay }
                }
                if let pair = state.pairs[peer.nodeID] {
                    status.sfuPhase = pair.session.isTrusted ? .trusted : .handshaking
                } else if state.pairsAttaching.contains(peer.nodeID) {
                    status.sfuPhase = .dialing
                }

                return status
            }
        }
    }

    func recentLog(_ count: Int = 200) -> [String] {
        state.withLockedValue { Array($0.log.suffix(count)) }
    }

    // MARK: - Dialling and accepting

    func ensureLink(to nodeID: UUID) {
        let now = clock.now
        let current = currentEpoch
        let target = state.withLockedValue { state -> (Peer, [Bound])? in
            guard state.started, !state.isShutDown, state.links[nodeID] == nil, !state.dialing.contains(nodeID),
                let peer = state.peers[nodeID], !state.forcedSFU.contains(nodeID),
                state.redialAt[nodeID].map({ now >= $0 }) ?? true
            else { return nil }
            let bounds = state.bounds(of: nodeID, preferring: current)
            guard !bounds.isEmpty else { return nil }
            state.dialing.insert(nodeID)

            return (peer, bounds)
        }
        guard let (peer, bounds) = target else { return }
        Task { await self.dial(peer, via: bounds) }
    }

    private func dial(_ peer: Peer, via bounds: [Bound]) async {
        defer { state.withLockedValue { _ = $0.dialing.remove(peer.nodeID) } }
        let timeout = configuration.dialTimeout
        var failure = "no endpoint to dial from"
        for bound in bounds {
            do {
                let addr = EndpointAddr(
                    id: try EndpointId.fromBytes(bytes: bound.remoteID),
                    relayUrl: peer.relayURL ?? configuration.relayURL,
                    addresses: configuration.addressBook?.addresses(of: bound.remoteID) ?? []
                )
                let connection = try await withDetachedTimeout(
                    timeout,
                    cancelOperationOnSettle: false,
                    onTimeout: { DirectError.dialTimedOut(timeout) },
                    onLateSuccess: { connection in
                        try? connection.close(
                            errorCode: Frame.CloseCode.normal.rawValue,
                            reason: Data("dial timed out".utf8)
                        )
                    }
                ) {
                    try await bound.endpoint.connect(addr: addr, alpn: Frame.alpn)
                }
                state.withLockedValue { _ = $0.redialAt.removeValue(forKey: peer.nodeID) }
                install(connection, peer: peer, side: .dialed, bound: bound)
                return
            } catch {
                failure = error.localizedDescription
            }
        }
        let retryAt = clock.now + configuration.redialBackoff
        state.withLockedValue { $0.redialAt[peer.nodeID] = retryAt }
        log("dial \(peer.nodeID.uuidString.prefix(8)) failed: \(failure)")
        emit(.dialFailed(peer.nodeID, reason: failure))
        wakePair(peer.nodeID)
    }

    private func acceptLoop(_ bound: Bound) async {
        while !Task.isCancelled, let incoming = await bound.endpoint.acceptNext() {
            Task { await self.accept(incoming, on: bound) }
        }
    }

    private func accept(_ incoming: Incoming, on bound: Bound) async {
        do {
            let accepting = try await incoming.accept()
            guard try await accepting.alpn() == Frame.alpn else {
                log("refused connection with unknown ALPN")
                return
            }
            let connection = try await accepting.connect()
            let remote = connection.remoteId().toBytes()
            let peer = state.withLockedValue { state -> Peer? in
                guard remote == bound.remoteID, let peer = state.peers[bound.slot.nodeID],
                    peer.sameKeys(as: bound.peer), !state.forcedSFU.contains(peer.nodeID)
                else { return nil }

                return peer
            }
            guard let peer else {
                try? connection.close(errorCode: Frame.CloseCode.notAllowed.rawValue, reason: Data("not allowed".utf8))
                log("refused \(Self.short(remote)) on \(Self.short(bound.localID))")
                return
            }
            install(connection, peer: peer, side: .accepted, bound: bound)
        } catch {
            log("accept failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Installing

    private func install(_ connection: Connection, peer: Peer, side: Side, bound: Bound) {
        let session: Session
        do {
            session = try Session(
                localNodeID: localNodeID,
                remoteNodeID: peer.nodeID,
                remotePublicKey: peer.remotePublicKey,
                localPrivateKey: peer.localPrivateKey
            )
        } catch {
            try? connection.close(
                errorCode: Frame.CloseCode.protocolViolation.rawValue,
                reason: Data("bad peer key".utf8)
            )
            log("peer \(peer.nodeID.uuidString.prefix(8)) has an unusable public key")
            return
        }
        let link = Link(connection: connection, session: session, side: side, peer: peer, bound: bound)
        let outcome = state.withLockedValue { state -> (installed: Bool, replaced: Link?) in
            guard !state.isShutDown, state.peers[peer.nodeID]?.sameKeys(as: peer) == true,
                state.bound[bound.slot] === bound, !state.forcedSFU.contains(peer.nodeID)
            else { return (false, nil) }
            let existing = state.links[peer.nodeID]
            if let existing, Self.keepsExisting(existing, over: link) {
                return (false, nil)
            }
            state.links[peer.nodeID] = link

            return (true, existing)
        }
        guard outcome.installed else {
            link.tearDown(code: .superseded, reason: "superseded")
            return
        }
        outcome.replaced?.tearDown(code: .superseded, reason: "superseded")
        try? connection.setMaxConcurrentUniStreams(count: 8)
        var tasks: [Task<Void, Never>] = []
        for (lane, bell) in link.bells {
            tasks.append(Task { await self.pump(link, lane: lane, bell: bell) })
        }
        let handshakeTimeout = configuration.handshakeTimeout
        tasks += [
            Task { await self.acceptStreams(link) },
            Task { await self.watchClosed(link) },
            Task {
                try? await Task.sleep(for: handshakeTimeout)
                guard !Task.isCancelled, !link.session.isTrusted else { return }
                self.close(link, code: .handshakeTimeout, reason: "handshake timed out")
            },
        ]
        link.adopt(tasks)
        log(
            "peer \(peer.nodeID.uuidString.prefix(8)) \(side.rawValue) via \(Self.selectedPath(connection)) epoch \(bound.slot.epoch)"
        )
    }

    private static func keepsExisting(_ existing: Link, over incoming: Link) -> Bool {
        guard existing.dialerID != incoming.dialerID else { return false }

        return existing.dialerID.lexicographicallyPrecedes(incoming.dialerID)
    }

    // MARK: - Writing

    private func pump(_ link: Link, lane: Lane, bell: AsyncStream<Void>) async {
        var stream: SendStream?
        do {
            if lane == .control {
                let opened = try await openStream(link, lane: lane)
                try await opened.writeAll(buf: link.session.helloFrame())
                stream = opened
            }
            for await _ in bell {
                while true {
                    guard let batch = nextBatch(link, lane: lane) else { return }
                    if batch.own.isEmpty && batch.payloads.isEmpty { break }
                    let active: SendStream
                    if let stream {
                        active = stream
                    } else {
                        active = try await openStream(link, lane: lane)
                        stream = active
                    }
                    for frame in batch.own {
                        try await active.writeAll(buf: frame)
                    }
                    for payload in batch.payloads {
                        try await active.writeAll(buf: link.session.envelopeFrame(payload))
                    }
                }
            }
            try? await stream?.finish()
        } catch {
            guard link.connection.closeReason() == nil else { return }
            log("peer \(link.peer.nodeID.uuidString.prefix(8)) write: \(error.localizedDescription)")
            close(link, code: .ioFailed, reason: "write failed")
        }
    }

    private func nextBatch(_ link: Link, lane: Lane) -> (own: [Data], payloads: [Data])? {
        let own = lane == .control ? link.takeOwn() : []
        let trusted = link.session.isTrusted

        return state.withLockedValue { state -> (own: [Data], payloads: [Data])? in
            guard state.links[link.peer.nodeID] === link else { return nil }
            guard trusted else { return (own, []) }

            return (own, state.drain(link.peer.nodeID, lane: lane))
        }
    }

    private func openStream(_ link: Link, lane: Lane) async throws -> SendStream {
        let stream = try await link.connection.openUni()
        try await stream.setPriority(p: KeepTalkingIrohPeerFrame.priority(.lane(lane)))
        try await stream.writeAll(buf: link.session.streamHeader(lane: lane))

        return stream
    }

    // MARK: - Reading

    private func acceptStreams(_ link: Link) async {
        while !Task.isCancelled {
            guard let recv = try? await link.connection.acceptUni() else { return }
            link.adopt([Task { await self.read(recv, link: link) }])
        }
    }

    private func read(_ recv: RecvStream, link: Link) async {
        do {
            let header = try await recv.readExact(size: UInt32(Frame.streamHeaderLength))
            let lane = try link.session.acceptHeader(header)
            while let prefix = try await KeepTalkingIrohFraming.readPrefixOrEnd(recv) {
                let length = Int(prefix.readBigEndianUInt32(at: prefix.startIndex))
                let limit = link.session.isTrusted ? Frame.maxFrameLength : Frame.maxUntrustedFrameLength
                guard (1...limit).contains(length) else { throw Session.SessionError.malformed }
                let frame = try await recv.readExact(size: UInt32(length))
                try await handle(frame, lane: lane, link: link)
            }
        } catch let error as Session.SessionError {
            try? await recv.stop(errorCode: 1)
            reject(link, error)
        } catch {
            try? await recv.stop(errorCode: 1)
            guard link.connection.closeReason() == nil else { return }
            log("peer \(link.peer.nodeID.uuidString.prefix(8)) read: \(error.localizedDescription)")
            close(link, code: .ioFailed, reason: "read failed")
        }
    }

    private func handle(_ frame: Data, lane: Lane, link: Link) async throws {
        switch try link.session.receive(frame) {
            case .none:
                return
            case .reply(let reply):
                link.enqueueOwn(reply)
            case .trusted:
                link.doorbells.values.forEach { $0.yield() }
                log("peer \(link.peer.nodeID.uuidString.prefix(8)) trusted on direct")
                emit(.trusted(link.peer.nodeID, path: .direct))
            case .envelope(let payload):
                guard await link.session.waitUntilTrusted() else { throw Session.SessionError.untrusted }
                emit(.received(link.peer.nodeID, lane: lane, payload: payload, path: .direct))
        }
    }

    private func reject(_ link: Link, _ error: Session.SessionError) {
        switch error {
            case .cannotOpen:
                close(link, code: .staleKey, reason: "stale key", failure: .cannotOpen)
            case .wrongConfirm:
                close(link, code: .staleKey, reason: "stale key", failure: .wrongConfirm)
            case .versionMismatch(let version):
                close(link, code: .versionMismatch, reason: "protocol version \(version)")
            case .senderMismatch:
                close(link, code: .senderMismatch, reason: "sender mismatch")
            case .ephemeralChanged, .malformed, .untrusted:
                close(link, code: .protocolViolation, reason: "protocol violation")
        }
    }

    // MARK: - Closing

    private func watchClosed(_ link: Link) async {
        let reason = await link.connection.closed()
        let failure: TrustFailure? =
            Frame.peerCloseCode(reason) == Frame.CloseCode.staleKey.rawValue ? .peerCouldNotOpen : nil
        close(link, code: .normal, reason: reason, failure: failure)
    }

    private func close(_ link: Link, code: Frame.CloseCode, reason: String, failure: TrustFailure? = nil) {
        let wasCurrent = state.withLockedValue { state -> Bool in
            guard state.links[link.peer.nodeID] === link else { return false }
            state.links[link.peer.nodeID] = nil

            return true
        }
        link.tearDown(code: code, reason: reason)
        if let failure {
            log("peer \(link.peer.nodeID.uuidString.prefix(8)) failed trust: \(failure.rawValue)")
            emit(.trustFailed(link.peer.nodeID, failure))
        }
        guard wasCurrent else { return }
        log("peer \(link.peer.nodeID.uuidString.prefix(8)) closed: \(reason)")
        emit(.closed(link.peer.nodeID, reason: reason))
        if failure == nil { wakePair(link.peer.nodeID) }
    }

    // MARK: - Helpers

    func emit(_ event: Event) {
        eventSink.yield(event)
    }

    func log(_ text: String) {
        #if canImport(os)
        Self.logger.info("\(text, privacy: .public)")
        #else
        Self.logger.debug("\(text)")
        #endif
        state.withLockedValue { state in
            state.log.append(text)
            if state.log.count > Self.maxEvents {
                state.log.removeFirst(state.log.count - Self.maxEvents)
            }
        }
    }

    static func short(_ bytes: Data) -> String {
        String(KeepTalkingIrohTransportHost.hex(bytes).prefix(10))
    }

    private static func selectedPath(_ connection: Connection) -> String {
        guard let selected = connection.paths().first(where: { $0.isSelected }) else { return "no path" }

        return selected.isRelay ? "relay" : "direct"
    }
}
#endif
