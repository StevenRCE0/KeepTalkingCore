#if canImport(IrohLib)
import Crypto
import Foundation
import NIOConcurrencyHelpers

/// The process's Bluetooth side, shared by every transport host that wants
/// Bluetooth.
///
/// A device shows the others one Bluetooth key, fixed for the process, so a
/// nearby device keeps a single session with it however many hosts it shares
/// contexts with. The radio owns those sessions (`KeepTalkingBluetoothLink`):
/// it opens and accepts their pipes on the medium, runs the handshake, and
/// each host that `claim`ed the radio joins the links it has a use for. With
/// no holder the medium is stopped — no scanning, no advertising — and the
/// next claim starts it again.
final class KeepTalkingBluetoothRadio: @unchecked Sendable {
    typealias Host = KeepTalkingIrohTransportHost
    typealias Link = KeepTalkingBluetoothLink
    typealias Session = KeepTalkingBluetoothSession

    static let shared = KeepTalkingBluetoothRadio(medium: platformMedium())

    private static func platformMedium() -> any KeepTalkingBluetoothMedium {
        #if canImport(CoreBluetooth) && (os(iOS) || os(macOS))
        KeepTalkingCoreBluetoothMedium()
        #else
        KeepTalkingNoBluetoothMedium()
        #endif
    }

    static let prefixLength = 12
    static let handshakeTimeout: Duration = .seconds(10)

    let endpointID: Data
    private let identity = Curve25519.Signing.PrivateKey()
    private let medium: any KeepTalkingBluetoothMedium
    private let state = NIOLockedValueBox(State())

    struct Device: Sendable {
        let id: String
        let prefix: Data
        var endpointID: Data?
        var isLinked = false
    }

    struct Status: Sendable {
        var isPoweredOn: Bool
        var isActive: Bool
        var bytesSent: UInt64
        var bytesReceived: UInt64
        var devices: [Device]
    }

    private struct Holder {
        weak var host: Host?
    }

    private enum Reach {
        case open(Link)
        case dialling(Task<Link, Error>)
    }

    private struct State {
        var holders: [ObjectIdentifier: Holder] = [:]
        var links: [Data: Link] = [:]
        var dials: [Data: Task<Link, Error>] = [:]
        var dialWaiters: [Data: Set<ObjectIdentifier>] = [:]
        var deviceOf: [Data: String] = [:]
        var probes: [String: Task<Data?, Never>] = [:]
        var isActive = false
        var radioSwitch: Task<(any Error)?, Never>?

        var hosts: [Host] { holders.values.compactMap(\.host) }

        func holds(_ host: Host) -> Bool { holders[ObjectIdentifier(host)]?.host != nil }
    }

    init(medium: any KeepTalkingBluetoothMedium) {
        endpointID = identity.publicKey.rawRepresentation
        self.medium = medium
    }

    // MARK: - Holding

    /// Adds `host` to the radio's holders and starts the medium if it was
    /// stopped. The host then joins the links it wants (`openLinks`,
    /// `link(to:for:within:)`) and is offered every new one.
    func claim(for host: Host) async throws {
        state.withLockedValue { $0.holders[ObjectIdentifier(host)] = Holder(host: host) }
        // A medium that didn't start (adapter not on yet) fails the claim, so
        // the host says so and claims again.
        if let failure = await switchRadio(active: true).value {
            state.withLockedValue { $0.holders[ObjectIdentifier(host)] = nil }
            _ = switchRadio(active: false)
            throw failure
        }
        guard state.withLockedValue({ $0.holds(host) }) else {
            _ = switchRadio(active: false)
            throw CancellationError()
        }
    }

    /// Takes `host` out of the holders and off every link; with no holder
    /// left the medium stops.
    func release(from host: Host) {
        let links = state.withLockedValue { state -> [Link] in
            guard state.holders.removeValue(forKey: ObjectIdentifier(host)) != nil else { return [] }
            return Array(state.links.values)
        }
        links.forEach { $0.leave(host, reason: "bluetooth off") }
        _ = switchRadio(active: false)
    }

    /// Queues a stop or start behind the previous one, so a release then
    /// claim can't end with the medium stopped while held or running without
    /// a holder.
    private func switchRadio(active: Bool) -> Task<(any Error)?, Never> {
        state.withLockedValue { state in
            let previous = state.radioSwitch
            let task = Task { () -> (any Error)? in
                _ = await previous?.value
                let shouldRun = self.state.withLockedValue { state -> Bool in
                    state.holders = state.holders.filter { $0.value.host != nil }
                    return active == !state.holders.isEmpty && state.isActive != active
                }
                guard shouldRun else { return nil }
                do {
                    if active {
                        try await self.medium.start(
                            advertising: Data(self.endpointID.prefix(Self.prefixLength))
                        ) { [weak self] pipe in
                            guard let self else { return pipe.close() }
                            Task { await self.accept(pipe) }
                        }
                    } else {
                        await self.medium.stop()
                    }
                    self.state.withLockedValue { $0.isActive = active }
                    return nil
                } catch {
                    return error
                }
            }
            state.radioSwitch = task
            return task
        }
    }

    // MARK: - Nearby devices

    func nearby() -> [(deviceID: String, prefix: Data)] {
        medium.nearby()
    }

    var status: Status {
        let (isActive, links, deviceOf) = state.withLockedValue { ($0.isActive, $0.links, $0.deviceOf) }
        let endpointOf = Dictionary(deviceOf.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        let bytes = links.values.map(\.bytes)
        return Status(
            isPoweredOn: medium.isPoweredOn,
            isActive: isActive,
            bytesSent: bytes.reduce(0) { $0 + $1.sent },
            bytesReceived: bytes.reduce(0) { $0 + $1.received },
            devices: medium.nearby().map { device in
                let endpointID = endpointOf[device.deviceID]
                return Device(
                    id: device.deviceID, prefix: device.prefix, endpointID: endpointID,
                    isLinked: endpointID.flatMap { links[$0] }?.isOpen == true)
            }
        )
    }

    /// The Bluetooth key of a nearby device, proven by a handshake with it;
    /// the session that proved it stays up as its link. Hosts asking about
    /// one device at once share one attempt.
    func readIdentity(deviceID: String) async -> Data? {
        let probe = state.withLockedValue { state -> Task<Data?, Never> in
            if let probe = state.probes[deviceID] { return probe }
            let linked = state.deviceOf.first { $0.value == deviceID && state.links[$0.key]?.isOpen == true }?.key
            let probe = Task { () -> Data? in
                defer { self.state.withLockedValue { $0.probes[deviceID] = nil } }
                if let linked { return linked }
                return try? await self.connect(deviceID: deviceID, expecting: nil, offeringToAll: true).remoteID
            }
            state.probes[deviceID] = probe
            return probe
        }
        return await probe.value
    }

    // MARK: - Links

    /// Sessions that are up now, for a host that just claimed the radio.
    func openLinks() -> [Link] {
        state.withLockedValue { $0.links.values.filter(\.isOpen) }
    }

    func openLink(to remoteID: Data) -> Link? {
        state.withLockedValue { state in state.links[remoteID].flatMap { $0.isOpen ? $0 : nil } }
    }

    /// The link to `remoteID`: the one that's up, else a dial shared with
    /// every host asking for it.
    func link(to remoteID: Data, for host: Host, within timeout: Duration) async throws -> Link {
        let reach = state.withLockedValue { state -> Reach in
            if let link = state.links[remoteID], link.isOpen { return .open(link) }
            state.dialWaiters[remoteID, default: []].insert(ObjectIdentifier(host))
            if let dial = state.dials[remoteID] { return .dialling(dial) }
            let dial = Task { try await self.dial(remoteID, within: timeout) }
            state.dials[remoteID] = dial
            return .dialling(dial)
        }
        switch reach {
            case .open(let link): return link
            case .dialling(let dial): return try await dial.value
        }
    }

    private func dial(_ remoteID: Data, within timeout: Duration) async throws -> Link {
        do {
            let known = state.withLockedValue { $0.deviceOf[remoteID] }
            let prefix = remoteID.prefix(Self.prefixLength)
            guard let deviceID = known ?? medium.nearby().first(where: { $0.prefix == prefix })?.deviceID else {
                throw KeepTalkingBluetoothError.deviceGone
            }
            // A pipe can't be cancelled once asked for, so a session that
            // arrives too late is closed.
            return try await withDetachedTimeout(
                timeout,
                cancelOperationOnSettle: false,
                onTimeout: { KeepTalkingBluetoothError.timedOut(timeout) },
                onLateSuccess: { $0.closeIfUnused() }
            ) {
                try await self.connect(deviceID: deviceID, expecting: remoteID, offeringToAll: false)
            }
        } catch {
            state.withLockedValue { state in
                state.dials[remoteID] = nil
                state.dialWaiters[remoteID] = nil
            }
            throw error
        }
    }

    private func connect(deviceID: String, expecting: Data?, offeringToAll: Bool) async throws -> Link {
        let pipe = try await medium.open(deviceID: deviceID)
        let session = try await handshake(over: pipe, role: .dialler, expecting: expecting)
        state.withLockedValue { $0.deviceOf[session.remoteID] = deviceID }
        return adopt(session, dialled: !offeringToAll)
    }

    private func accept(_ pipe: any KeepTalkingBluetoothPipe) async {
        guard !state.withLockedValue({ $0.hosts.isEmpty }) else { return pipe.close() }
        guard let session = try? await handshake(over: pipe, role: .acceptor, expecting: nil) else { return }
        _ = adopt(session, dialled: false)
    }

    private func handshake(
        over pipe: any KeepTalkingBluetoothPipe, role: Session.Role, expecting: Data?
    ) async throws -> Session {
        let identity = identity
        let timeout = Self.handshakeTimeout
        return try await withDetachedTimeout(
            timeout,
            cancelOperationOnSettle: false,
            onTimeout: {
                pipe.close()
                return KeepTalkingBluetoothError.timedOut(timeout)
            },
            onLateSuccess: { $0.close() }
        ) {
            try await Session.establish(over: pipe, role: role, identity: identity, expecting: expecting)
        }
    }

    /// Makes `session` the link to its device and offers it to every holder
    /// but those waiting on the dial that made it, which take it from the
    /// dial. A link nobody joined is closed.
    private func adopt(_ session: Session, dialled: Bool) -> Link {
        let remoteID = session.remoteID
        let link = Link(session: session, radio: self)
        let (superseded, offered) = state.withLockedValue { state -> (Link?, [Host]) in
            let superseded = state.links.updateValue(link, forKey: remoteID)
            var waiting: Set<ObjectIdentifier> = []
            if dialled {
                state.dials[remoteID] = nil
                waiting = state.dialWaiters.removeValue(forKey: remoteID) ?? []
            }
            return (superseded, state.holders.filter { !waiting.contains($0.key) }.compactMap(\.value.host))
        }
        superseded?.close()
        link.start()
        offered.forEach { $0.acceptBluetooth(link) }
        if !dialled { link.closeIfUnused() }
        return link
    }

    func forget(_ link: Link) {
        state.withLockedValue { state in
            if state.links[link.remoteID] === link { state.links[link.remoteID] = nil }
        }
    }
}
#endif
