import Crypto
import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct OwnedDeviceKeyTests {
    private static func device() async throws -> KeepTalkingIdentity {
        let device = KeepTalkingIdentity(node: UUID(), localStore: try await KeepTalkingInMemoryStore.make())
        try await KeepTalkingNode(id: device.node, lastSeenAt: Date()).create(on: device.database)

        return device
    }

    private static func publicKey(of device: KeepTalkingIdentity) async throws -> String {
        try await withKeepTalkingClient(device) { kt in try await KeepTalkingNodesActuator.devicePublicKey()(kt) }
    }

    private static func connect(_ device: KeepTalkingIdentity, _ publicKeys: [UUID: String]) async throws -> Int {
        try await withKeepTalkingClient(device) { kt in
            try await KeepTalkingNodesActuator.connectOwnedDevices(publicKeys: publicKeys)(kt)
        }
    }

    private static func links(of device: KeepTalkingIdentity) async throws -> [KeepTalkingDirectPeerEntry] {
        try await KeepTalkingNodesActuator.directPeers(localNodeID: device.node, keychain: device.keychain)(
            device.database)
    }

    private static func endpoint(
        _ entry: KeepTalkingDirectPeerEntry, owner: UUID, other: UUID
    ) throws -> Data {
        try KeepTalkingDirectCrypto.endpointSeed(
            localPrivateKey: entry.localPrivateKey, remotePublicKey: entry.remotePublicKey,
            ownerNodeID: owner, otherNodeID: other, epoch: 1)
    }

    @Test("three devices that each published one key share a different secret per pair")
    func onePublishedKeyEach() async throws {
        let devices = [try await Self.device(), try await Self.device(), try await Self.device()]
        var keys: [UUID: String] = [:]
        for device in devices { keys[device.node] = try await Self.publicKey(of: device) }
        for device in devices {
            #expect(try await Self.connect(device, keys) == 2)
            #expect(try await Self.connect(device, keys) == 0)
            #expect(try await Self.publicKey(of: device) == keys[device.node])
        }

        var secrets: Set<Data> = []
        for (a, b) in [(0, 1), (0, 2), (1, 2)].map({ (devices[$0.0], devices[$0.1]) }) {
            let aLink = try #require(try await Self.links(of: a).first { $0.nodeID == b.node })
            let bLink = try #require(try await Self.links(of: b).first { $0.nodeID == a.node })
            #expect(aLink.relationship == .owner)
            let secret = try Self.endpoint(aLink, owner: a.node, other: b.node)
            #expect(try Self.endpoint(bLink, owner: a.node, other: b.node) == secret)
            secrets.insert(secret)
        }
        #expect(secrets.count == 3)
    }

    @Test("a device paired by an older build is linked anew on the same relation")
    func replacesPairKeys() async throws {
        let (device, other) = (try await Self.device(), try await Self.device())
        try await KeepTalkingNodesActuator.connectPeer(
            node: other.node, localPrivateKey: Curve25519.KeyAgreement.PrivateKey(),
            remotePublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            as: .owner, localNodeID: device.node, keychain: device.keychain
        )(device.database)
        let before = try await KeepTalkingNodeRelation.rows(from: device.node, to: other.node, on: device.database)

        #expect(try await Self.connect(device, [:]) == 0)
        let otherKey = try await Self.publicKey(of: other)
        #expect(try await Self.connect(device, [other.node: otherKey]) == 1)

        let after = try await KeepTalkingNodeRelation.rows(from: device.node, to: other.node, on: device.database)
        #expect(after.map(\.id) == before.map(\.id))
        let link = try #require(try await Self.links(of: device).first)
        #expect(link.remotePublicKey.base64EncodedString() == otherKey)
    }

    @Test("an unreadable key, or this device's own, links nothing")
    func ignoresUnusableKeys() async throws {
        let device = try await Self.device()
        let own = try await Self.publicKey(of: device)
        let changed = try await Self.connect(device, [device.node: own, UUID(): "damaged", UUID(): "AAAA"])
        #expect(changed == 0)
        #expect(try await Self.links(of: device).isEmpty)
    }
}
