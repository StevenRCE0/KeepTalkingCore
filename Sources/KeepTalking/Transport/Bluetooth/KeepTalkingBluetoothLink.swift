#if canImport(IrohLib)
import Foundation
import NIOConcurrencyHelpers

/// One Bluetooth session with a nearby device, shared by every host in this
/// process that has a use for it.
///
/// A device has a single Bluetooth key, so the other side keeps one session
/// with us whatever it shares with each of our hosts. Every host writes its
/// own frames through the link, which hands each arriving frame to all
/// joined hosts; they drop what isn't for a topic of theirs. The link also
/// sends the hello, since a hello lists every context the sender is in and
/// one per host would read as the others' contexts being left.
///
/// The session closes when its last host leaves.
final class KeepTalkingBluetoothLink: @unchecked Sendable {
    typealias Host = KeepTalkingIrohTransportHost
    typealias Lane = KeepTalkingEnvelopeLane

    private static let lastID = NIOLockedValueBox<UInt64>(0)

    let remoteID: Data
    /// Tells this link from an earlier one to the same device.
    let id: UInt64
    private let session: KeepTalkingBluetoothSession
    private weak var radio: KeepTalkingBluetoothRadio?
    private let clock = SuspendingClock()
    private let state = NIOLockedValueBox(State())
    private let helloBells: AsyncStream<Void>
    private let helloBell: AsyncStream<Void>.Continuation

    private struct Member {
        weak var host: Host?
    }

    private struct State {
        var members: [ObjectIdentifier: Member] = [:]
        var isClosed = false
        var heardHello: Data?
        var tasks: [Task<Void, Never>] = []

        var hosts: [Host] { members.values.compactMap(\.host) }
    }

    init(session: KeepTalkingBluetoothSession, radio: KeepTalkingBluetoothRadio) {
        remoteID = session.remoteID
        id = Self.lastID.withLockedValue { last in
            last += 1
            return last
        }
        self.session = session
        self.radio = radio
        (helloBells, helloBell) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    var isOpen: Bool { !state.withLockedValue(\.isClosed) }

    var bytes: (sent: UInt64, received: UInt64) { session.bytes }

    /// The peer's latest hello, for a host that joined after it arrived.
    var heardHello: Data? { state.withLockedValue(\.heardHello) }

    func start() {
        session.start(
            onFrame: { [weak self] frame, _ in self?.heard(frame) },
            limit: { [weak self] in self?.frameLimit ?? KeepTalkingIrohPeerFrame.maxUnprovenLength }
        )
        let tasks = [
            Task { await self.helloPump() },
            Task {
                await self.session.closed()
                _ = self.ended()
            },
        ]
        let closed = state.withLockedValue { state -> Bool in
            state.tasks = tasks
            return state.isClosed
        }
        if closed { tasks.forEach { $0.cancel() } }
    }

    // MARK: - Hosts

    /// False once the link closed.
    func join(_ host: Host) -> Bool {
        state.withLockedValue { state in
            guard !state.isClosed else { return false }
            state.members[ObjectIdentifier(host)] = Member(host: host)
            return true
        }
    }

    /// Takes `host` off the link. The others' hello goes out again without
    /// its contexts; the last one out closes the session.
    func leave(_ host: Host, reason: String) {
        let last = state.withLockedValue { state -> Bool in
            state.members[ObjectIdentifier(host)] = nil
            return state.hosts.isEmpty
        }
        if last { close() } else { helloChanged() }
    }

    func closeIfUnused() {
        if state.withLockedValue({ $0.hosts.isEmpty }) { close() }
    }

    func close() {
        guard ended() else { return }
        session.close()
    }

    /// Returns once the link has closed, from either side.
    func closed() async {
        await session.closed()
    }

    /// Marks the link closed and stops its loops; false when it already was.
    private func ended() -> Bool {
        let tasks = state.withLockedValue { state -> [Task<Void, Never>]? in
            guard !state.isClosed else { return nil }
            state.isClosed = true
            state.members = [:]
            defer { state.tasks = [] }
            return state.tasks
        }
        guard let tasks else { return false }
        helloBell.finish()
        tasks.forEach { $0.cancel() }
        radio?.forget(self)
        return true
    }

    // MARK: - Frames

    /// Sends a host's frames on `lane`, each as `KeepTalkingIrohPeerFrame`
    /// encodes it; returns once they have gone out.
    func write(_ frames: [Data], lane: Lane) async throws {
        for frame in frames {
            try await session.send(Data(frame.dropFirst(4)), lane: lane)
        }
    }

    private var frameLimit: Int {
        let proven = state.withLockedValue(\.hosts).contains { $0.isMember(remoteID) }
        return proven ? KeepTalkingIrohPeerFrame.maxLength : KeepTalkingIrohPeerFrame.maxUnprovenLength
    }

    private func heard(_ body: Data) {
        guard body.count >= KeepTalkingIrohPeerFrame.headerLength else {
            close()
            return
        }
        if body.first == KeepTalkingIrohPeerFrame.Kind.hello.rawValue {
            state.withLockedValue { $0.heardHello = body }
        }
        for host in state.withLockedValue(\.hosts) {
            host.bluetoothFrame(body, from: remoteID)
        }
    }

    // MARK: - Hello

    /// A host's contexts changed, or one joined or left: the hello goes out
    /// again, at most once per `helloSpacing`.
    func helloChanged() {
        helloBell.yield()
    }

    private func helloPump() async {
        var sentAt: SuspendingClock.Instant?
        for await _ in helloBells {
            if let sentAt {
                let wait = Host.helloSpacing - (clock.now - sentAt)
                if wait > .zero { try? await Task.sleep(for: wait, clock: clock) }
            }
            let hosts = state.withLockedValue(\.hosts)
            guard !hosts.isEmpty, !Task.isCancelled else { continue }
            let frame = KeepTalkingIrohPeerFrame.Hello.frame(hosts.flatMap { $0.bluetoothHelloBlobs() })
            do {
                try await write([frame], lane: .control)
                sentAt = clock.now
            } catch {
                return
            }
        }
    }
}
#endif
