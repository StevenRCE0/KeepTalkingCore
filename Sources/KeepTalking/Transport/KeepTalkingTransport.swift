import Foundation

// MARK: - The process-wide transport

/// The transport one process shares across all its contexts.
///
/// There is one per process and the host app owns it. A `KeepTalkingClient`
/// never builds, starts, stops or restarts a transport: it **attaches** its
/// context when it connects and **detaches** when it disconnects. Everything
/// below the attachment is shared by every attached context and outlives any
/// one client:
///
/// - the endpoints and the SFU session;
/// - peer links, Bluetooth, and per-member queues;
/// - recovery from network changes and lost connections.
///
/// So a model or settings change that rebuilds a client never drops a
/// connection, and a hundred contexts cost one SFU session and one link per
/// peer.
public struct KeepTalkingTransport: Sendable {
    let multiplexer: any KeepTalkingTransportMultiplexer

    /// For platforms and previews with no network. Connecting throws.
    public static let unavailable = KeepTalkingTransport(multiplexer: UnavailableMultiplexer())

    private final class UnavailableMultiplexer: KeepTalkingTransportMultiplexer {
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
            throw KeepTalkingTransportError.unavailable
        }
    }
}

#if canImport(IrohLib)
extension KeepTalkingTransport {
    /// The iroh host as the process's transport. Every client handed this
    /// attaches its context to `host`.
    public static func iroh(_ host: KeepTalkingIrohTransportHost) -> KeepTalkingTransport {
        KeepTalkingTransport(multiplexer: host)
    }
}
#endif

// MARK: - Status

/// How a context's room is doing on the shared transport.
public struct KeepTalkingTransportStatus: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        /// Attached, and nothing usable yet.
        case connecting
        /// Every member is reachable, or the SFU carries the room.
        case ready
        /// Some members are reachable. Frames for the rest wait in their
        /// queues until a link comes up.
        case degraded
        /// Nothing reachable: no SFU and no link. Also the reading of a client
        /// that isn't connected.
        case offline
    }

    /// The path the room's traffic takes, for display only.
    public enum Path: String, Sendable, Equatable {
        /// Fanned out by the SFU.
        case sfu
        /// Peer links, at least one on a direct IP path.
        case direct
        /// Peer links through the relay only.
        case relay
        /// Peer links over Bluetooth only.
        case bluetooth
    }

    public let state: State
    public let path: Path?

    public init(state: State, path: Path?) {
        self.state = state
        self.path = path
    }

    public static let offline = KeepTalkingTransportStatus(state: .offline, path: nil)

    public var canSend: Bool {
        state == .ready || state == .degraded
    }
}

/// One sample of a context's traffic on the shared transport.
public struct KeepTalkingRuntimeStats: Sendable, Equatable {
    public var envelopesSent: Int
    public var envelopesReceived: Int
    public var datagramsSent: Int
    public var datagramsReceived: Int
    public var members: Int
    public var reachableMembers: Int
    public var queuedBytes: Int
    public var status: KeepTalkingTransportStatus

    public init(
        envelopesSent: Int = 0,
        envelopesReceived: Int = 0,
        datagramsSent: Int = 0,
        datagramsReceived: Int = 0,
        members: Int = 0,
        reachableMembers: Int = 0,
        queuedBytes: Int = 0,
        status: KeepTalkingTransportStatus = .offline
    ) {
        self.envelopesSent = envelopesSent
        self.envelopesReceived = envelopesReceived
        self.datagramsSent = datagramsSent
        self.datagramsReceived = datagramsReceived
        self.members = members
        self.reachableMembers = reachableMembers
        self.queuedBytes = queuedBytes
        self.status = status
    }

    public static let zero = KeepTalkingRuntimeStats()
}

enum KeepTalkingTransportError: LocalizedError, Equatable {
    /// The process has no transport (`KeepTalkingTransport.unavailable`).
    case unavailable
    /// The client isn't connected, so its context has no attachment.
    case notAttached
    /// Nothing can take the frame now. The outbox keeps it and retries.
    case noRoute
    /// Over what one frame carries. The outbox drops the row: retrying can't
    /// help.
    case envelopeTooLarge(kind: KeepTalkingEnvelopeKind, bytes: Int, limit: Int)

    var errorDescription: String? {
        switch self {
            case .unavailable:
                return "This process has no transport."
            case .notAttached:
                return "The client isn't connected."
            case .noRoute:
                return "No member of the context is reachable right now."
            case .envelopeTooLarge(let kind, let bytes, let limit):
                return "A \(kind.rawValue) envelope of \(bytes) bytes is over the \(limit)-byte limit."
        }
    }
}

// MARK: - The seam

/// What a process-wide transport offers clients: rooms to attach to, one per
/// context.
protocol KeepTalkingTransportMultiplexer: AnyObject, Sendable {
    /// Follows `rooms` together and returns their attachments in order,
    /// starting the transport if these are its first. `events` gets each
    /// room's events from the moment its attachment exists until it's
    /// detached.
    ///
    /// One attachment per context per process: attaching a context that's
    /// already attached takes it over, and the earlier attachment goes quiet
    /// (its `detach()` then does nothing).
    func attach(
        _ rooms: [KeepTalkingTransportRoom],
        events: @escaping @Sendable (_ contextID: UUID, KeepTalkingTransportEvent) -> Void
    ) async throws -> [any KeepTalkingTransportAttachment]

    func attachPair(
        _ room: KeepTalkingTransportPairRoom,
        events: @escaping KeepTalkingTransportPairEventHandler
    ) async throws -> any KeepTalkingTransportPairAttachment

    func observeNetworkChanges(_ id: UUID, _ observer: (@Sendable () async -> Void)?)
}

extension KeepTalkingTransportMultiplexer {
    func observeNetworkChanges(_ id: UUID, _ observer: (@Sendable () async -> Void)?) {}
}

/// A context as the transport sees it.
struct KeepTalkingTransportRoom: Sendable {
    let contextID: UUID
    let nodeID: UUID
    let secret: Data
}

/// Who is online in a room: listed by the SFU now, or reached by a link.
struct KeepTalkingRoomPresence: Sendable, Equatable {
    var online: Set<UUID> = []
    var revision: UInt64 = 0
}

typealias KeepTalkingTransportEventHandler = @Sendable (KeepTalkingTransportEvent) -> Void

/// Everything a room's attachment reports to its client.
enum KeepTalkingTransportEvent: Sendable {
    /// A member's envelope. `from` is the node whose link carried it, when the
    /// route names one; the SFU doesn't.
    case envelope(any KeepTalkingEnvelope, from: UUID?)
    /// A lossy realtime datagram (voice audio), as its sender sealed it.
    case datagram(Data)
    /// Who is online changed. Ignore one older than the last you saw.
    case presenceChanged(KeepTalkingRoomPresence)
    /// The member stayed online but its traffic took another route. Whatever
    /// went into the old one may be lost, so sync with it.
    case peerRerouted(UUID)
    /// The room can take sends it couldn't before, or has a new route. Sent
    /// once per change, not per queued frame.
    case readyToSend
    case statusChanged(KeepTalkingTransportStatus)
    case log(String)
}

/// One context's place on the process-wide transport, from attach to detach.
protocol KeepTalkingTransportAttachment: AnyObject, Sendable {
    /// Leaves the room. Idempotent; no events follow.
    func detach()
    /// Sends to the room, or to `envelope.targetPeerNodeID` alone. Throws
    /// ``KeepTalkingTransportError`` when it can't take the frame.
    func send(_ envelope: any KeepTalkingEnvelope) throws
    /// Lossy realtime bytes to every member a datagram reaches now. Never
    /// queued.
    func sendDatagram(_ datagram: Data) throws
    /// Whether this device is in the room's call and wants its voice.
    func setListening(_ on: Bool)
    func presence() -> KeepTalkingRoomPresence
    func status() -> KeepTalkingTransportStatus
    func stats() -> KeepTalkingRuntimeStats
}

// MARK: - Pair rooms

struct KeepTalkingTransportPairRoom: Sendable {
    let localNodeID: UUID
    let remoteNodeID: UUID
    let localPublicKey: Data
    let remotePublicKey: Data

    var contextID: UUID {
        let topic = KeepTalkingDirectCrypto.pairTopic(
            localNodeID: localNodeID,
            localPublicKey: localPublicKey,
            remoteNodeID: remoteNodeID,
            remotePublicKey: remotePublicKey
        )

        return UUID(rfc4122Bytes: Data(topic.prefix(16)))
    }

    var secret: Data {
        KeepTalkingDirectCrypto.pairRoomKey(
            localNodeID: localNodeID,
            localPublicKey: localPublicKey,
            remoteNodeID: remoteNodeID,
            remotePublicKey: remotePublicKey
        ).withUnsafeBytes { Data($0) }
    }
}

typealias KeepTalkingTransportPairEventHandler = @Sendable (KeepTalkingTransportPairEvent) -> Void

enum KeepTalkingTransportPairEvent: Sendable {
    case frame(Data)
    case readyToSend
    case statusChanged(KeepTalkingTransportStatus)
    case log(String)
}

protocol KeepTalkingTransportPairAttachment: AnyObject, Sendable {
    func detach()
    func send(_ frame: Data, lane: KeepTalkingEnvelopeDelivery.Lane) throws
    func status() -> KeepTalkingTransportStatus
}
