import Crypto
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

struct BluetoothSessionTests {
    typealias Session = KeepTalkingBluetoothSession
    typealias Lane = KeepTalkingEnvelopeLane

    final class Heard: Sendable {
        let frames = NIOLockedValueBox<[(Data, Lane)]>([])

        var count: Int { frames.withLockedValue(\.count) }
    }

    struct Pair {
        let dialler: Session
        let acceptor: Session
        let diallerKey: Curve25519.Signing.PrivateKey
        let acceptorKey: Curve25519.Signing.PrivateKey
        let pipes: (MemoryPipe, MemoryPipe)
    }

    func pair(expecting: Data? = nil) async throws -> Pair {
        let pipes = MemoryPipe.pair()
        let (diallerKey, acceptorKey) = (Curve25519.Signing.PrivateKey(), Curve25519.Signing.PrivateKey())
        async let acceptor = Session.establish(over: pipes.1, role: .acceptor, identity: acceptorKey)
        let dialler = try await Session.establish(
            over: pipes.0, role: .dialler, identity: diallerKey, expecting: expecting)
        return Pair(
            dialler: dialler, acceptor: try await acceptor, diallerKey: diallerKey, acceptorKey: acceptorKey,
            pipes: pipes)
    }

    func listen(_ session: Session, limit: Int = 8 << 20) -> Heard {
        let heard = Heard()
        session.start(
            onFrame: { frame, lane in heard.frames.withLockedValue { $0.append((frame, lane)) } },
            limit: { limit })
        return heard
    }

    func eventually(_ what: String, seconds: Double = 60, _ check: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if check() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("timed out: \(what)")
    }

    @Test("the handshake proves each side's key to the other")
    func handshake() async throws {
        let pair = try await pair()
        #expect(pair.dialler.remoteID == pair.acceptorKey.publicKey.rawRepresentation)
        #expect(pair.acceptor.remoteID == pair.diallerKey.publicKey.rawRepresentation)
    }

    @Test("a dialler refuses a device that proves another key than the one it dialled")
    func wrongDevice() async throws {
        let pipes = MemoryPipe.pair()
        let acceptor = Task {
            try await Session.establish(over: pipes.1, role: .acceptor, identity: Curve25519.Signing.PrivateKey())
        }
        await #expect(throws: KeepTalkingBluetoothError.self) {
            try await Session.establish(
                over: pipes.0, role: .dialler, identity: Curve25519.Signing.PrivateKey(),
                expecting: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        }
        await #expect(throws: (any Error).self) { try await acceptor.value }
    }

    @Test("a peer that isn't speaking the protocol fails the handshake")
    func strangerOnThePipe() async throws {
        let pipes = MemoryPipe.pair()
        try await pipes.0.write(Data(repeating: 7, count: 80))
        await #expect(throws: KeepTalkingBluetoothError.self) {
            try await Session.establish(over: pipes.1, role: .acceptor, identity: Curve25519.Signing.PrivateKey())
        }
    }

    @Test("frames arrive whole, in order on each lane, in both directions")
    func framesArrive() async throws {
        let pair = try await pair()
        let (atDialler, atAcceptor) = (listen(pair.dialler), listen(pair.acceptor))
        let frames = (0..<20).map { Data(repeating: UInt8($0), count: 100 + $0 * 700) }
        for frame in frames { try await pair.dialler.send(frame, lane: .interactive) }
        try await pair.acceptor.send(Data("back".utf8), lane: .control)
        try await pair.dialler.send(Data(), lane: .control)
        try await eventually("frames arrive") { atAcceptor.count == 21 && atDialler.count == 1 }
        let heard = atAcceptor.frames.withLockedValue { $0 }
        #expect(heard.filter { $0.1 == .interactive }.map(\.0) == frames)
        #expect(heard.filter { $0.1 == .control }.map(\.0) == [Data()])
        #expect(atDialler.frames.withLockedValue { $0.map(\.0) } == [Data("back".utf8)])
    }

    @Test("a large bulk frame doesn't hold a control frame up")
    func lanesDoNotWait() async throws {
        let pair = try await pair()
        let atAcceptor = listen(pair.acceptor)
        _ = listen(pair.dialler)
        let bulk = Data(repeating: 9, count: 600_000)
        let pipe = TestGate()
        pair.pipes.0.hold.withLockedValue { $0 = pipe }
        async let sentBulk: Void = pair.dialler.send(bulk, lane: .bulk)
        try await eventually("the bulk frame is queued") { pair.dialler.queuedFrames == 1 }
        async let sentControl: Void = pair.dialler.send(Data("urgent".utf8), lane: .control)
        try await eventually("both frames are queued") { pair.dialler.queuedFrames == 2 }
        await pipe.open()
        _ = try await (sentBulk, sentControl)
        try await eventually("both arrive") { atAcceptor.count == 2 }
        let order = atAcceptor.frames.withLockedValue { $0.map(\.1) }
        #expect(order == [.control, .bulk])
        #expect(atAcceptor.frames.withLockedValue { $0.last?.0 } == bulk)
    }

    @Test("a damaged record closes the session")
    func tampering() async throws {
        let pair = try await pair()
        let atAcceptor = listen(pair.acceptor)
        _ = listen(pair.dialler)
        pair.pipes.0.spoil.withLockedValue {
            $0 = { bytes in
                var bytes = bytes
                bytes[bytes.count - 1] ^= 1
                return bytes
            }
        }
        try? await pair.dialler.send(Data("hello".utf8), lane: .control)
        await pair.acceptor.closed()
        #expect(atAcceptor.count == 0)
        await pair.dialler.closed()
        await #expect(throws: KeepTalkingBluetoothError.self) {
            try await pair.dialler.send(Data("again".utf8), lane: .control)
        }
    }

    @Test("a frame over the limit closes the session before it is taken in")
    func oversizedFrame() async throws {
        let pair = try await pair()
        let atAcceptor = listen(pair.acceptor, limit: 10_000)
        _ = listen(pair.dialler)
        try? await pair.dialler.send(Data(repeating: 1, count: 50_000), lane: .bulk)
        await pair.acceptor.closed()
        #expect(atAcceptor.count == 0)
    }

    @Test("closing one side ends the other")
    func closing() async throws {
        let pair = try await pair()
        _ = (listen(pair.dialler), listen(pair.acceptor))
        pair.dialler.close()
        await pair.acceptor.closed()
        #expect(pair.acceptor.isClosed)
    }
}
