import Crypto
import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct DirectCryptoTests {
    private typealias Direct = KeepTalkingDirectCrypto

    private struct Pair {
        let aliceID = UUID()
        let bobID = UUID()
        let alice = Curve25519.KeyAgreement.PrivateKey()
        let bob = Curve25519.KeyAgreement.PrivateKey()

        var alicePublic: Data { Data(alice.publicKey.rawRepresentation) }
        var bobPublic: Data { Data(bob.publicKey.rawRepresentation) }

        func link(bobPrivate: Curve25519.KeyAgreement.PrivateKey? = nil) throws -> (Direct.Sealer, Direct.Opener) {
            let ephemeral = Direct.makeEphemeral()
            let send = try Direct.sendKey(
                ephemeral: ephemeral,
                recipientPublicKey: bobPublic,
                senderNodeID: aliceID,
                recipientNodeID: bobID
            )
            let receive = try Direct.receiveKey(
                localPrivateKey: bobPrivate ?? bob,
                senderEphemeralPublicKey: Data(ephemeral.publicKey.rawRepresentation),
                senderNodeID: aliceID,
                recipientNodeID: bobID
            )

            return (Direct.Sealer(key: send), Direct.Opener(key: receive))
        }
    }

    @Test("a frame sealed to the recipient's public key opens with its private key")
    func roundTrip() throws {
        let (sealer, opener) = try Pair().link()
        let frame = try sealer.seal(Data("hello".utf8))
        #expect(try opener.open(frame) == Data("hello".utf8))
    }

    @Test("a frame sealed to a stale public key fails to open")
    func stalePublicKeyFailsToOpen() throws {
        let (sealer, opener) = try Pair().link(bobPrivate: Curve25519.KeyAgreement.PrivateKey())
        let frame = try sealer.seal(Data("hello".utf8))
        #expect(throws: Direct.DirectCryptoError.openFailed) { try opener.open(frame) }
    }

    @Test("the transcript binds the sender's node id")
    func transcriptBindsSender() throws {
        let pair = Pair()
        let ephemeral = Direct.makeEphemeral()
        let send = try Direct.sendKey(
            ephemeral: ephemeral,
            recipientPublicKey: pair.bobPublic,
            senderNodeID: pair.aliceID,
            recipientNodeID: pair.bobID
        )
        let impostor = try Direct.receiveKey(
            localPrivateKey: pair.bob,
            senderEphemeralPublicKey: Data(ephemeral.publicKey.rawRepresentation),
            senderNodeID: UUID(),
            recipientNodeID: pair.bobID
        )
        let frame = try Direct.Sealer(key: send).seal(Data("hello".utf8))
        #expect(throws: Direct.DirectCryptoError.openFailed) { try Direct.Opener(key: impostor).open(frame) }
    }

    @Test("replays are rejected, reordering inside the window is accepted")
    func replayWindow() throws {
        let (sealer, opener) = try Pair().link()
        let frames = try (0..<2000).map { try sealer.seal(Data([UInt8($0 % 256)])) }

        #expect(try opener.open(frames[1999]) == Data([UInt8(1999 % 256)]))
        #expect(throws: Direct.DirectCryptoError.replayed) { try opener.open(frames[1999]) }
        #expect(try opener.open(frames[1990]) == Data([UInt8(1990 % 256)]))
        #expect(throws: Direct.DirectCryptoError.replayed) { try opener.open(frames[1990]) }
        #expect(throws: Direct.DirectCryptoError.replayed) { try opener.open(frames[0]) }
        #expect(try opener.open(frames[1000]) == Data([UInt8(1000 % 256)]))
    }

    @Test("a rejected frame never advances the replay window")
    func tamperingDoesNotAdvanceWindow() throws {
        let (sealer, opener) = try Pair().link()
        let first = try sealer.seal(Data("one".utf8))
        var forged = try sealer.seal(Data("two".utf8))
        forged.replaceSubrange(0..<8, with: Data(repeating: 0xFF, count: 8))
        forged[forged.count - 1] ^= 0x01

        #expect(throws: Direct.DirectCryptoError.openFailed) { try opener.open(forged) }
        #expect(try opener.open(first) == Data("one".utf8))
        #expect(throws: Direct.DirectCryptoError.malformedFrame) { try opener.open(Data([0x00, 0x01])) }
    }

    @Test("challenge echoes compare exactly")
    func challengeConfirmation() {
        let challenge = Direct.makeChallenge()
        #expect(challenge.count == Direct.challengeLength)
        #expect(Direct.confirms(echo: challenge, challenge: challenge))
        #expect(!Direct.confirms(echo: Direct.makeChallenge(), challenge: challenge))
        #expect(!Direct.confirms(echo: challenge.prefix(8), challenge: challenge))
    }

    @Test("both sides derive the same pair topic and room key, and blob keys differ per stream")
    func pairDerivations() throws {
        let pair = Pair()
        let aliceTopic = Direct.pairTopic(
            localNodeID: pair.aliceID,
            localPublicKey: pair.alicePublic,
            remoteNodeID: pair.bobID,
            remotePublicKey: pair.bobPublic
        )
        let bobTopic = Direct.pairTopic(
            localNodeID: pair.bobID,
            localPublicKey: pair.bobPublic,
            remoteNodeID: pair.aliceID,
            remotePublicKey: pair.alicePublic
        )
        #expect(aliceTopic == bobTopic)
        #expect(aliceTopic.count == 32)

        let aliceRoom = Direct.pairRoomKey(
            localNodeID: pair.aliceID,
            localPublicKey: pair.alicePublic,
            remoteNodeID: pair.bobID,
            remotePublicKey: pair.bobPublic
        )
        let bobRoom = Direct.pairRoomKey(
            localNodeID: pair.bobID,
            localPublicKey: pair.bobPublic,
            remoteNodeID: pair.aliceID,
            remotePublicKey: pair.alicePublic
        )
        #expect(aliceRoom == bobRoom)
        #expect(aliceRoom.withUnsafeBytes { Data($0) } != aliceTopic)

        let link = SymmetricKey(size: .bits256)
        #expect(Direct.blobKey(linkKey: link, streamID: 1) != Direct.blobKey(linkKey: link, streamID: 2))
    }

    @Test("both sides derive the same endpoint seed for each owner, and it moves with owner and epoch")
    func endpointSeeds() throws {
        let pair = Pair()
        let aliceAsSeenByAlice = try Direct.endpointSeed(
            localPrivateKey: pair.alice,
            remotePublicKey: pair.bobPublic,
            ownerNodeID: pair.aliceID,
            otherNodeID: pair.bobID,
            epoch: 7
        )
        let aliceAsSeenByBob = try Direct.endpointSeed(
            localPrivateKey: pair.bob,
            remotePublicKey: pair.alicePublic,
            ownerNodeID: pair.aliceID,
            otherNodeID: pair.bobID,
            epoch: 7
        )
        let bobsOwn = try Direct.endpointSeed(
            localPrivateKey: pair.bob,
            remotePublicKey: pair.alicePublic,
            ownerNodeID: pair.bobID,
            otherNodeID: pair.aliceID,
            epoch: 7
        )
        let nextEpoch = try Direct.endpointSeed(
            localPrivateKey: pair.alice,
            remotePublicKey: pair.bobPublic,
            ownerNodeID: pair.aliceID,
            otherNodeID: pair.bobID,
            epoch: 8
        )
        #expect(aliceAsSeenByAlice.count == 32)
        #expect(aliceAsSeenByAlice == aliceAsSeenByBob)
        #expect(aliceAsSeenByAlice != bobsOwn)
        #expect(aliceAsSeenByAlice != nextEpoch)
    }

    @Test("an epoch boundary keeps both epochs for the grace window on each side")
    func epochGrace() {
        let day: Duration = .seconds(86_400)
        let grace: Duration = .seconds(7_200)
        let epoch: Double = 20_000
        func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: epoch * 86_400 + seconds) }
        #expect(Direct.epochs(at: at(43_200), length: day, grace: grace) == [20_000])
        #expect(Direct.epochs(at: at(60), length: day, grace: grace) == [20_000, 19_999])
        #expect(Direct.epochs(at: at(7_199), length: day, grace: grace) == [20_000, 19_999])
        #expect(Direct.epochs(at: at(7_201), length: day, grace: grace) == [20_000])
        #expect(Direct.epochs(at: at(86_340), length: day, grace: grace) == [20_000, 20_001])
    }
}
