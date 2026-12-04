import Crypto
import Foundation
import Testing

@testable import KeepTalkingSDK

struct CryptoTests {
    @Test("KeepTalkingPreviewCrypto uses ktenc:v2 HKDF, fails closed, and decodes v1")
    func previewCryptoRoundTripAndValidation() throws {
        let secret = Data("non-aes-sized-secret".utf8)
        let ciphertext = try KeepTalkingPreviewCrypto.encryptString("hello-preview", secret: secret)
        #expect(ciphertext.hasPrefix(KeepTalkingPreviewCrypto.encryptedPayloadPrefix))
        #expect(try KeepTalkingPreviewCrypto.decryptStringIfNeeded(ciphertext, secret: secret) == "hello-preview")

        #expect(throws: KeepTalkingPreviewCryptoError.emptySecret) {
            _ = try KeepTalkingPreviewCrypto.encryptString("hello", secret: Data())
        }
        #expect(throws: KeepTalkingPreviewCryptoError.invalidCiphertext) {
            _ = try KeepTalkingPreviewCrypto.decryptStringIfNeeded(
                KeepTalkingPreviewCrypto.encryptedPayloadPrefix + "not!valid!base64",
                secret: secret
            )
        }

        let legacyKeyBytes = Data((0..<32).map { UInt8($0) })
        let legacySealed = try AES.GCM.seal(
            Data("legacy-secret-text".utf8),
            using: SymmetricKey(data: legacyKeyBytes)
        )
        let legacyCombined = try #require(legacySealed.combined)
        let legacyPayload =
            KeepTalkingPreviewCrypto.legacyEncryptedPayloadPrefix
            + legacyCombined.base64EncodedString()

        #expect(
            try KeepTalkingPreviewCrypto.decryptStringIfNeeded(legacyPayload, secret: legacyKeyBytes)
                == "legacy-secret-text"
        )
        #expect(throws: KeepTalkingPreviewCryptoError.invalidKeySize) {
            _ = try KeepTalkingPreviewCrypto.decryptStringIfNeeded(
                legacyPayload,
                secret: Data("short".utf8)
            )
        }
    }

    @Test("FrameTransportCrypto supports empty voice plaintext and throws on invalid nonce")
    func voiceFrameCryptoEdgeCases() throws {
        let secret = Data(repeating: 7, count: 32)
        let sessionID = UUID()

        #expect(throws: KeepTalkingFrameTransportCryptoError.self) {
            try KeepTalkingFrameTransportCrypto.sealVoiceFrame(
                secret: secret,
                sessionID: sessionID,
                nonce12: Data([1, 2, 3]),
                plaintext: Data("hi".utf8)
            )
        }

        let nonce = Data(repeating: 1, count: KeepTalkingFrameTransportCrypto.voiceNonceSize)
        let sealedEmpty = try KeepTalkingFrameTransportCrypto.sealVoiceFrame(
            secret: secret,
            sessionID: sessionID,
            nonce12: nonce,
            plaintext: Data()
        )
        let opened = try KeepTalkingFrameTransportCrypto.openVoiceFrame(
            secret: secret,
            sessionID: sessionID,
            data: sealedEmpty
        )
        #expect(opened.isEmpty)
    }
}
