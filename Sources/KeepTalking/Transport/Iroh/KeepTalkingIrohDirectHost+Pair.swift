#if canImport(IrohLib)
import Foundation
import NIOConcurrencyHelpers

extension KeepTalkingIrohDirectHost {
    final class PairLink: @unchecked Sendable {
        let peer: Peer
        let session: Session
        let attachment: any KeepTalkingTransportPairAttachment
        let doorbell: AsyncStream<Void>.Continuation
        let bell: AsyncStream<Void>
        let messages: AsyncStream<Data>
        private let inbox: AsyncStream<Data>.Continuation
        private let box = NIOLockedValueBox(Box())

        private struct Box {
            var tasks: [Task<Void, Never>] = []
            var helloLoop: Task<Void, Never>?
            var tornDown = false
        }

        init(
            peer: Peer,
            session: Session,
            attachment: any KeepTalkingTransportPairAttachment,
            doorbell: AsyncStream<Void>.Continuation,
            bell: AsyncStream<Void>,
            inbox: AsyncStream<Data>.Continuation,
            messages: AsyncStream<Data>
        ) {
            self.peer = peer
            self.session = session
            self.attachment = attachment
            self.doorbell = doorbell
            self.bell = bell
            self.inbox = inbox
            self.messages = messages
        }

        func adopt(_ tasks: [Task<Void, Never>]) {
            let rejected = box.withLockedValue { box -> Bool in
                guard !box.tornDown else { return true }
                box.tasks += tasks

                return false
            }
            if rejected { tasks.forEach { $0.cancel() } }
        }

        func startHelloLoop(_ make: () -> Task<Void, Never>) {
            box.withLockedValue { box in
                guard !box.tornDown, box.helloLoop == nil else { return }
                box.helloLoop = make()
            }
        }

        func helloLoopEnded() {
            box.withLockedValue { $0.helloLoop = nil }
        }

        func tearDown() {
            let tasks = box.withLockedValue { box -> [Task<Void, Never>]? in
                guard !box.tornDown else { return nil }
                box.tornDown = true
                defer {
                    box.tasks = []
                    box.helloLoop = nil
                }

                return box.tasks + [box.helloLoop].compactMap { $0 }
            }
            guard let tasks else { return }
            session.close()
            doorbell.finish()
            inbox.finish()
            attachment.detach()
            tasks.forEach { $0.cancel() }
        }
    }

    // MARK: - Attaching

    func syncPairs() {
        guard let multiplexer = pairTransport.multiplexer else { return }
        let (wanted, doomed) = state.withLockedValue { state -> ([Peer], [PairLink]) in
            guard !state.isShutDown, state.started else { return ([], []) }
            var doomed: [PairLink] = []
            for (nodeID, pair) in state.pairs {
                guard let peer = state.peer(for: nodeID), peer.sameKeys(as: pair.peer) else {
                    state.pairs[nodeID] = nil
                    doomed.append(pair)
                    continue
                }
            }
            let wanted = state.peers.values.filter {
                state.pairs[$0.nodeID] == nil && !state.pairsAttaching.contains($0.nodeID)
            }
            wanted.forEach { state.pairsAttaching.insert($0.nodeID) }

            return (Array(wanted), doomed)
        }
        doomed.forEach { $0.tearDown() }
        for peer in wanted {
            Task { await self.attachPair(peer, on: multiplexer) }
        }
    }

    private func attachPair(_ peer: Peer, on multiplexer: any KeepTalkingTransportMultiplexer) async {
        defer { state.withLockedValue { _ = $0.pairsAttaching.remove(peer.nodeID) } }
        let (messages, inbox) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(256))
        let (bell, doorbell) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let room = KeepTalkingTransportPairRoom(
            localNodeID: localNodeID,
            remoteNodeID: peer.nodeID,
            localPublicKey: peer.localPublicKey,
            remotePublicKey: peer.remotePublicKey
        )
        let pair: PairLink
        do {
            let session = try Session(
                localNodeID: localNodeID,
                remoteNodeID: peer.nodeID,
                remotePublicKey: peer.remotePublicKey,
                localPrivateKey: peer.localPrivateKey
            )
            let attachment = try await multiplexer.attachPair(room) { event in
                switch event {
                    case .frame(let message): inbox.yield(message)
                    case .readyToSend: doorbell.yield()
                    case .statusChanged, .log: break
                }
            }
            pair = PairLink(
                peer: peer,
                session: session,
                attachment: attachment,
                doorbell: doorbell,
                bell: bell,
                inbox: inbox,
                messages: messages
            )
        } catch {
            log("pair room for \(peer.nodeID.uuidString.prefix(8)) failed: \(error.localizedDescription)")
            return
        }
        let (installed, wake) = state.withLockedValue { state -> (Bool, Bool) in
            guard !state.isShutDown, let current = state.peer(for: peer.nodeID), current.sameKeys(as: peer),
                state.pairs[peer.nodeID] == nil
            else { return (false, false) }
            state.pairs[peer.nodeID] = pair

            return (true, state.hasQueued(peer.nodeID) && !state.directTrusted(peer.nodeID))
        }
        guard installed else {
            pair.tearDown()
            return
        }
        pair.adopt([
            Task { await self.pairInbox(pair) },
            Task { await self.pairPump(pair) },
        ])
        log("pair room for \(peer.nodeID.uuidString.prefix(8)) attached")
        if wake { wakePair(peer.nodeID) }
    }

    // MARK: - Handshake

    func wakePair(_ nodeID: UUID) {
        let pair = state.withLockedValue { state -> PairLink? in
            guard let pair = state.pairs[nodeID], !state.directTrusted(nodeID) else { return nil }

            return pair
        }
        guard let pair else { return }
        pair.doorbell.yield()
        sayHello(on: pair)
    }

    private func sayHello(on pair: PairLink) {
        guard !pair.session.isTrusted else { return }
        let interval = configuration.pairHelloInterval
        pair.startHelloLoop {
            Task {
                while !Task.isCancelled, !pair.session.isTrusted {
                    if let hello = try? pair.session.helloFrame() {
                        self.publish(hello, lane: .control, on: pair)
                    }
                    try? await Task.sleep(for: interval)
                }
                pair.helloLoopEnded()
            }
        }
    }

    // MARK: - Reading

    private func pairInbox(_ pair: PairLink) async {
        for await message in pair.messages {
            handlePair(message, pair: pair)
        }
    }

    private func handlePair(_ message: Data, pair: PairLink) {
        let nodeID = pair.peer.nodeID
        let bytes = Data(message)
        do {
            guard bytes.count > Frame.streamHeaderLength + 4 else { throw Session.SessionError.malformed }
            let lane = try pair.session.acceptHeader(Data(bytes.prefix(Frame.streamHeaderLength)), allowRekey: true)
            let rest = Data(bytes.dropFirst(Frame.streamHeaderLength))
            guard Int(rest.readBigEndianUInt32(at: rest.startIndex)) == rest.count - 4 else {
                throw Session.SessionError.malformed
            }
            switch try pair.session.receive(Data(rest.dropFirst(4))) {
                case .none:
                    return
                case .reply(let reply):
                    publish(reply, lane: .control, on: pair)
                    sayHello(on: pair)
                case .trusted:
                    pair.doorbell.yield()
                    log("peer \(nodeID.uuidString.prefix(8)) trusted on sfu")
                    emit(.trusted(nodeID, path: .sfu))
                case .envelope(let payload):
                    guard !pair.session.isTrusted else {
                        emit(.received(nodeID, lane: lane, payload: payload, path: .sfu))
                        return
                    }
                    sayHello(on: pair)
                    pair.adopt([
                        Task {
                            guard await pair.session.waitUntilTrusted() else { return }
                            self.emit(.received(nodeID, lane: lane, payload: payload, path: .sfu))
                        }
                    ])
            }
        } catch {
            log("pair \(nodeID.uuidString.prefix(8)) dropped a frame: \(error)")
        }
    }

    // MARK: - Writing

    private func pairPump(_ pair: PairLink) async {
        let nodeID = pair.peer.nodeID
        for await _ in pair.bell {
            lanes: for lane in Lane.allCases {
                while true {
                    let payloads = state.withLockedValue { state -> [Data] in
                        guard state.pairs[nodeID] === pair, pair.session.isTrusted,
                            !state.directTrusted(nodeID)
                        else { return [] }

                        return state.drain(nodeID, lane: lane)
                    }
                    if payloads.isEmpty { continue lanes }
                    for (index, payload) in payloads.enumerated() {
                        let sent = (try? pair.session.envelopeFrame(payload)).map {
                            publish($0, lane: lane, on: pair)
                        }
                        guard sent == true else {
                            let rest = Array(payloads[index...])
                            state.withLockedValue { $0.requeue(rest, for: nodeID, lane: lane) }
                            continue lanes
                        }
                    }
                }
            }
        }
    }

    @discardableResult
    func publish(_ frame: Data, lane: Lane, on pair: PairLink) -> Bool {
        var message = pair.session.streamHeader(lane: lane)
        message.append(frame)
        do {
            try pair.attachment.send(message, lane: lane)

            return true
        } catch {
            log("pair send to \(pair.peer.nodeID.uuidString.prefix(8)) failed: \(error.localizedDescription)")

            return false
        }
    }
}
#endif
