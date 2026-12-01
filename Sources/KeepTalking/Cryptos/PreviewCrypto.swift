import Crypto
import Foundation

public enum KeepTalkingPreviewCryptoError: Error, Sendable {
    case emptySecret
    case invalidKeySize
    case encryptionFailed
    case invalidCiphertext
}

public enum KeepTalkingPreviewCrypto {
    public static let legacyEncryptedPayloadPrefix = "ktenc:v1:"
    public static let encryptedPayloadPrefix = "ktenc:v2:"

    private static let hkdfSalt = Data("KTPreviewEncryptionKey".utf8)
    private static let validLegacyKeyByteCounts: Set<Int> = [16, 24, 32]

    public static func encryptString(_ content: String, secret: Data) throws
        -> String
    {
        guard !secret.isEmpty else {
            throw KeepTalkingPreviewCryptoError.emptySecret
        }
        let key = deriveKey(from: secret)
        let plaintext = Data(content.utf8)
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else {
            throw KeepTalkingPreviewCryptoError.encryptionFailed
        }
        return encryptedPayloadPrefix + combined.base64EncodedString()
    }

    public static func decryptStringIfNeeded(_ content: String, secret: Data) throws
        -> String
    {
        let payload: String
        let key: SymmetricKey

        if content.hasPrefix(encryptedPayloadPrefix) {
            guard !secret.isEmpty else {
                throw KeepTalkingPreviewCryptoError.emptySecret
            }
            payload = String(content.dropFirst(encryptedPayloadPrefix.count))
            key = deriveKey(from: secret)
        } else if content.hasPrefix(legacyEncryptedPayloadPrefix) {
            guard !secret.isEmpty else {
                throw KeepTalkingPreviewCryptoError.emptySecret
            }
            guard validLegacyKeyByteCounts.contains(secret.count) else {
                throw KeepTalkingPreviewCryptoError.invalidKeySize
            }
            payload = String(content.dropFirst(legacyEncryptedPayloadPrefix.count))
            key = SymmetricKey(data: secret)
        } else {
            return content
        }

        guard let combined = Data(base64Encoded: payload) else {
            throw KeepTalkingPreviewCryptoError.invalidCiphertext
        }

        let sealed = try AES.GCM.SealedBox(combined: combined)
        let decrypted = try AES.GCM.open(sealed, using: key)
        guard let string = String(data: decrypted, encoding: .utf8) else {
            throw KeepTalkingPreviewCryptoError.invalidCiphertext
        }
        return string
    }

    private static func deriveKey(from secret: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret),
            salt: hkdfSalt,
            outputByteCount: 32
        )
    }
}
