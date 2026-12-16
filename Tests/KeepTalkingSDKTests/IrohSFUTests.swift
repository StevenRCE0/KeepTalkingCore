import Foundation
import Testing

@_spi(TransportLab) @testable import KeepTalkingSDK

/// The SFU wire format must match the Rust `kt-sfu` (`src/proto.rs`) byte for
/// byte; topics and sealed payloads must only work for their own context.
struct IrohSFUFrameTests {
    private let context = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!
    private let topic = Data(repeating: 0xAB, count: 32)
    private let memberID = Data((0..<32).map(UInt8.init))

    @Test("Context ids encode in RFC 4122 byte order")
    func uuidByteOrder() {
        #expect(
            context.rfc4122Bytes
                == Data([
                    0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
                    0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF,
                ])
        )
        #expect(UUID(rfc4122Bytes: context.rfc4122Bytes) == context)
    }

    @Test("FOLLOW is [len][0x21] then topic, length and blob per room, as in kt-sfu")
    func followLayout() {
        let other = Data(repeating: 0xCD, count: 32)
        let frame = KeepTalkingIrohSFUFrame.encode(
            .follow([.init(topic: topic, blob: Data("ab".utf8)), .init(topic: other, blob: Data())])
        )
        #expect(frame.prefix(5) == Data([0, 0, 0, 75, 0x21]))
        #expect(frame[5..<37] == topic)
        #expect(frame[37..<41] == Data([0, 0, 0, 2]))
        #expect(frame[41..<43] == Data("ab".utf8))
        #expect(frame[43..<75] == other)
        #expect(frame.suffix(4) == Data([0, 0, 0, 0]))
    }

    @Test("UNFOLLOW lists topics; LISTEN ends in on or off; PUBLISH carries its body after the topic")
    func smallLayouts() {
        let unfollow = KeepTalkingIrohSFUFrame.encode(.unfollow([topic, topic]))
        #expect(unfollow.prefix(5) == Data([0, 0, 0, 65, 0x22]))
        #expect(unfollow.dropFirst(5) == topic + topic)
        let on = KeepTalkingIrohSFUFrame.encode(.listen(topic: topic, on: true))
        #expect(on.prefix(5) == Data([0, 0, 0, 34, 0x23]))
        #expect(on.last == 1)
        #expect(KeepTalkingIrohSFUFrame.encode(.listen(topic: topic, on: false)).last == 0)
        let publish = KeepTalkingIrohSFUFrame.encode(.publish(topic: topic, payload: Data("sealed".utf8)))
        #expect(publish[4] == 0x24)
        #expect(publish.suffix(6) == Data("sealed".utf8))
    }

    @Test(
        "Server frames round-trip through the decoder",
        arguments: [
            KeepTalkingIrohSFUFrame.Server.roster(
                [
                    .init(
                        topic: Data(repeating: 9, count: 32),
                        members: [
                            .init(endpointID: Data(repeating: 1, count: 32), blob: Data("a".utf8)),
                            .init(endpointID: Data(repeating: 2, count: 32), blob: Data()),
                        ]
                    ),
                    .init(topic: Data(repeating: 8, count: 32), members: []),
                ],
                more: true
            ),
            .roster([], more: false),
            .online(
                endpointID: Data(repeating: 3, count: 32),
                rooms: [
                    .init(topic: Data(repeating: 9, count: 32), blob: Data("b".utf8)),
                    .init(topic: Data(repeating: 8, count: 32), blob: Data()),
                ]
            ),
            .offline(
                endpointID: Data(repeating: 4, count: 32),
                topics: [Data(repeating: 9, count: 32), Data(repeating: 8, count: 32)]
            ),
            .deliver(topic: Data(repeating: 9, count: 32), payload: Data("payload".utf8)),
            .error(topic: Data(repeating: 9, count: 32), reason: "room full"),
            .error(topic: KeepTalkingIrohSFUFrame.noTopic, reason: "too many topics"),
        ]
    )
    func serverRoundTrip(_ frame: KeepTalkingIrohSFUFrame.Server) throws {
        let wire = KeepTalkingIrohSFUFrame.encode(frame)
        let length = try KeepTalkingIrohSFUFrame.frameLength(fromPrefix: wire.prefix(4))
        #expect(length == wire.count - 4)
        #expect(try KeepTalkingIrohSFUFrame.decodeServer(wire.dropFirst(4)) == frame)
    }

    @Test("Out-of-range lengths, unknown tags and short bodies are rejected")
    func rejectsBadFrames() {
        #expect(throws: KeepTalkingIrohSFUFrame.DecodeError.badLength(0)) {
            try KeepTalkingIrohSFUFrame.frameLength(fromPrefix: Data([0, 0, 0, 0]))
        }
        #expect(throws: KeepTalkingIrohSFUFrame.DecodeError.self) {
            try KeepTalkingIrohSFUFrame.frameLength(fromPrefix: Data([0, 0x20, 0, 1]))
        }
        #expect(throws: KeepTalkingIrohSFUFrame.DecodeError.unknownTag(0x99)) {
            try KeepTalkingIrohSFUFrame.decodeServer(Data([0x99]))
        }
        #expect(throws: KeepTalkingIrohSFUFrame.DecodeError.truncated) {
            try KeepTalkingIrohSFUFrame.decodeServer(Data([0x32]) + Data(repeating: 0, count: 40))
        }
    }

    @Test("PUBLISH_TO puts the recipient between the topic and the payload")
    func publishToLayout() {
        let recipient = Data(repeating: 0xAB, count: 32)
        let frame = KeepTalkingIrohSFUFrame.encode(
            KeepTalkingIrohSFUFrame.Client.publishTo(topic: topic, recipient: recipient, payload: Data("hi".utf8))
        )
        // [len][0x25][topic(32)][recipient(32)][payload]
        #expect(frame.prefix(5) == Data([0, 0, 0, 67, 0x25]))
        #expect(frame[5..<37] == topic)
        #expect(frame[37..<69] == recipient)
        #expect(frame.suffix(2) == Data("hi".utf8))
    }

    @Test("The ALPN is keeptalking/sfu/3, and ROSTER puts its flags first")
    func protocolV3Layout() throws {
        #expect(KeepTalkingIrohSFUFrame.alpn == Data("keeptalking/sfu/3".utf8))
        let roster = KeepTalkingIrohSFUFrame.encode(
            KeepTalkingIrohSFUFrame.Server.roster(
                [.init(topic: topic, members: [.init(endpointID: memberID, blob: Data("x".utf8))])], more: true
            )
        )
        // [len][0x31][flags][topic(32)][u16 count][id(32)][u32 len][blob]
        #expect(roster.prefix(6) == Data([0, 0, 0, 73, 0x31, KeepTalkingIrohSFUFrame.rosterMore]))
        #expect(roster[6..<38] == topic)
        #expect(roster[38..<40] == Data([0, 1]))
        #expect(roster[40..<72] == memberID)
        #expect(roster[72..<76] == Data([0, 0, 0, 1]))
        let error = KeepTalkingIrohSFUFrame.encode(
            KeepTalkingIrohSFUFrame.Server.error(topic: topic, reason: "x")
        )
        #expect(error[4] == 0x3F)
        #expect(error[5..<37] == topic)
    }

    @Test("A full hello of 512 rooms fits what an unproven link may send")
    func fullHelloFits() throws {
        let blob = try KeepTalkingIrohPresenceSeal.seal(
            nodeID: UUID(), endpointID: memberID, bluetoothEndpointID: memberID, isListening: true,
            contextID: context, secret: Data(repeating: 7, count: 32)
        )
        let frame = KeepTalkingIrohPeerFrame.Hello.frame(
            Array(repeating: blob, count: KeepTalkingIrohPeerFrame.Hello.maxBlobs))
        #expect(KeepTalkingIrohPeerFrame.bodyLength(fromPrefix: frame.prefix(4), proven: false) != nil)
        let decoded = try #require(KeepTalkingIrohPeerFrame.decode(frame.dropFirst(4)))
        #expect(KeepTalkingIrohPeerFrame.Hello.decode(decoded.payload)?.count == 512)
        #expect(
            KeepTalkingIrohPresenceSeal.open(blob, contextID: context, secret: Data(repeating: 7, count: 32))?
                .isListening == true)
    }

    @Test("SFU datagrams are topic ‖ payload")
    func datagrams() throws {
        let datagram = KeepTalkingIrohSFUFrame.datagram(topic: topic, payload: Data("voice".utf8))
        let split = try #require(KeepTalkingIrohSFUFrame.splitDatagram(datagram))
        #expect(split.topic == topic)
        #expect(split.payload == Data("voice".utf8))
        #expect(KeepTalkingIrohSFUFrame.splitDatagram(Data(repeating: 0, count: 31)) == nil)
    }

    @Test("A topic is stable per context and secret, and hides both")
    func topicDerivation() {
        let secret = Data(repeating: 7, count: 32)
        let one = KeepTalkingIrohTopic(contextID: context, secret: secret)
        let again = KeepTalkingIrohTopic(contextID: context, secret: secret)
        let otherSecret = KeepTalkingIrohTopic(contextID: context, secret: Data(repeating: 8, count: 32))
        let otherContext = KeepTalkingIrohTopic(contextID: UUID(), secret: secret)
        #expect(one.topic.count == 32)
        #expect(one.topic == again.topic)
        #expect(one.topic != otherSecret.topic)
        #expect(one.topic != otherContext.topic)
        #expect(one.topic.range(of: context.rfc4122Bytes) == nil)
    }

    @Test("Topic payloads open only with the same topic's key")
    func payloadSeal() throws {
        let secret = Data(repeating: 7, count: 32)
        let topic = KeepTalkingIrohTopic(contextID: context, secret: secret)
        let sealed = try topic.seal(Data("envelope".utf8))
        #expect(topic.open(sealed) == Data("envelope".utf8))
        #expect(sealed.range(of: Data("envelope".utf8)) == nil)
        #expect(KeepTalkingIrohTopic(contextID: context, secret: Data(repeating: 8, count: 32)).open(sealed) == nil)
        #expect(KeepTalkingIrohTopic(contextID: UUID(), secret: secret).open(sealed) == nil)
        var tampered = sealed
        tampered[tampered.count - 1] ^= 0x01
        #expect(topic.open(tampered) == nil)
    }

    @Test("Sealed presence opens only with its own secret and context")
    func sealedPresence() throws {
        let secret = Data(repeating: 7, count: 32)
        let node = UUID()
        let blob = try KeepTalkingIrohPresenceSeal.seal(
            nodeID: node,
            endpointID: memberID,
            contextID: context,
            secret: secret
        )
        let opened = KeepTalkingIrohPresenceSeal.open(blob, contextID: context, secret: secret)
        #expect(opened == .init(nodeID: node, endpointID: memberID))
        #expect(
            KeepTalkingIrohPresenceSeal.open(blob, contextID: context, secret: Data(repeating: 8, count: 32)) == nil)
        #expect(KeepTalkingIrohPresenceSeal.open(blob, contextID: UUID(), secret: secret) == nil)
        var tampered = blob
        tampered[tampered.count - 1] ^= 0x01
        #expect(KeepTalkingIrohPresenceSeal.open(tampered, contextID: context, secret: secret) == nil)
    }

    @Test("Sealed presence carries the Bluetooth endpoint when there is one")
    func sealedPresenceWithBluetooth() throws {
        let secret = Data(repeating: 7, count: 32)
        let node = UUID()
        let bluetoothID = Data(repeating: 0xB1, count: 32)
        let blob = try KeepTalkingIrohPresenceSeal.seal(
            nodeID: node,
            endpointID: memberID,
            bluetoothEndpointID: bluetoothID,
            contextID: context,
            secret: secret
        )
        let opened = try #require(KeepTalkingIrohPresenceSeal.open(blob, contextID: context, secret: secret))
        #expect(opened.nodeID == node)
        #expect(opened.endpointID == memberID)
        #expect(opened.bluetoothEndpointID == bluetoothID)
        let plain = try KeepTalkingIrohPresenceSeal.seal(
            nodeID: node,
            endpointID: memberID,
            contextID: context,
            secret: secret
        )
        #expect(KeepTalkingIrohPresenceSeal.open(plain, contextID: context, secret: secret)?.bluetoothEndpointID == nil)
    }

    @Test("A cached presence key opens what the secret sealed")
    func presenceKey() throws {
        let secret = Data(repeating: 7, count: 32)
        let key = KeepTalkingIrohPresenceSeal.Key(contextID: context, secret: secret)
        let node = UUID()
        let blob = try KeepTalkingIrohPresenceSeal.seal(nodeID: node, endpointID: memberID, key: key)
        #expect(KeepTalkingIrohPresenceSeal.open(blob, contextID: context, secret: secret)?.nodeID == node)
        #expect(KeepTalkingIrohPresenceSeal.open(blob, key: key)?.endpointID == memberID)
        let other = KeepTalkingIrohPresenceSeal.Key(contextID: UUID(), secret: secret)
        #expect(KeepTalkingIrohPresenceSeal.open(blob, key: other) == nil)
    }
}

/// Peer-link frames and hellos: layout, and the caps that keep a stranger
/// from making us read or allocate much.
struct IrohPeerFrameTests {
    private let topic = Data(repeating: 0xAB, count: 32)

    @Test("Peer frames are [len][kind][topic][payload] and decode back")
    func layout() throws {
        let payload = Data("hello".utf8)
        let frame = KeepTalkingIrohPeerFrame.encode(kind: .envelope, topic: topic, payload: payload)
        #expect(frame.prefix(4) == Data([0, 0, 0, UInt8(33 + payload.count)]))
        #expect(frame[4] == 0x01)
        #expect(frame[5..<37] == topic)
        let decoded = try #require(KeepTalkingIrohPeerFrame.decode(frame.dropFirst(4)))
        #expect(decoded == .init(kind: .envelope, topic: topic, payload: payload))
        #expect(KeepTalkingIrohPeerFrame.decode(Data([0x09]) + topic) == nil)
        #expect(KeepTalkingIrohPeerFrame.decode(Data([0x01]) + topic.prefix(10)) == nil)
    }

    @Test("Unproven links get a small frame cap, members the full one")
    func lengthCaps() {
        let small = Data([0, 0, 0x10, 0])  // 4 KiB
        let large = Data([0, 0x10, 0, 0])  // 1 MiB
        let tooShort = Data([0, 0, 0, 10])
        #expect(KeepTalkingIrohPeerFrame.bodyLength(fromPrefix: small, proven: false) == 4096)
        #expect(KeepTalkingIrohPeerFrame.bodyLength(fromPrefix: large, proven: false) == nil)
        #expect(KeepTalkingIrohPeerFrame.bodyLength(fromPrefix: large, proven: true) == 1 << 20)
        #expect(KeepTalkingIrohPeerFrame.bodyLength(fromPrefix: tooShort, proven: true) == nil)
    }

    @Test("Hellos round-trip and refuse anything over the caps whole")
    func hello() throws {
        let blobs = [Data(repeating: 1, count: 112), Data(repeating: 2, count: 112)]
        let frame = KeepTalkingIrohPeerFrame.Hello.frame(blobs)
        let decoded = try #require(KeepTalkingIrohPeerFrame.decode(frame.dropFirst(4)))
        #expect(decoded.kind == .hello)
        #expect(decoded.topic == KeepTalkingIrohSFUFrame.noTopic)
        #expect(KeepTalkingIrohPeerFrame.Hello.decode(decoded.payload) == blobs)
        #expect(KeepTalkingIrohPeerFrame.Hello.decode(Data()) == [])

        var tooMany = Data()
        for _ in 0...KeepTalkingIrohPeerFrame.Hello.maxBlobs {
            tooMany.appendBigEndian(UInt16(1))
            tooMany.append(0)
        }
        #expect(KeepTalkingIrohPeerFrame.Hello.decode(tooMany) == nil)
        var tooLong = Data()
        tooLong.appendBigEndian(UInt16(KeepTalkingIrohPeerFrame.Hello.maxBlobLength + 1))
        tooLong.append(Data(count: KeepTalkingIrohPeerFrame.Hello.maxBlobLength + 1))
        #expect(KeepTalkingIrohPeerFrame.Hello.decode(tooLong) == nil)
        #expect(KeepTalkingIrohPeerFrame.Hello.decode(Data([0, 5, 1, 2])) == nil)
    }
}
