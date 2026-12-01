#if canImport(IrohLib)
import Foundation
import IrohLib

/// Upkeep and Bluetooth: the once-a-second maintenance pass, the network
/// gate, lending and returning the process-wide Bluetooth endpoint, and
/// finding nearby devices without the SFU.
extension KeepTalkingIrohTransportHost {
    // MARK: - Maintenance

    /// Once a second: forgets members nothing has reached for
    /// `memberRetention`, closes accepted links that never showed a shared
    /// context, ends an SFU session whose writes stalled, runs the Bluetooth
    /// gate and offline discovery.
    func maintenanceLoop() async {
        while !Task.isCancelled, !state.withLockedValue({ $0.isShutDown }) {
            let now = clock.now
            sweep(now: now)
            keepLinksAlive(now: now)
            keepMeshLinks(now: now)
            if let stalled = stalledSFU(now: now) {
                log("SFU writes stalled for \(Self.sfuStallTimeout); reconnecting")
                try? stalled.close(errorCode: 1, reason: Data("stalled".utf8))
            }
            if configuration.bluetooth != .off {
                runBluetoothGate(now: now)
                discoverNearby(at: now)
            }
            try? await Task.sleep(for: .seconds(1), clock: clock)
        }
    }

    private func sweep(now: Instant) {
        let (departures, orphans) = mutateLinks(touching: nil) {
            state -> ([(KeepTalkingIrohMembership.Departure, KeepTalkingIrohAttachment?)], [LinkIO]) in
            let table = state.table
            let departures = state.membership.sweep(
                now: now,
                retention: Self.memberRetention,
                reachable: table.isCarrying
            ).map { ($0, state.attachments[$0.topic]?.sink) }
            let wanted = state
            let unproven = state.table.unproven(now: now, grace: Self.acceptGrace, wanted: wanted.isWanted)
            state.table.pruneBackoff(now: now)
            state.bluetooth.probeRetryAt = state.bluetooth.probeRetryAt.filter { $0.value > now }
            let orphans = state.dropUnneededLinks(among: departures.flatMap(\.0.unlink) + unproven)
            return (departures, orphans)
        }
        orphans.forEach { Self.tearDown($0, reason: "unneeded") }
        for (departure, sink) in departures {
            log("member \(departure.nodeID.uuidString.prefix(8)) unreached for \(Self.memberRetention): forgotten")
            sink?.memberLeft(departure.nodeID)
        }
    }

    /// Pings every network link, and stops routing through one that heard
    /// nothing for `silenceAfter`: the peer went away (out of range, airplane
    /// mode) and QUIC would take 30 s to say so. Its members move to
    /// Bluetooth, or wait in their queues, and the gate counts it as a
    /// failing network.
    private func keepLinksAlive(now: Instant) {
        let doorbells = state.withLockedValue { state -> [AsyncStream<Void>.Continuation] in
            state.table.pingsDue(now: now, every: Self.pingInterval).compactMap { id in
                state.outbound.enqueue(KeepTalkingIrohPeerFrame.ping, for: Self.linkQueue(id))
                return state.io[id]?.doorbells[.control]
            }
        }
        doorbells.forEach { $0.yield() }
        let gone = state.withLockedValue { $0.table.gone(now: now, after: Self.silenceAfter) }
        for id in gone {
            let changed = mutateLinks(touching: [id]) { $0.table.setSilent(id, true) }
            if changed { log("peer \(Self.hex(id).prefix(10)) silent for \(Self.silenceAfter)") }
        }
    }

    /// Dials members of rooms on the mesh, and members something demanded a
    /// link to, that have none yet; forgets expired demands. Rooms move
    /// between the mesh and the SFU as they grow, shrink, or the SFU comes
    /// and goes, so this runs every pass rather than only on learning.
    func keepMeshLinks(now: Instant) {
        let targets = state.withLockedValue { state -> [(Data, LinkKind)] in
            state.demand = state.demand.filter { $0.value > now }
            let mains = state.meshMembers.union(state.demand.keys)
            return mains.flatMap { main -> [(Data, LinkKind)] in
                var targets: [(Data, LinkKind)] = []
                if state.table.links[main] == nil { targets.append((main, .network)) }
                if let bluetooth = state.membership.bluetoothID(of: main), state.table.links[bluetooth] == nil {
                    targets.append((bluetooth, .bluetooth))
                }
                return targets
            }
        }
        for (id, kind) in targets { ensureLink(to: id, kind: kind) }
    }

    /// Holds the Bluetooth endpoint always, while the network gate is open,
    /// or for a discovery window.
    private func runBluetoothGate(now: Instant) {
        let (wanted, discovering, running, flipped, startGeneration) = state.withLockedValue {
            state -> (Bool, Bool, Bool, Bool?, UInt64?) in
            let failing = state.networkFailure != nil
            let flipped = state.bluetooth.gate.update(failing: failing, now: now)
            let gated = configuration.bluetooth == .always || state.bluetooth.gate.isOpen
            let discovering = !gated && state.bluetooth.discovery.isOpen(at: now)
            let wanted = gated || discovering
            state.bluetooth.discovering = discovering
            state.bluetooth.wanted = wanted
            let running = state.bluetooth.endpoint != nil || state.bluetooth.starting
            var startGeneration: UInt64?
            if wanted, !running, !state.isShutDown {
                state.bluetooth.starting = true
                state.bluetooth.generation &+= 1
                startGeneration = state.bluetooth.generation
            }
            return (wanted, discovering, running, flipped, startGeneration)
        }
        if let flipped { log(flipped ? "network gate open" : "network gate closed") }
        if let startGeneration {
            log(discovering ? "claiming bluetooth to look for nearby context nodes" : "claiming bluetooth")
            Task { await self.startBluetooth(generation: startGeneration) }
        } else if !wanted, running {
            log("releasing bluetooth")
            stopBluetooth()
        }
    }

    // MARK: - Bluetooth endpoint

    private func startBluetooth(generation: UInt64) async {
        let proceed = state.withLockedValue { state -> Bool in
            !state.isShutDown && state.bluetooth.endpoint == nil
                && state.bluetooth.starting
                && state.bluetooth.wanted
                && state.bluetooth.generation == generation
        }
        guard proceed else { return }
        do {
            let endpoint = try await KeepTalkingIrohBluetoothRadio.shared.claim(for: self)
            let targets = state.withLockedValue { state -> Set<Data>? in
                if state.bluetooth.generation == generation {
                    state.bluetooth.starting = false
                }
                // Shut down or stopped while claiming: hand the radio straight back.
                guard !state.isShutDown,
                    state.bluetooth.wanted,
                    state.bluetooth.generation == generation
                else { return nil }
                state.bluetooth.endpoint = endpoint
                state.bluetooth.failure = nil
                state.bluetooth.starts += 1
                return state.membership.bluetoothIDs
            }
            guard let targets else {
                KeepTalkingIrohBluetoothRadio.shared.release(from: self)
                return
            }
            log("bluetooth endpoint \(Self.hex(endpoint.id().toBytes()).prefix(10)) claimed")
            for target in targets { ensureLink(to: target, kind: .bluetooth) }
        } catch {
            let changed = state.withLockedValue { state -> Bool in
                if state.bluetooth.generation == generation {
                    state.bluetooth.starting = false
                }
                defer { state.bluetooth.failure = error.localizedDescription }
                return state.bluetooth.failure != error.localizedDescription
            }
            if changed { log("bluetooth unavailable: \(error.localizedDescription)") }
        }
    }

    /// Drops our Bluetooth links and lends the endpoint back; with no other
    /// holder the radio pauses.
    private func stopBluetooth() {
        let closing = mutateLinks(touching: nil) { state -> [LinkIO] in
            state.bluetooth.generation &+= 1
            state.bluetooth.starting = false
            state.bluetooth.endpoint = nil
            let ids = state.table.links.filter { $0.value.kind == .bluetooth }.map(\.key)
            return ids.compactMap { id in
                state.table.remove(id)
                state.outbound.remove(Self.linkQueue(id))
                return state.io.removeValue(forKey: id)
            }
        }
        closing.forEach { Self.tearDown($0, reason: "bluetooth off") }
        KeepTalkingIrohBluetoothRadio.shared.release(from: self)
        log("bluetooth endpoint released")
    }

    // MARK: - Offline discovery

    /// Finds nearby KeepTalking devices without the SFU. Adverts carry a
    /// 12-byte key prefix, which can't be dialled, so the full id is read
    /// from the device (`KeepTalkingIrohBluetoothIdentityReader`) — only for
    /// devices we're due to dial, whose prefix sorts below ours (the higher
    /// Bluetooth id dials). A dialled device is wanted until its hello shows
    /// we share no context. One read at a time.
    private func discoverNearby(at now: Instant) {
        guard
            let bluetooth = state.withLockedValue({ state -> (endpoint: Endpoint, myID: Data)? in
                guard let endpoint = state.bluetooth.endpoint, let myID = state.bluetooth.myID else { return nil }
                return (endpoint, myID)
            })
        else { return }
        let devices: [(deviceID: String, prefix: Data)] = (bluetooth.endpoint.bleStatus()?.peers ?? []).compactMap {
            peer in
            peer.prefix.flatMap(Self.bytes(fromHex:)).map { (peer.deviceId, $0) }
        }
        let myPrefix = bluetooth.myID.prefix(Self.bluetoothPrefixLength)
        let (probe, redial) = state.withLockedValue { state -> ((String, Data)?, [Data]) in
            // Devices that stopped advertising are no longer worth a dial.
            let present = Set(devices.map(\.prefix))
            for id in state.bluetooth.nearby.keys where !present.contains(id.prefix(Self.bluetoothPrefixLength)) {
                state.bluetooth.nearby[id] = nil
            }
            let redial = state.bluetooth.nearby.keys.filter {
                !state.bluetooth.strangers.contains($0) && state.table.links[$0] == nil
            }
            guard !state.bluetooth.probing else { return (nil, redial) }
            let known = Set(
                (Array(state.membership.bluetoothIDs) + Array(state.bluetooth.nearby.keys))
                    .map { Data($0.prefix(Self.bluetoothPrefixLength)) }
            )
            let probe = devices.first { device in
                device.prefix.lexicographicallyPrecedes(myPrefix) && !known.contains(device.prefix)
                    && (state.bluetooth.probeRetryAt[device.deviceID].map { $0 <= now } ?? true)
            }
            if probe != nil { state.bluetooth.probing = true }
            return (probe, redial)
        }
        for id in redial { ensureLink(to: id, kind: .bluetooth) }
        guard let probe else { return }
        let (deviceID, prefix) = probe
        Task { [self] in
            let id = await KeepTalkingIrohBluetoothRadio.shared.readIdentity(deviceID: deviceID)
            // The id must be the one the device advertises half of.
            let verified = id.flatMap { $0.prefix(Self.bluetoothPrefixLength) == prefix ? $0 : nil }
            let retryAt = clock.now + Self.identityRetryAfter
            state.withLockedValue { state in
                state.bluetooth.probing = false
                if let verified {
                    state.bluetooth.nearby[verified] = deviceID
                    state.bluetooth.probeRetryAt[deviceID] = nil
                } else {
                    state.bluetooth.probeRetryAt[deviceID] = retryAt
                }
            }
            if let verified {
                log("nearby \(Self.hex(verified).prefix(10)) identified over Bluetooth")
                ensureLink(to: verified, kind: .bluetooth)
            } else {
                log("nearby device \(deviceID.prefix(8)) did not serve an identity")
            }
        }
    }
}
#endif
