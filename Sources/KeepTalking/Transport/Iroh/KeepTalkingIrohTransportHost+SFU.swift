#if canImport(IrohLib)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IrohLib

/// The SFU session: one connection to `kt-sfu` (`keeptalking/sfu/3`), kept
/// up best effort. Room management rides the session stream; publishes ride
/// a stream per lane — control and interactive long-lived, a stream per bulk
/// frame — each drained from its own byte-bounded queue, so no lane waits
/// behind another. On (re)connect one FOLLOW carries every attached topic, and
/// the lanes hold their frames until the rosters are in.
extension KeepTalkingIrohTransportHost {
    static let sfuLaneGate: Duration = .seconds(3)

    func sfuLoop(_ endpoint: Endpoint) async {
        var attempt = 0
        while !Task.isCancelled, !state.withLockedValue({ $0.isShutDown }) {
            setSFUStatus(.connecting(attempt: attempt))
            let started = clock.now
            var session: Connection?
            var tasks: [Task<Void, Never>] = []
            do {
                let sfuID = try await resolveSFU(endpoint)
                let connection = try await endpoint.connect(
                    addr: EndpointAddr(
                        id: try EndpointId.fromString(s: sfuID),
                        relayUrl: configuration.relayURL,
                        addresses: []
                    ),
                    alpn: KeepTalkingIrohSFUFrame.alpn
                )
                session = connection
                let stream = try await connection.openBi()
                // Room management goes out with control traffic, ahead of
                // interactive and bulk publishes.
                try await stream.send().setPriority(p: KeepTalkingIrohPeerFrame.priority(.lane(.control)))
                var streams: [Data: AsyncStream<Void>] = [:]
                var bells: [Data: AsyncStream<Void>.Continuation] = [:]
                for key in [Self.sfuSessionQueue] + Lane.allCases.map(Self.sfuQueue) {
                    let (doorbell, bell) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
                    streams[key] = doorbell
                    bells[key] = bell
                }
                let latency = clock.now - started
                let ready = state.withLockedValue { state -> Bool in
                    guard !state.isShutDown else { return false }
                    state.sfu.connection = connection
                    state.sfu.resolvedID = sfuID
                    state.sfu.doorbells = bells
                    state.sfu.connectLatency = latency
                    state.sfu.connectedSince = Date()
                    state.sfu.status = .ready
                    state.sfu.retryNow = false
                    state.sfu.lostAt = nil
                    var frames: [Data] = []
                    if !state.attachments.isEmpty {
                        let rooms = state.attachments.map { topic, attachment in
                            KeepTalkingIrohSFUFrame.Presence(topic: topic, blob: attachment.blob)
                        }
                        frames.append(KeepTalkingIrohSFUFrame.encode(.follow(rooms)))
                    }
                    // LISTEN is off for a newly followed room, so it goes after.
                    for (topic, attachment) in state.attachments where attachment.isListening {
                        frames.append(KeepTalkingIrohSFUFrame.encode(.listen(topic: topic, on: true)))
                    }
                    state.outbound.remove(Self.sfuSessionQueue)
                    for frame in frames {
                        state.outbound.enqueue(frame, for: Self.sfuSessionQueue)
                    }
                    state.sfu.lanesOpen = state.attachments.isEmpty
                    return true
                }
                guard ready else {
                    bells.values.forEach { $0.finish() }
                    try? connection.close(errorCode: 0, reason: Data("stopped".utf8))
                    continue
                }
                let sessionSend = stream.send()
                let sessionDoorbell = streams[Self.sfuSessionQueue]!
                tasks.append(
                    Task {
                        await self.sfuSessionPump(connection, send: sessionSend, doorbell: sessionDoorbell)
                    })
                for lane in Lane.allCases {
                    let doorbell = streams[Self.sfuQueue(lane)]!
                    tasks.append(Task { await self.sfuLanePump(connection, lane: lane, doorbell: doorbell) })
                }
                tasks.append(Task { await self.sfuAcceptLanes(connection) })
                tasks.append(Task { await self.sfuDatagramLoop(connection) })
                tasks.append(
                    Task {
                        try? await Task.sleep(for: Self.sfuLaneGate, clock: self.clock)
                        self.openSFULanes(connection: connection)
                    })
                bells.values.forEach { $0.yield() }
                attempt = 0
                setOutdated(false)
                log("SFU connected in \(Self.ms(latency))")
                notifyAllContexts { $0.sfuStateChanged() }

                let recv = stream.recv()
                while !Task.isCancelled {
                    let prefix = try await recv.readExact(size: 4)
                    let length = try KeepTalkingIrohSFUFrame.frameLength(fromPrefix: prefix)
                    let body = try await recv.readExact(size: UInt32(length))
                    if let frame = try? KeepTalkingIrohSFUFrame.decodeServer(body) {
                        handleSFUFrame(frame, connection: connection)
                    } else {
                        state.withLockedValue { $0.sfu.skippedFrames += 1 }
                    }
                }
            } catch {
                log("SFU: \(error.localizedDescription)")
                if session == nil { state.withLockedValue { $0.sfu.resolvedID = nil } }
            }
            tasks.forEach { $0.cancel() }
            let lostAt = clock.now
            let connection = state.withLockedValue { state -> Connection? in
                let connection = state.sfu.connection
                if connection != nil { state.sfu.lostAt = lostAt }
                state.sfu.doorbells.values.forEach { $0.finish() }
                state.sfu.doorbells = [:]
                state.sfu.lanesOpen = false
                state.sfu.connection = nil
                state.sfu.connectedSince = nil
                state.sfu.writingSince = [:]
                state.sfu.pendingRosters = [:]
                state.sfu.status = .connecting(attempt: attempt + 1)
                state.outbound.remove(Self.sfuSessionQueue)
                state.membership.markAllUnjoined()
                return connection
            }
            try? (connection ?? session)?.close(errorCode: 0, reason: Data("reconnect".utf8))
            attempt += 1
            notifyAllContexts { $0.sfuStateChanged() }
            if connection != nil { forgetRoster(lostAt: lostAt) }
            let isOutdated = state.withLockedValue { $0.sfu.isOutdated }
            await sfuRetryWait(isOutdated ? Self.sfuOutdatedRetry : .seconds(min(1 << min(attempt - 1, 3), 8)))
        }
    }

    /// Stops counting the lost session's roster after `rosterGrace`, unless a
    /// new session came up.
    private func forgetRoster(lostAt: Instant) {
        Task { [weak self, clock] in
            try? await Task.sleep(for: Self.rosterGrace, clock: clock)
            guard let self, state.withLockedValue({ $0.sfu.lostAt == lostAt }) else { return }
            mutateLinks(touching: nil) { $0.membership.clearListed() }
            log("SFU gone for \(Self.rosterGrace); only linked members count as online")
        }
    }

    /// Waits `delay` before the next attempt, or less when the network
    /// changes: whatever failed on the old one may work now.
    private func sfuRetryWait(_ delay: Duration) async {
        let (wake, bell) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let changed = state.withLockedValue { state -> Bool in
            defer { state.sfu.retryNow = false }
            if !state.sfu.retryNow { state.sfu.retryBell = bell }
            return state.sfu.retryNow
        }
        guard !changed else { return }
        let timer = Task {
            try? await Task.sleep(for: delay, clock: clock)
            bell.finish()
        }
        for await _ in wake { break }
        timer.cancel()
        state.withLockedValue { $0.sfu.retryBell = nil }
    }

    /// Opens the lanes of `connection`'s session (once its subscriptions are
    /// in, or the gate timed out) and lets queued publishes go.
    private func openSFULanes(connection: Connection) {
        let opened = state.withLockedValue { state -> (Bool, [AsyncStream<Void>.Continuation]) in
            guard state.sfu.connection?.stableId() == connection.stableId(), !state.sfu.lanesOpen else {
                return (false, [])
            }
            state.sfu.lanesOpen = true
            return (true, Lane.allCases.compactMap { state.sfu.doorbells[Self.sfuQueue($0)] })
        }
        guard opened.0 else { return }
        opened.1.forEach { $0.yield() }
        notifyAllContexts { $0.sfuStateChanged() }
    }

    /// Writes room management on the session stream.
    private func sfuSessionPump(_ connection: Connection, send: SendStream, doorbell: AsyncStream<Void>) async {
        await drainSFU(connection, queue: Self.sfuSessionQueue, doorbell: doorbell, paced: false) { batch in
            for frame in batch { try await send.writeAll(buf: frame) }
        }
    }

    /// Writes a batch of frames for one lane onto `connection` (one fresh uni
    /// stream per frame for `.bulk`, or reusing `stream` for other lanes).
    static func writeLaneBatch(
        _ batch: [Data],
        lane: Lane,
        streamType: KeepTalkingIrohPeerFrame.StreamType,
        on connection: Connection,
        stream: inout SendStream?
    ) async throws {
        for frame in batch {
            if lane == .bulk {
                let bulk = try await connection.openUni()
                try await bulk.setPriority(p: KeepTalkingIrohPeerFrame.priority(streamType))
                var bytes = Data([streamType.preamble])
                bytes.append(frame)
                try await bulk.writeAll(buf: bytes)
                try await bulk.finish()
            } else {
                let activeStream: SendStream
                if let existing = stream {
                    activeStream = existing
                } else {
                    let opened = try await connection.openUni()
                    try await opened.setPriority(p: KeepTalkingIrohPeerFrame.priority(streamType))
                    try await opened.writeAll(buf: Data([streamType.preamble]))
                    stream = opened
                    activeStream = opened
                }
                try await activeStream.writeAll(buf: frame)
            }
        }
    }

    /// Writes one lane: control and interactive on one long-lived stream
    /// each, bulk on a stream per frame.
    private func sfuLanePump(_ connection: Connection, lane: Lane, doorbell: AsyncStream<Void>) async {
        let streamType = KeepTalkingIrohPeerFrame.StreamType.lane(lane)
        var stream: SendStream?
        await drainSFU(
            connection, queue: Self.sfuQueue(lane), doorbell: doorbell, paced: true, oneAtATime: lane == .bulk
        ) {
            batch in
            try await Self.writeLaneBatch(
                batch,
                lane: lane,
                streamType: streamType,
                on: connection,
                stream: &stream
            )
        }
    }

    /// Drains one SFU queue whenever its doorbell rings, pacing publishes
    /// below the SFU's limits and recording when a write is in flight (for
    /// stall detection). A write failure ends the session.
    private func drainSFU(
        _ connection: Connection,
        queue: Data,
        doorbell: AsyncStream<Void>,
        paced: Bool,
        oneAtATime: Bool = false,
        write: ([Data]) async throws -> Void
    ) async {
        let stableID = connection.stableId()
        do {
            for await _ in doorbell {
                while true {
                    let now = clock.now
                    let next = state.withLockedValue { state -> (batch: [Data], wait: Duration)? in
                        guard state.sfu.connection?.stableId() == stableID else { return nil }
                        guard queue == Self.sfuSessionQueue || state.sfu.lanesOpen else { return ([], .zero) }
                        let batch = state.outbound.drain(queue, upTo: oneAtATime ? 1 : 512 * 1024)
                        state.sfu.writingSince[queue] = batch.isEmpty ? nil : now
                        guard paced, !batch.isEmpty else { return (batch, .zero) }
                        let bytes = batch.reduce(0) { $0 + $1.count }
                        return (batch, state.sfu.pace(frames: batch.count, bytes: bytes, now: now))
                    }
                    guard let next else { return }
                    if next.batch.isEmpty { break }
                    if next.wait > .zero { try await Task.sleep(for: next.wait, clock: clock) }
                    try await write(next.batch)
                }
                state.withLockedValue { $0.sfu.writingSince[queue] = nil }
            }
        } catch {
            try? connection.close(errorCode: 1, reason: Data("write failed".utf8))
        }
    }

    /// Reads the lane streams the SFU opens to us: DELIVER frames until the
    /// stream ends (a bulk stream carries one).
    private func sfuAcceptLanes(_ connection: Connection) async {
        while !Task.isCancelled {
            guard let recv = try? await connection.acceptUni() else { return }
            Task {
                guard let preamble = try? await recv.readExact(size: 1).first,
                    case .lane(let lane)? = KeepTalkingIrohPeerFrame.StreamType(preamble: preamble)
                else {
                    try? await recv.stop(errorCode: 1)
                    return
                }
                do {
                    while let prefix = try await KeepTalkingIrohFraming.readPrefixOrEnd(recv) {
                        let length = try KeepTalkingIrohSFUFrame.frameLength(fromPrefix: prefix)
                        let body = try await recv.readExact(size: UInt32(length))
                        if let frame = try? KeepTalkingIrohSFUFrame.decodeServer(body) {
                            handleSFUFrame(frame, connection: connection)
                        } else {
                            state.withLockedValue { $0.sfu.skippedFrames += 1 }
                        }
                        if lane == .bulk { break }
                    }
                } catch {
                    try? await recv.stop(errorCode: 1)
                }
            }
        }
    }

    private func sfuDatagramLoop(_ connection: Connection) async {
        while !Task.isCancelled {
            guard let datagram = try? await connection.readDatagram() else { return }
            guard let split = KeepTalkingIrohSFUFrame.splitDatagram(datagram) else { continue }
            let sink = state.withLockedValue { state -> KeepTalkingIrohAttachment? in
                state.attachments[split.topic]?.sfuDatagramsReceived += 1
                return state.attachments[split.topic]?.sink
            }
            sink?.deliverRealtime(split.payload, from: nil)
        }
    }

    /// An SFU write has made no progress for `sfuStallTimeout`; returns the
    /// connection to close.
    func stalledSFU(now: Instant) -> Connection? {
        state.withLockedValue { state in
            guard state.sfu.writingSince.values.contains(where: { now - $0 >= Self.sfuStallTimeout }) else {
                return nil
            }
            return state.sfu.connection
        }
    }

    private func setSFUStatus(_ status: SFUStatus) {
        state.withLockedValue { state in
            state.sfu.status = status
            if case .connecting = status { state.sfu.attempts += 1 }
        }
    }

    private func setOutdated(_ isOutdated: Bool) {
        let changed = state.withLockedValue { state -> Bool in
            guard !state.isShutDown, state.sfu.isOutdated != isOutdated else { return false }
            state.sfu.isOutdated = isOutdated
            return true
        }
        if changed { outdatedContinuation.yield(isOutdated) }
    }

    /// The SFU id from configuration or `<relay>/kt/sfu`, kept while dials
    /// succeed. A looked-up QAD port is applied to the relay.
    private func resolveSFU(_ endpoint: Endpoint) async throws -> String {
        if let cached = state.withLockedValue({ $0.sfu.resolvedID }) { return cached }
        let configured = configuration.configuredSFU
        let info: KeepTalkingSFUInfo
        do {
            info = try await KeepTalkingSFUInfo.fetch(relayURL: configuration.relayURL)
        } catch {
            if let configured { return configured }
            throw HostError.sfuInfo(error.localizedDescription)
        }
        if let configured, configured != info.sfu { return configured }
        let compatibility = info.compatibility
        setOutdated(compatibility == .clientOutdated)
        guard compatibility == .matches else {
            let theirs = info.version.map { "version \($0)" } ?? "an unnumbered version"
            throw HostError.sfuInfo("the SFU speaks \(theirs), this build \(KeepTalkingIrohSFUFrame.version)")
        }
        if configuration.relayQUICPort == nil, let port = info.qadPort {
            try? await endpoint.insertRelay(
                config: RelayConfig(url: configuration.relayURL, quicPort: port, authToken: nil)
            )
        }
        log("SFU id \(info.sfu.prefix(10)) from \(URL(string: configuration.relayURL)?.host() ?? "relay")")
        return info.sfu
    }

    // MARK: - Frames

    private func handleSFUFrame(_ frame: KeepTalkingIrohSFUFrame.Server, connection: Connection) {
        switch frame {
            case .roster(let rooms, let more):
                let complete = state.withLockedValue { state -> [(Data, [KeepTalkingIrohSFUFrame.Member])] in
                    for room in rooms { state.sfu.pendingRosters[room.topic, default: []] += room.members }
                    let unfinished = more ? rooms.last?.topic : nil
                    return rooms.compactMap { room in
                        guard room.topic != unfinished,
                            let members = state.sfu.pendingRosters.removeValue(forKey: room.topic)
                        else { return nil }
                        return (room.topic, members)
                    }
                }
                for (topic, members) in complete { applyRoster(topic: topic, members: members) }
                let allJoined = state.withLockedValue { state in
                    state.attachments.keys.allSatisfy { state.membership.contexts[$0]?.joined == true }
                }
                if allJoined { openSFULanes(connection: connection) }
            case .online(let endpointID, let rooms):
                for room in rooms { learnFromSFU(topic: room.topic, reportedID: endpointID, blob: room.blob) }
            case .offline(let endpointID, let topics):
                for topic in topics { sfuDropped(topic: topic, members: [endpointID]) }
            case .deliver(let topic, let body):
                guard let first = body.first, let kind = FrameKind(rawValue: first), kind != .hello else { return }
                let sink = state.withLockedValue { state -> KeepTalkingIrohAttachment? in
                    state.attachments[topic]?.sfuReceived += 1
                    return state.attachments[topic]?.sink
                }
                sink?.deliver(kind, payload: Data(body.dropFirst()), from: nil, route: .sfu)
            case .error(let topic, let reason):
                let scope = topic == KeepTalkingIrohSFUFrame.noTopic ? "" : " (topic \(Self.hex(topic).prefix(10)))"
                log("SFU error\(scope): \(reason)")
        }
    }

    /// A roster is the whole room: members it lacks left the SFU while our
    /// session was down (`sfuDropped` decides whether they leave us too);
    /// then learn the current ones. After a lost session, whoever is there
    /// may have said things we missed.
    private func applyRoster(topic: Data, members: [KeepTalkingIrohSFUFrame.Member]) {
        let present = Set(members.map(\.endpointID))
        let (sink, absent, again) = state.withLockedValue { state -> (KeepTalkingIrohAttachment?, [Data], Bool) in
            let again = state.membership.markJoined(topic)
            let absent = state.membership.members(of: topic).map(\.main).filter { !present.contains($0) }
            return (state.attachments[topic]?.sink, absent, again)
        }
        sfuDropped(topic: topic, members: absent)
        log("topic \(Self.hex(topic).prefix(10)) roster: \(members.count) other member(s)")
        for member in members where !member.blob.isEmpty {
            learnFromSFU(topic: topic, reportedID: member.endpointID, blob: member.blob)
        }
        sink?.sfuJoined()
        if again, let sink { sink.presenceMayHaveChanged(moved: onlineNodes(of: topic)) }
    }

    /// The SFU no longer lists `members` in `topic`. Its roster is only
    /// discovery: whoever a link still reaches, or Bluetooth may, stays.
    private func sfuDropped(topic: Data, members: [Data]) {
        guard !members.isEmpty else { return }
        let now = clock.now
        let (departures, orphans, kept) = mutateLinks(touching: Set(members)) {
            state -> ([(KeepTalkingIrohMembership.Departure, KeepTalkingIrohAttachment?)], [LinkIO], [Data]) in
            var departures: [(KeepTalkingIrohMembership.Departure, KeepTalkingIrohAttachment?)] = []
            var kept: [Data] = []
            let bluetoothUsable = state.bluetooth.myID != nil
            for main in members {
                let table = state.table
                if let departure = state.membership.sfuDropped(
                    main,
                    in: topic,
                    now: now,
                    bluetoothUsable: bluetoothUsable,
                    reachable: table.isCarrying
                ) {
                    departures.append((departure, state.attachments[topic]?.sink))
                } else if state.membership.contexts[topic]?.members[main] != nil {
                    kept.append(main)
                }
            }
            let orphans = state.dropUnneededLinks(among: departures.flatMap(\.0.unlink))
            return (departures, orphans, kept)
        }
        orphans.forEach { Self.tearDown($0, reason: "left") }
        for (departure, sink) in departures {
            log("topic \(Self.hex(topic).prefix(10)) left by \(departure.nodeID.uuidString.prefix(8))")
            sink?.memberLeft(departure.nodeID)
        }
        for main in kept {
            log(
                "topic \(Self.hex(topic).prefix(10)): \(Self.hex(main).prefix(10)) left the SFU; kept (reachable or Bluetooth)"
            )
        }
    }

    /// Opens a member's sealed presence. Only a blob this context's secret
    /// opens, carrying the very id the SFU reported, makes a member.
    private func learnFromSFU(topic: Data, reportedID: Data, blob: Data) {
        guard let key = state.withLockedValue({ $0.membership.contexts[topic]?.key }) else { return }
        guard let presence = KeepTalkingIrohPresenceSeal.open(blob, key: key) else {
            log("presence from \(Self.hex(reportedID).prefix(10)) does not open")
            return
        }
        let now = clock.now
        let learned = mutateLinks(touching: [reportedID]) { state in
            let myID = state.myEndpointID
            return state.membership.learn(presence, in: topic, from: .sfu(reportedID: reportedID), myID: myID, now: now)
        }
        switch learned {
            case .member(let nodeID, let main, let isNew):
                if isNew { log("member \(nodeID.uuidString.prefix(8)) @ \(Self.hex(main).prefix(10))") }
                ensureLink(to: main, kind: .network)
                if let bluetooth = presence.bluetoothEndpointID { ensureLink(to: bluetooth, kind: .bluetooth) }
            case .ourselves:
                return
            case .rejected(let reason):
                log("presence from \(Self.hex(reportedID).prefix(10)) rejected: \(reason)")
        }
    }
}
#endif
