import Crypto
import Foundation
import NIOConcurrencyHelpers

enum KeepTalkingDirectCrypto {
    enum DirectCryptoError: Error, Equatable {
        case invalidPublicKey
        case malformedFrame
        case openFailed
        case replayed
    }

    static let protocolVersion: UInt8 = 1
    static let publicKeyLength = 32
    static let challengeLength = 16
    static let counterLength = 8
    static let replayWindowSize: UInt64 = 1024

    private static let transcriptLabel = Data("kt-direct-v1".utf8)
    private static let sealSalt = Data("KTDirectSeal/v1".utf8)
    private static let blobSalt = Data("KTDirectBlob/v1".utf8)
    private static let topicSalt = Data("KTDirectTopic/v1".utf8)
    private static let roomSalt = Data("KTDirectRoom/v1".utf8)
    private static let endpointSalt = Data("KTDirectEndpoint/v1".utf8)

    static func makeEphemeral() -> Curve25519.KeyAgreement.PrivateKey {
        Curve25519.KeyAgreement.PrivateKey()
    }

    static func sendKey(
        ephemeral: Curve25519.KeyAgreement.PrivateKey,
        recipientPublicKey: Data,
        senderNodeID: UUID,
        recipientNodeID: UUID
    ) throws -> SymmetricKey {
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: publicKey(recipientPublicKey))

        return linkKey(
            shared: shared,
            senderNodeID: senderNodeID,
            recipientNodeID: recipientNodeID,
            ephemeralPublicKey: Data(ephemeral.publicKey.rawRepresentation),
            recipientPublicKey: recipientPublicKey
        )
    }

    static func receiveKey(
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        senderEphemeralPublicKey: Data,
        senderNodeID: UUID,
        recipientNodeID: UUID
    ) throws -> SymmetricKey {
        let shared = try localPrivateKey.sharedSecretFromKeyAgreement(
            with: publicKey(senderEphemeralPublicKey)
        )

        return linkKey(
            shared: shared,
            senderNodeID: senderNodeID,
            recipientNodeID: recipientNodeID,
            ephemeralPublicKey: senderEphemeralPublicKey,
            recipientPublicKey: Data(localPrivateKey.publicKey.rawRepresentation)
        )
    }

    static func blobKey(linkKey: SymmetricKey, streamID: UInt64) -> SymmetricKey {
        var info = Data("blob".utf8)
        info.appendBigEndian(streamID)

        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: linkKey,
            salt: blobSalt,
            info: info,
            outputByteCount: 32
        )
    }

    static func endpointSeed(
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        remotePublicKey: Data,
        ownerNodeID: UUID,
        otherNodeID: UUID,
        epoch: UInt64
    ) throws -> Data {
        let shared = try localPrivateKey.sharedSecretFromKeyAgreement(with: publicKey(remotePublicKey))
        var info = Data("endpoint".utf8)
        info.append(ownerNodeID.rfc4122Bytes)
        info.append(otherNodeID.rfc4122Bytes)
        info.appendBigEndian(epoch)

        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: endpointSalt,
            sharedInfo: info,
            outputByteCount: 32
        ).withUnsafeBytes { Data($0) }
    }

    static func epochs(at date: Date, length: Duration, grace: Duration) -> [UInt64] {
        let span = seconds(length)
        let window = min(seconds(grace), span / 2)
        let elapsed = max(date.timeIntervalSince1970, 0)
        let current = UInt64(elapsed / span)
        let offset = elapsed - Double(current) * span
        var epochs = [current]
        if offset < window, current > 0 { epochs.append(current - 1) }
        if span - offset < window { epochs.append(current + 1) }

        return epochs
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components

        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    static func makeChallenge() -> Data {
        Data(SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) })
    }

    static func confirms(echo: Data, challenge: Data) -> Bool {
        guard echo.count == challengeLength, challenge.count == challengeLength else { return false }

        return zip(echo, challenge).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func pairTopic(
        localNodeID: UUID,
        localPublicKey: Data,
        remoteNodeID: UUID,
        remotePublicKey: Data
    ) -> Data {
        pairKey(
            salt: topicSalt,
            localNodeID: localNodeID,
            localPublicKey: localPublicKey,
            remoteNodeID: remoteNodeID,
            remotePublicKey: remotePublicKey
        ).withUnsafeBytes { Data($0) }
    }

    static func pairRoomKey(
        localNodeID: UUID,
        localPublicKey: Data,
        remoteNodeID: UUID,
        remotePublicKey: Data
    ) -> SymmetricKey {
        pairKey(
            salt: roomSalt,
            localNodeID: localNodeID,
            localPublicKey: localPublicKey,
            remoteNodeID: remoteNodeID,
            remotePublicKey: remotePublicKey
        )
    }

    final class Sealer: Sendable {
        private let key: SymmetricKey
        private let counter: NIOLockedValueBox<UInt64>

        init(key: SymmetricKey, startingAt first: UInt64 = 0) {
            self.key = key
            counter = NIOLockedValueBox(first)
        }

        func seal(_ plaintext: Data, authenticating aad: Data = Data()) throws -> Data {
            let sequence = counter.withLockedValue { counter in
                defer { counter += 1 }

                return counter
            }
            let sealed = try AES.GCM.seal(
                plaintext,
                using: key,
                nonce: try KeepTalkingDirectCrypto.nonce(sequence),
                authenticating: aad
            )
            var frame = Data(capacity: KeepTalkingDirectCrypto.counterLength + sealed.ciphertext.count + 16)
            frame.appendBigEndian(sequence)
            frame.append(sealed.ciphertext)
            frame.append(sealed.tag)

            return frame
        }
    }

    final class Opener: Sendable {
        private struct Window {
            var highest: UInt64?
            var seen = [UInt64](repeating: 0, count: Int(KeepTalkingDirectCrypto.replayWindowSize / 64))

            func accepts(_ sequence: UInt64) -> Bool {
                guard let highest else { return true }
                if sequence > highest { return true }
                let distance = highest - sequence
                guard distance < KeepTalkingDirectCrypto.replayWindowSize else { return false }

                return seen[Int(sequence / 64) % seen.count] & (1 << (sequence % 64)) == 0
            }

            mutating func record(_ sequence: UInt64) {
                if let highest, sequence <= highest {
                    seen[Int(sequence / 64) % seen.count] |= 1 << (sequence % 64)
                    return
                }
                let start = highest.map { $0 + 1 } ?? sequence
                if sequence - start >= KeepTalkingDirectCrypto.replayWindowSize {
                    seen = [UInt64](repeating: 0, count: seen.count)
                } else {
                    for cleared in start...sequence {
                        seen[Int(cleared / 64) % seen.count] &= ~(1 << (cleared % 64))
                    }
                }
                seen[Int(sequence / 64) % seen.count] |= 1 << (sequence % 64)
                highest = sequence
            }
        }

        private let key: SymmetricKey
        private let window = NIOLockedValueBox(Window())

        init(key: SymmetricKey) {
            self.key = key
        }

        func open(_ frame: Data, authenticating aad: Data = Data()) throws -> Data {
            guard frame.count >= KeepTalkingDirectCrypto.counterLength + 16 else {
                throw DirectCryptoError.malformedFrame
            }
            let bytes = Data(frame)
            let sequence = bytes.readBigEndianUInt64(at: bytes.startIndex)
            guard window.withLockedValue({ $0.accepts(sequence) }) else {
                throw DirectCryptoError.replayed
            }
            let body = bytes.dropFirst(KeepTalkingDirectCrypto.counterLength)
            let plaintext: Data
            do {
                let box = try AES.GCM.SealedBox(
                    nonce: try KeepTalkingDirectCrypto.nonce(sequence),
                    ciphertext: body.dropLast(16),
                    tag: body.suffix(16)
                )
                plaintext = try AES.GCM.open(box, using: key, authenticating: aad)
            } catch {
                throw DirectCryptoError.openFailed
            }
            try window.withLockedValue { window in
                guard window.accepts(sequence) else { throw DirectCryptoError.replayed }
                window.record(sequence)
            }

            return plaintext
        }
    }

    private static func publicKey(_ bytes: Data) throws -> Curve25519.KeyAgreement.PublicKey {
        guard bytes.count == publicKeyLength,
            let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: bytes)
        else {
            throw DirectCryptoError.invalidPublicKey
        }

        return key
    }

    private static func linkKey(
        shared: SharedSecret,
        senderNodeID: UUID,
        recipientNodeID: UUID,
        ephemeralPublicKey: Data,
        recipientPublicKey: Data
    ) -> SymmetricKey {
        var transcript = transcriptLabel
        transcript.append(senderNodeID.rfc4122Bytes)
        transcript.append(recipientNodeID.rfc4122Bytes)
        transcript.append(ephemeralPublicKey)
        transcript.append(recipientPublicKey)

        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: sealSalt,
            sharedInfo: transcript,
            outputByteCount: 32
        )
    }

    private static func pairKey(
        salt: Data,
        localNodeID: UUID,
        localPublicKey: Data,
        remoteNodeID: UUID,
        remotePublicKey: Data
    ) -> SymmetricKey {
        let local = localNodeID.rfc4122Bytes
        let remote = remoteNodeID.rfc4122Bytes
        let localFirst = local.lexicographicallyPrecedes(remote)
        let keys = localFirst ? localPublicKey + remotePublicKey : remotePublicKey + localPublicKey
        let nodes = localFirst ? local + remote : remote + local

        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: keys),
            salt: salt,
            info: nodes,
            outputByteCount: 32
        )
    }

    fileprivate static func nonce(_ sequence: UInt64) throws -> AES.GCM.Nonce {
        var bytes = Data(repeating: 0, count: 4)
        bytes.appendBigEndian(sequence)

        return try AES.GCM.Nonce(data: bytes)
    }
}
