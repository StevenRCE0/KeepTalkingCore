#if canImport(Darwin)
import Crypto
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

@Suite(.serialized)
struct DirectHostTests {
    private typealias Host = KeepTalkingIrohDirectHost

    private final class Recorder: Sendable {
        private let box: NIOLockedValueBox<[Host.Event]>
        private let task: Task<Void, Never>

        init(_ events: AsyncStream<Host.Event>) {
            let box = NIOLockedValueBox<[Host.Event]>([])
            self.box = box
            task = Task {
                for await event in events {
                    box.withLockedValue { $0.append(event) }
                }
            }
        }

        deinit {
            task.cancel()
        }

        func contains(_ match: (Host.Event) -> Bool) -> Bool {
            box.withLockedValue { $0.contains(where: match) }
        }

        func waitFor(within timeout: Duration = testPatience, _ match: (Host.Event) -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if contains(match) { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }

            return contains(match)
        }
    }

    private struct Node {
        let id: UUID
        let host: Host
        let recorder: Recorder
        let relationKey: Curve25519.KeyAgreement.PrivateKey

        static func started(
            id: UUID = UUID(),
            relationKey: Curve25519.KeyAgreement.PrivateKey = .init(),
            pairs: FakePairSFU? = nil,
            reachable: Bool = true
        ) async throws -> Node {
            let host = Host(
                localNodeID: id,
                configuration: .init(
                    dialTimeout: .seconds(2),
                    handshakeTimeout: .seconds(5),
                    pairHelloInterval: .milliseconds(200),
                    addressBook: reachable ? DirectHostTests.addressBook : nil
                ),
                pairTransport: pairs?.transport ?? .unavailable
            )
            try await host.start()

            return Node(id: id, host: host, recorder: Recorder(host.events), relationKey: relationKey)
        }

        func peer(for other: Node, remotePublicKey: Data? = nil) -> Host.Peer {
            Host.Peer(
                nodeID: other.id,
                remotePublicKey: remotePublicKey ?? Data(other.relationKey.publicKey.rawRepresentation),
                localPrivateKey: relationKey
            )
        }

        func boundEndpoints(for other: Node) -> (local: Data?, remote: Data?) {
            let status = host.snapshot().first { $0.nodeID == other.id }

            return (status?.localEndpointID, status?.remoteEndpointID)
        }
    }

    static let addressBook = KeepTalkingIrohDirectAddressBook()

    private static func waitBound(_ nodes: (Node, Node)) async {
        let deadline = ContinuousClock.now + testPatience
        while ContinuousClock.now < deadline {
            if nodes.0.boundEndpoints(for: nodes.1).local != nil, nodes.1.boundEndpoints(for: nodes.0).local != nil {
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Dials until it holds: a dial that a busy machine times out isn't tried again for a while.
    private static func link(_ node: Node, to other: Node) async throws -> Bool {
        for _ in 0..<60 {
            try node.host.dial(other.id)
            if await node.recorder.waitFor(within: .milliseconds(500), trusted(other.id, via: .direct)) { return true }
        }

        return false
    }

    private static func received(
        _ node: UUID,
        _ lane: KeepTalkingEnvelopeLane,
        _ payload: Data,
        via path: Host.Path
    ) -> (Host.Event) -> Bool {
        { event in
            guard case .received(let from, let got, let body, let route) = event else { return false }

            return from == node && got == lane && body == payload && route == path
        }
    }

    private static func trusted(_ node: UUID, via path: Host.Path) -> (Host.Event) -> Bool {
        { event in
            guard case .trusted(let peer, let route) = event else { return false }

            return peer == node && route == path
        }
    }

    private static func trustFailed(_ node: UUID, _ failure: Host.TrustFailure) -> (Host.Event) -> Bool {
        { event in
            guard case .trustFailed(let peer, let got) = event else { return false }

            return peer == node && got == failure
        }
    }

    private static func anyTrustFailure(_ event: Host.Event) -> Bool {
        if case .trustFailed = event { return true }

        return false
    }

    private static func anyReceived(_ event: Host.Event) -> Bool {
        if case .received = event { return true }

        return false
    }

    // MARK: - Direct

    @Test("each side derives the other's endpoint, so nothing is advertised")
    func derivedEndpointsAgree() async throws {
        let alice = try await Node.started()
        let bob = try await Node.started()
        alice.host.setPeers([alice.peer(for: bob)])
        bob.host.setPeers([bob.peer(for: alice)])
        await Self.waitBound((alice, bob))

        let fromAlice = alice.boundEndpoints(for: bob)
        let fromBob = bob.boundEndpoints(for: alice)
        #expect(fromAlice.local != nil && fromAlice.remote != nil)
        #expect(fromAlice.local == fromBob.remote)
        #expect(fromAlice.remote == fromBob.local)
        #expect(fromAlice.local != fromAlice.remote)

        await alice.host.shutdown()
        await bob.host.shutdown()
    }

    @Test("two allowed hosts confirm keys and carry envelopes both ways")
    func roundTrip() async throws {
        let alice = try await Node.started()
        let bob = try await Node.started()
        alice.host.setPeers([alice.peer(for: bob)])
        bob.host.setPeers([bob.peer(for: alice)])
        await Self.waitBound((alice, bob))

        let request = Data("catalog?".utf8)
        try alice.host.send(request, to: bob.id, lane: .interactive)
        #expect(await bob.recorder.waitFor(Self.received(alice.id, .interactive, request, via: .direct)))
        #expect(await alice.recorder.waitFor(Self.trusted(bob.id, via: .direct)))
        #expect(await bob.recorder.waitFor(Self.trusted(alice.id, via: .direct)))

        let reply = Data("catalog!".utf8)
        try bob.host.send(reply, to: alice.id, lane: .control)
        #expect(await alice.recorder.waitFor(Self.received(bob.id, .control, reply, via: .direct)))
        #expect(alice.host.snapshot().first?.phase == .trusted)

        await alice.host.shutdown()
        await bob.host.shutdown()
    }

    @Test("a host missing from the allowlist is closed and never trusted")
    func notAllowed() async throws {
        let alice = try await Node.started()
        let bob = try await Node.started()
        alice.host.setPeers([alice.peer(for: bob)])
        let deadline = ContinuousClock.now + testPatience
        while alice.boundEndpoints(for: bob).local == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }

        try alice.host.dial(bob.id)
        let closedOrFailed = await alice.recorder.waitFor { event in
            switch event {
                case .closed(let peer, _), .dialFailed(let peer, _): return peer == bob.id
                default: return false
            }
        }
        #expect(closedOrFailed)
        #expect(!alice.recorder.contains(Self.trusted(bob.id, via: .direct)))
        #expect(!bob.recorder.contains(Self.trusted(alice.id, via: .direct)))

        await alice.host.shutdown()
        await bob.host.shutdown()
    }

    @Test("a stale public key derives other endpoints, so the peer is unreachable and nothing revokes")
    func staleKeyIsUnreachable() async throws {
        let alice = try await Node.started()
        let bob = try await Node.started()
        let stale = Data(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)
        alice.host.setPeers([alice.peer(for: bob, remotePublicKey: stale)])
        bob.host.setPeers([bob.peer(for: alice)])
        await Self.waitBound((alice, bob))
        #expect(alice.boundEndpoints(for: bob).remote != bob.boundEndpoints(for: alice).local)

        try alice.host.send(Data("catalog?".utf8), to: bob.id, lane: .interactive)
        #expect(
            await alice.recorder.waitFor { event in
                if case .dialFailed(let peer, _) = event { return peer == bob.id }
                return false
            })
        #expect(!alice.recorder.contains(Self.anyTrustFailure))
        #expect(!bob.recorder.contains(Self.anyTrustFailure))
        #expect(!bob.recorder.contains(Self.anyReceived))

        await alice.host.shutdown()
        await bob.host.shutdown()
    }

    // MARK: - Faults

    @Test("a frame sealed to a wrong public key fails trust on both sides; a wrong version only closes")
    func injectedFaults() async throws {
        let alice = try await Node.started()
        let bob = try await Node.started()
        alice.host.setPeers([alice.peer(for: bob)])
        bob.host.setPeers([bob.peer(for: alice)])
        await Self.waitBound((alice, bob))
        try alice.host.send(Data("hi".utf8), to: bob.id, lane: .control)
        #expect(await bob.recorder.waitFor(Self.received(alice.id, .control, Data("hi".utf8), via: .direct)))

        try alice.host.inject(.wrongProtocolVersion, to: bob.id)
        #expect(
            await alice.recorder.waitFor { event in
                if case .closed(let peer, _) = event { return peer == bob.id }
                return false
            })
        #expect(!alice.recorder.contains(Self.anyTrustFailure))
        #expect(!bob.recorder.contains(Self.anyTrustFailure))

        try alice.host.dial(bob.id)
        let deadline = ContinuousClock.now + testPatience
        while alice.host.snapshot().first?.phase != .trusted && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(alice.host.snapshot().first?.phase == .trusted)
        try alice.host.inject(.wrongPublicKey, to: bob.id)
        #expect(await bob.recorder.waitFor(Self.trustFailed(alice.id, .cannotOpen)))
        #expect(await alice.recorder.waitFor(Self.trustFailed(bob.id, .peerCouldNotOpen)))

        await alice.host.shutdown()
        await bob.host.shutdown()
    }

    @Test("garbage on the pair topic is dropped without revoking")
    func injectedGarbage() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(pairs: sfu, reachable: false)
        let bob = try await Node.started(pairs: sfu, reachable: false)
        alice.host.setPeers([alice.peer(for: bob)])
        bob.host.setPeers([bob.peer(for: alice)])
        try alice.host.send(Data("hi".utf8), to: bob.id, lane: .control)
        #expect(await bob.recorder.waitFor(Self.received(alice.id, .control, Data("hi".utf8), via: .sfu)))

        try alice.host.inject(.garbageOnPairTopic, to: bob.id)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!bob.recorder.contains(Self.anyTrustFailure))
        #expect(bob.host.recentLog().contains { $0.contains("dropped a frame") })

        await alice.host.shutdown()
        await bob.host.shutdown()
    }

    // MARK: - SFU pair room

    @Test("with no direct path the pair room carries envelopes over the SFU")
    func pairRoomFallback() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(pairs: sfu, reachable: false)
        let bob = try await Node.started(pairs: sfu, reachable: false)
        alice.host.setPeers([alice.peer(for: bob)])
        bob.host.setPeers([bob.peer(for: alice)])

        let request = Data("catalog?".utf8)
        try alice.host.send(request, to: bob.id, lane: .interactive)
        #expect(await bob.recorder.waitFor(Self.received(alice.id, .interactive, request, via: .sfu)))
        #expect(await alice.recorder.waitFor(Self.trusted(bob.id, via: .sfu)))
        #expect(!alice.recorder.contains(Self.trusted(bob.id, via: .direct)))

        let reply = Data("catalog!".utf8)
        try bob.host.send(reply, to: alice.id, lane: .interactive)
        #expect(await alice.recorder.waitFor(Self.received(bob.id, .interactive, reply, via: .sfu)))
        #expect(sfu.roomIDs.count == 1)

        await alice.host.shutdown()
        await bob.host.shutdown()
    }

    @Test("frames that fail to open on the SFU are dropped and never revoke")
    func pairRoomNeverRevokes() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(pairs: sfu, reachable: false)
        let bob = try await Node.started(pairs: sfu, reachable: false)
        let stale = Data(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)
        alice.host.setPeers([alice.peer(for: bob, remotePublicKey: stale)])
        bob.host.setPeers([bob.peer(for: alice)])

        try alice.host.send(Data("catalog?".utf8), to: bob.id, lane: .interactive)
        try await Task.sleep(for: .seconds(3))
        for roomID in sfu.roomIDs {
            sfu.inject(Data(repeating: 0xAB, count: 120), into: roomID)
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(!alice.recorder.contains(Self.anyTrustFailure))
        #expect(!bob.recorder.contains(Self.anyTrustFailure))
        #expect(!bob.recorder.contains(Self.anyReceived))
        #expect(!alice.recorder.contains(Self.trusted(bob.id, via: .sfu)))

        await alice.host.shutdown()
        await bob.host.shutdown()
    }

    @Test("a peer that restarts its pair session is trusted again")
    func pairRoomRekey() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(pairs: sfu, reachable: false)
        let bob = try await Node.started(pairs: sfu, reachable: false)
        alice.host.setPeers([alice.peer(for: bob)])
        bob.host.setPeers([bob.peer(for: alice)])
        try alice.host.send(Data("first".utf8), to: bob.id, lane: .interactive)
        #expect(await bob.recorder.waitFor(Self.received(alice.id, .interactive, Data("first".utf8), via: .sfu)))
        await bob.host.shutdown()

        let reborn = try await Node.started(id: bob.id, relationKey: bob.relationKey, pairs: sfu, reachable: false)
        reborn.host.setPeers([reborn.peer(for: alice)])
        try await Task.sleep(for: .milliseconds(300))
        try alice.host.send(Data("second".utf8), to: bob.id, lane: .interactive)
        #expect(await reborn.recorder.waitFor(Self.received(alice.id, .interactive, Data("second".utf8), via: .sfu)))

        await alice.host.shutdown()
        await reborn.host.shutdown()
    }

    @Test("forced onto the SFU, then a direct link takes over")
    func directTakesOver() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(pairs: sfu)
        let bob = try await Node.started(pairs: sfu)
        alice.host.setPeers([alice.peer(for: bob)])
        bob.host.setPeers([bob.peer(for: alice)])
        alice.host.setForcedSFU(true, for: bob.id)
        bob.host.setForcedSFU(true, for: alice.id)

        try alice.host.send(Data("via sfu".utf8), to: bob.id, lane: .interactive)
        #expect(await bob.recorder.waitFor(Self.received(alice.id, .interactive, Data("via sfu".utf8), via: .sfu)))
        #expect(!alice.recorder.contains(Self.trusted(bob.id, via: .direct)))
        #expect(alice.host.snapshot().first?.forcedSFU == true)

        bob.host.setForcedSFU(false, for: alice.id)
        alice.host.setForcedSFU(false, for: bob.id)
        #expect(try await Self.link(alice, to: bob))
        try alice.host.send(Data("via direct".utf8), to: bob.id, lane: .interactive)
        #expect(
            await bob.recorder.waitFor(Self.received(alice.id, .interactive, Data("via direct".utf8), via: .direct))
        )

        await alice.host.shutdown()
        await bob.host.shutdown()
    }
}
#endif
