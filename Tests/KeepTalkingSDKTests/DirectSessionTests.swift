import Crypto
import Foundation
import Testing

@testable import KeepTalkingSDK

struct DirectSessionTests {
    private typealias Session = KeepTalkingIrohDirectSession

    private struct Pair {
        let aliceID = UUID()
        let bobID = UUID()
        let alice = Curve25519.KeyAgreement.PrivateKey()
        let bob = Curve25519.KeyAgreement.PrivateKey()

        func sessions(aliceSeesBob: Data? = nil) throws -> (alice: Session, bob: Session) {
            let alice = try Session(
                localNodeID: aliceID,
                remoteNodeID: bobID,
                remotePublicKey: aliceSeesBob ?? Data(bob.publicKey.rawRepresentation),
                localPrivateKey: self.alice
            )
            let bob = try Session(
                localNodeID: bobID,
                remoteNodeID: aliceID,
                remotePublicKey: Data(self.alice.publicKey.rawRepresentation),
                localPrivateKey: self.bob
            )

            return (alice, bob)
        }
    }

    private static func body(_ encoded: Data) -> Data {
        Data(encoded.dropFirst(4))
    }

    private static func handshake(_ alice: Session, _ bob: Session) throws {
        _ = try bob.acceptHeader(alice.streamHeader(lane: .control))
        _ = try alice.acceptHeader(bob.streamHeader(lane: .control))
        guard case .reply(let aliceConfirm) = try alice.receive(body(bob.helloFrame())),
            case .reply(let bobConfirm) = try bob.receive(body(alice.helloFrame()))
        else {
            Issue.record("a hello should be answered with a confirm")
            return
        }
        #expect(try alice.receive(body(bobConfirm)) == .trusted)
        #expect(try bob.receive(body(aliceConfirm)) == .trusted)
    }

    @Test("both sides trust each other after hello and confirm, then envelopes open")
    func handshakeThenEnvelope() throws {
        let (alice, bob) = try Pair().sessions()
        try Self.handshake(alice, bob)
        #expect(alice.isTrusted && bob.isTrusted)
        let payload = Data("catalog?".utf8)
        #expect(try bob.receive(Self.body(alice.envelopeFrame(payload))) == .envelope(payload))
    }

    @Test("a hello sealed to a stale public key fails to open")
    func staleKeyCannotOpen() throws {
        let stale = Data(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)
        let (alice, bob) = try Pair().sessions(aliceSeesBob: stale)
        _ = try bob.acceptHeader(alice.streamHeader(lane: .control))
        #expect(throws: Session.SessionError.cannotOpen) {
            try bob.receive(Self.body(alice.helloFrame()))
        }
    }

    @Test("a stream header from another node is a sender mismatch")
    func senderMismatch() throws {
        let pair = Pair()
        let (_, bob) = try pair.sessions()
        let carol = try Session(
            localNodeID: UUID(),
            remoteNodeID: pair.bobID,
            remotePublicKey: Data(pair.bob.publicKey.rawRepresentation),
            localPrivateKey: Curve25519.KeyAgreement.PrivateKey()
        )
        #expect(throws: Session.SessionError.senderMismatch) {
            try bob.acceptHeader(carol.streamHeader(lane: .control))
        }
    }

    @Test("another protocol version is refused before anything opens")
    func versionMismatch() throws {
        let (alice, bob) = try Pair().sessions()
        var header = alice.streamHeader(lane: .control)
        header[header.startIndex + 1] = 2
        #expect(throws: Session.SessionError.versionMismatch(2)) { try bob.acceptHeader(header) }
    }

    @Test("a confirm echoing the wrong challenge is refused")
    func wrongConfirm() throws {
        let (alice, bob) = try Pair().sessions()
        _ = try bob.acceptHeader(alice.streamHeader(lane: .control))
        let forged = try alice.confirmFrame(echo: KeepTalkingDirectCrypto.makeChallenge())
        #expect(throws: Session.SessionError.wrongConfirm) { try bob.receive(Self.body(forged)) }
        #expect(!bob.isTrusted)
    }

    @Test("a hello relabelled as a confirm fails to open")
    func kindIsAuthenticated() throws {
        let (alice, bob) = try Pair().sessions()
        _ = try bob.acceptHeader(alice.streamHeader(lane: .control))
        var frame = Self.body(try alice.helloFrame())
        frame[frame.startIndex] = KeepTalkingIrohDirectFrame.Kind.confirm.rawValue
        #expect(throws: Session.SessionError.cannotOpen) { try bob.receive(frame) }
    }

    @Test("a replayed envelope is dropped")
    func replayDropped() throws {
        let (alice, bob) = try Pair().sessions()
        try Self.handshake(alice, bob)
        let frame = Self.body(try alice.envelopeFrame(Data("once".utf8)))
        #expect(try bob.receive(frame) == .envelope(Data("once".utf8)))
        #expect(try bob.receive(frame) == .none)
    }

    @Test("a second stream with another ephemeral key is refused")
    func ephemeralChanged() throws {
        let pair = Pair()
        let (alice, bob) = try pair.sessions()
        let (other, _) = try pair.sessions()
        _ = try bob.acceptHeader(alice.streamHeader(lane: .control))
        #expect(try bob.acceptHeader(alice.streamHeader(lane: .interactive)) == .interactive)
        #expect(throws: Session.SessionError.ephemeralChanged) {
            try bob.acceptHeader(other.streamHeader(lane: .interactive))
        }
    }

    @Test("on the SFU a new peer ephemeral key resets trust and opens the new session's frames")
    func rekeyResetsTrust() throws {
        let pair = Pair()
        let (alice, bob) = try pair.sessions()
        try Self.handshake(alice, bob)
        let (reborn, _) = try pair.sessions()
        #expect(try bob.acceptHeader(reborn.streamHeader(lane: .control), allowRekey: true) == .control)
        #expect(!bob.isTrusted)
        guard case .reply = try bob.receive(Self.body(reborn.helloFrame())) else {
            Issue.record("the reborn session's hello should open and be answered")
            return
        }
    }

    @Test("a frame before any stream header is malformed")
    func frameBeforeHeader() throws {
        let (alice, bob) = try Pair().sessions()
        #expect(throws: Session.SessionError.malformed) { try bob.receive(Self.body(alice.helloFrame())) }
    }

    @Test("waiting for trust resolves on confirm and fails on close")
    func waitingForTrust() async throws {
        let (alice, bob) = try Pair().sessions()
        let trusted = Task { await bob.waitUntilTrusted() }
        try Self.handshake(alice, bob)
        #expect(await trusted.value)

        let (_, lonely) = try Pair().sessions()
        let abandoned = Task { await lonely.waitUntilTrusted() }
        try await Task.sleep(for: .milliseconds(20))
        lonely.close()
        #expect(await abandoned.value == false)
        #expect(await lonely.waitUntilTrusted() == false)
    }

    @Test("the peer's close code is read from iroh's close reason")
    func peerCloseCode() {
        typealias Frame = KeepTalkingIrohDirectFrame
        #expect(Frame.peerCloseCode("closed by peer: stale key (code 16)") == 16)
        #expect(Frame.peerCloseCode("closed by peer: 16") == 16)
        #expect(Frame.peerCloseCode("closed by peer: odd (reason) text (code 19)") == 19)
        #expect(Frame.peerCloseCode("closed") == nil)
        #expect(Frame.peerCloseCode("timed out") == nil)
    }
}
