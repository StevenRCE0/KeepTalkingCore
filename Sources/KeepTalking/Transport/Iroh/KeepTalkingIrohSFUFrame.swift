import Foundation

/// Wire format of the SFU protocol spoken with the Rust `kt-sfu`
/// (ALPN `keeptalking/sfu/3`; `KeepTalkingSFU`, `src/proto.rs`). Frames are
/// `[u32 BE length = 1 + body][u8 tag][body]`.
///
/// - **Session stream** — the one bidirectional stream the client opens
///   first: FOLLOW / UNFOLLOW / LISTEN up; ROSTER / ONLINE / OFFLINE / ERROR
///   down. Each carries many rooms.
/// - **Lane streams** — unidirectional, each starting with its lane byte
///   (`KeepTalkingEnvelopeDelivery.Lane`): PUBLISH / PUBLISH_TO up, DELIVER
///   down, on the same lane. Control and interactive are long-lived; a bulk
///   stream carries one frame, then ends.
///
/// Rooms are keyed by a 32-byte topic derived from the context secret
/// (`KeepTalkingIrohTopic`), so the SFU never sees a context id. Member ids
/// are 32-byte ed25519 endpoint ids. Presence blobs and published payloads
/// are opaque to the SFU.
///
/// A frame whose length prefix is in range but whose tag or body doesn't
/// parse is skipped; only a bad length prefix ends the session.
enum KeepTalkingIrohSFUFrame {
    /// Raised with `SFU_VERSION` in `kt-sfu`; a relay on a higher one means
    /// this build is out of date.
    static let version = 3
    static let alpn = Data("keeptalking/sfu/\(version)".utf8)
    static let maxPublishLength = 1 << 20
    static let maxFrameLength = maxPublishLength + 64 * 1024
    static let maxAnnounceLength = 1024
    static let topicLength = 32
    static let endpointIDLength = 32
    static let noTopic = Data(count: topicLength)

    enum Tag {
        static let follow: UInt8 = 0x21
        static let unfollow: UInt8 = 0x22
        static let listen: UInt8 = 0x23
        static let publish: UInt8 = 0x24
        static let publishTo: UInt8 = 0x25
        static let roster: UInt8 = 0x31
        static let online: UInt8 = 0x32
        static let offline: UInt8 = 0x33
        static let deliver: UInt8 = 0x35
        static let error: UInt8 = 0x3F
    }

    static let rosterMore: UInt8 = 0x01

    /// A room with someone's sealed presence in it.
    struct Presence: Equatable, Sendable {
        let topic: Data
        let blob: Data
    }

    struct Member: Equatable, Sendable {
        let endpointID: Data
        let blob: Data
    }

    struct Roster: Equatable, Sendable {
        let topic: Data
        let members: [Member]
    }

    enum Client: Equatable, Sendable {
        /// Adds rooms, or replaces our presence in ones already followed.
        case follow([Presence])
        case unfollow([Data])
        /// Whether to send us the room's voice. Off for a newly followed room.
        case listen(topic: Data, on: Bool)
        /// Reliable fan-out: the SFU sends it to every other follower.
        case publish(topic: Data, payload: Data)
        /// To one follower of the topic only.
        case publishTo(topic: Data, recipient: Data, payload: Data)
    }

    enum Server: Equatable, Sendable {
        /// Everyone in rooms we just followed. With `more`, the last room goes
        /// on as the first room of the next roster.
        case roster([Roster], more: Bool)
        /// A device appeared in these rooms, or changed its presence there.
        case online(endpointID: Data, rooms: [Presence])
        case offline(endpointID: Data, topics: [Data])
        /// A payload another follower published; the SFU doesn't name the
        /// sender (the sealed payload does).
        case deliver(topic: Data, payload: Data)
        /// `topic` is `noTopic` when the error isn't about one room.
        case error(topic: Data, reason: String)
    }

    enum DecodeError: Error, Equatable {
        case truncated
        case badLength(Int)
        case unknownTag(UInt8)
    }

    // MARK: - Encode

    static func encode(_ frame: Client) -> Data {
        var body = Data()
        let tag: UInt8
        switch frame {
            case .follow(let rooms):
                rooms.forEach { append($0, to: &body) }
                tag = Tag.follow
            case .unfollow(let topics):
                topics.forEach { body.append($0) }
                tag = Tag.unfollow
            case .listen(let topic, let on):
                body.append(topic)
                body.append(on ? 1 : 0)
                tag = Tag.listen
            case .publish(let topic, let payload):
                body.append(topic)
                body.append(payload)
                tag = Tag.publish
            case .publishTo(let topic, let recipient, let payload):
                body.append(topic)
                body.append(recipient)
                body.append(payload)
                tag = Tag.publishTo
        }
        return framed(tag: tag, body: body)
    }

    private static func append(_ presence: Presence, to body: inout Data) {
        body.append(presence.topic)
        body.appendBigEndian(UInt32(presence.blob.count))
        body.append(presence.blob)
    }

    /// Server-side encoding, used by tests to feed the client decoder.
    static func encode(_ frame: Server) -> Data {
        var body = Data()
        let tag: UInt8
        switch frame {
            case .roster(let rooms, let more):
                body.append(more ? rosterMore : 0)
                for room in rooms {
                    body.append(room.topic)
                    body.appendBigEndian(UInt16(room.members.count))
                    for member in room.members {
                        body.append(member.endpointID)
                        body.appendBigEndian(UInt32(member.blob.count))
                        body.append(member.blob)
                    }
                }
                tag = Tag.roster
            case .online(let endpointID, let rooms):
                body.append(endpointID)
                rooms.forEach { append($0, to: &body) }
                tag = Tag.online
            case .offline(let endpointID, let topics):
                body.append(endpointID)
                topics.forEach { body.append($0) }
                tag = Tag.offline
            case .deliver(let topic, let payload):
                body.append(topic)
                body.append(payload)
                tag = Tag.deliver
            case .error(let topic, let reason):
                body.append(topic)
                body.append(Data(reason.utf8))
                tag = Tag.error
        }
        return framed(tag: tag, body: body)
    }

    static func framed(tag: UInt8, body: Data) -> Data {
        var out = Data(capacity: 5 + body.count)
        out.appendBigEndian(UInt32(1 + body.count))
        out.append(tag)
        out.append(body)
        return out
    }

    /// An SFU datagram: `topic ‖ payload`, forwarded as-is to the room.
    static func datagram(topic: Data, payload: Data) -> Data {
        var out = Data(capacity: topic.count + payload.count)
        out.append(topic)
        out.append(payload)
        return out
    }

    static func splitDatagram(_ datagram: Data) -> (topic: Data, payload: Data)? {
        guard datagram.count >= topicLength else { return nil }
        return (Data(datagram.prefix(topicLength)), Data(datagram.dropFirst(topicLength)))
    }

    // MARK: - Decode

    /// Validates the 4-byte length prefix and returns how many bytes follow.
    static func frameLength(fromPrefix prefix: Data) throws -> Int {
        guard prefix.count == 4 else { throw DecodeError.truncated }
        let length = Int(prefix.readBigEndianUInt32(at: prefix.startIndex))
        guard (1...maxFrameLength).contains(length) else {
            throw DecodeError.badLength(length)
        }
        return length
    }

    /// Decodes `[tag][body]` (the bytes after the length prefix).
    static func decodeServer(_ frame: Data) throws -> Server {
        var reader = ByteReader(frame)
        let tag = try reader.byte()
        switch tag {
            case Tag.roster:
                let flags = try reader.byte()
                var rooms: [Roster] = []
                while reader.remaining > 0 {
                    let topic = try reader.bytes(topicLength)
                    let count = Int(try reader.uint16())
                    var members: [Member] = []
                    members.reserveCapacity(min(count, 1024))
                    for _ in 0..<count {
                        let id = try reader.bytes(endpointIDLength)
                        let length = Int(try reader.uint32())
                        members.append(Member(endpointID: id, blob: try reader.bytes(length)))
                    }
                    rooms.append(Roster(topic: topic, members: members))
                }
                return .roster(rooms, more: flags & rosterMore != 0)
            case Tag.online:
                let endpointID = try reader.bytes(endpointIDLength)
                var rooms: [Presence] = []
                while reader.remaining > 0 {
                    let topic = try reader.bytes(topicLength)
                    let length = Int(try reader.uint32())
                    rooms.append(Presence(topic: topic, blob: try reader.bytes(length)))
                }
                return .online(endpointID: endpointID, rooms: rooms)
            case Tag.offline:
                let endpointID = try reader.bytes(endpointIDLength)
                var topics: [Data] = []
                while reader.remaining > 0 { topics.append(try reader.bytes(topicLength)) }
                return .offline(endpointID: endpointID, topics: topics)
            case Tag.deliver:
                return .deliver(topic: try reader.bytes(topicLength), payload: reader.rest())
            case Tag.error:
                return .error(
                    topic: try reader.bytes(topicLength),
                    reason: String(decoding: reader.rest(), as: UTF8.self)
                )
            default:
                throw DecodeError.unknownTag(tag)
        }
    }
}

/// Reads big-endian fields off `Data` without trusting its indices to
/// start at zero.
struct ByteReader {
    private let data: Data
    private var offset: Data.Index

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    var remaining: Int { data.endIndex - offset }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, data.endIndex - offset >= count else {
            throw KeepTalkingIrohSFUFrame.DecodeError.truncated
        }
        defer { offset += count }
        return Data(data[offset..<offset + count])
    }

    mutating func byte() throws -> UInt8 { try bytes(1)[0] }

    mutating func uint16() throws -> UInt16 {
        let raw = try bytes(2)
        return UInt16(raw[raw.startIndex]) << 8 | UInt16(raw[raw.startIndex + 1])
    }

    mutating func uint32() throws -> UInt32 {
        let raw = try bytes(4)
        return raw.readBigEndianUInt32(at: raw.startIndex)
    }

    mutating func rest() -> Data {
        defer { offset = data.endIndex }
        return Data(data[offset..<data.endIndex])
    }
}

extension UUID {
    var rfc4122Bytes: Data {
        withUnsafeBytes(of: uuid) { Data($0) }
    }

    init(rfc4122Bytes bytes: Data) {
        precondition(bytes.count == 16)
        var raw: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &raw) { $0.copyBytes(from: bytes) }
        self.init(uuid: raw)
    }
}

extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xFF))
    }

    mutating func appendBigEndian(_ value: UInt32) {
        append(contentsOf: [
            UInt8(value >> 24), UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
        ])
    }

    mutating func appendBigEndian(_ value: UInt64) {
        appendBigEndian(UInt32(value >> 32))
        appendBigEndian(UInt32(value & 0xFFFF_FFFF))
    }

    func readBigEndianUInt64(at index: Index) -> UInt64 {
        UInt64(readBigEndianUInt32(at: index)) << 32 | UInt64(readBigEndianUInt32(at: index + 4))
    }

    func readBigEndianUInt32(at index: Index) -> UInt32 {
        UInt32(self[index]) << 24 | UInt32(self[index + 1]) << 16
            | UInt32(self[index + 2]) << 8 | UInt32(self[index + 3])
    }
}
