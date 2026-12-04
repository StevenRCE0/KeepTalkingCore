import Foundation

/// A reading of a `KeepTalkingIrohTransportHost`: endpoint, SFU session,
/// attached contexts, peer links and recent events. Values are plain data so
/// a lab can poll and diff them.
@_spi(TransportLab)
public struct KeepTalkingIrohInstruments: Sendable {
    public struct SFU: Sendable {
        public var status: String
        public var sfuID: String?
        public var attempts: Int
        public var connectLatencyMs: Double?
        public var connectedSince: Date?
        public var selectedPath: String?
        public var rttMs: UInt64?
        public var queuedBytes: Int
        public var skippedFrames: Int
    }

    public struct Member: Sendable, Hashable {
        public var nodeID: UUID
        public var endpointID: String
        public var bluetoothEndpointID: String?
        public var isListedBySFU: Bool
        public var queuedBytes: Int
    }

    public struct Context: Sendable, Identifiable {
        public var id: UUID
        public var topic: String
        public var nodeID: UUID
        public var joined: Bool
        public var members: [Member]
        public var meshPublished: Int
        public var sfuPublished: Int
        public var meshReceived: Int
        public var sfuReceived: Int
        public var sfuDatagramsSent: Int
        public var sfuDatagramsReceived: Int

        public var shortTopic: String { String(topic.prefix(10)) }
    }

    public struct Path: Sendable, Hashable {
        public var remoteAddress: String
        public var kind: String
        public var isRelay: Bool
        public var isSelected: Bool
        public var rttMs: UInt64
    }

    public struct Peer: Sendable, Identifiable {
        public var id: String
        public var link: String
        public var nodeIDs: [UUID]
        public var side: String
        public var status: String
        public var connectLatencyMs: Double?
        public var timeToDirectMs: Double?
        public var isDirect: Bool
        public var isBluetooth: Bool
        public var selectedPath: String?
        public var rttMs: UInt64?
        public var paths: [Path]
        public var framesSent: Int
        public var framesReceived: Int
        public var bytesSent: Int
        public var bytesReceived: Int
        public var datagramsSent: Int
        public var datagramsReceived: Int
        public var lostPackets: Int64?

        public var shortID: String { String(id.prefix(10)) }
    }

    /// The network as the host sees it, and the gate it drives.
    public struct Network: Sendable {
        public var path: String?
        public var changes: Int
        public var failure: String?
        public var gateOpen: Bool
    }

    /// The Bluetooth endpoint, when the host was configured with one.
    public struct Bluetooth: Sendable {
        public var mode: String
        public var state: String
        public var endpointID: String?
        public var starts: Int
        public var powered: Bool
        public var radioPaused: Bool
        public var txBytes: UInt64
        public var rxBytes: UInt64
        public var retransmits: UInt64
        public var devices: [BluetoothDevice]
        public var nearby: [String]
        public var strangers: Int
    }

    public struct BluetoothDevice: Sendable, Identifiable {
        public var id: String
        public var phase: String
        public var connectPath: String?
        public var endpointID: String?
        public var prefix: String?
        public var failures: Int
    }

    public struct Event: Sendable, Identifiable {
        public let id: Int
        public let at: Date
        public let text: String
    }

    public var endpointID: String?
    public var boundSockets: [String]
    public var policy: String
    public var sfu: SFU
    public var contexts: [Context]
    public var peers: [Peer]
    public var network: Network
    public var bluetooth: Bluetooth?
    public var droppedFrames: Int
    public var events: [Event]
}
