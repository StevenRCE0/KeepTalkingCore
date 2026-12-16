import Crypto
import Foundation

/// The presence blob a node publishes for one context — to the SFU and in
/// hellos on peer links: its node UUID, its current (ephemeral) iroh
/// endpoint id and, when it runs one, its Bluetooth endpoint id, sealed with
/// the context's group secret.
///
/// Peers dial the endpoint ids found *inside* the seal, never the one the SFU
/// reports — the SFU can relay or drop presence but cannot substitute its own
/// key, which is the anti-MITM rule of the iroh transport. Whoever learns
/// from a blob also requires the sealed id to match the connection it came
/// on, so a member cannot replay someone else's blob as its own.
///
/// The Bluetooth id is announced while the SFU is still reachable, so peers
/// already know it when they fall back to Bluetooth with the SFU gone.
enum KeepTalkingIrohPresenceSeal {
    static let magic = Data("ktp3".utf8)
    private static let salt = Data("KTIrohPresence".utf8)
    private static let aad = Data("keeptalking/iroh-presence/1".utf8)

    /// A context's presence key, derived once per attachment.
    struct Key: Sendable {
        fileprivate let key: SymmetricKey

        init(contextID: UUID, secret: Data) {
            key = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: secret),
                salt: KeepTalkingIrohPresenceSeal.salt,
                info: contextID.rfc4122Bytes,
                outputByteCount: 32
            )
        }
    }

    struct Presence: Equatable, Sendable {
        let nodeID: UUID
        let endpointID: Data
        var bluetoothEndpointID: Data? = nil
        /// In the room's call, so it wants the voice. Only a hello says so;
        /// the SFU is told with LISTEN.
        var isListening = false
    }

    static func seal(
        nodeID: UUID,
        endpointID: Data,
        bluetoothEndpointID: Data? = nil,
        isListening: Bool = false,
        contextID: UUID,
        secret: Data
    ) throws -> Data {
        try seal(
            nodeID: nodeID,
            endpointID: endpointID,
            bluetoothEndpointID: bluetoothEndpointID,
            isListening: isListening,
            key: Key(contextID: contextID, secret: secret)
        )
    }

    static func seal(
        nodeID: UUID,
        endpointID: Data,
        bluetoothEndpointID: Data? = nil,
        isListening: Bool = false,
        key: Key
    ) throws -> Data {
        var plaintext = magic
        plaintext.append(nodeID.rfc4122Bytes)
        plaintext.append(isListening ? 1 : 0)
        plaintext.append(endpointID)
        if let bluetoothEndpointID { plaintext.append(bluetoothEndpointID) }
        let box = try AES.GCM.seal(plaintext, using: key.key, authenticating: aad)
        guard let combined = box.combined else {
            throw KeepTalkingFrameTransportCryptoError.encryptionFailed
        }
        return combined
    }

    /// Returns nil for blobs this context's secret does not open, or whose
    /// contents are malformed.
    static func open(_ blob: Data, contextID: UUID, secret: Data) -> Presence? {
        open(blob, key: Key(contextID: contextID, secret: secret))
    }

    static func open(_ blob: Data, key: Key) -> Presence? {
        let idLength = KeepTalkingIrohSFUFrame.endpointIDLength
        guard
            let box = try? AES.GCM.SealedBox(combined: blob),
            let plaintext = try? AES.GCM.open(box, using: key.key, authenticating: aad),
            plaintext.count >= 4
        else { return nil }
        let body = Data(plaintext.dropFirst(4))
        let base = 17 + idLength
        guard plaintext.prefix(4) == magic, body.count == base || body.count == base + idLength else { return nil }
        return Presence(
            nodeID: UUID(rfc4122Bytes: Data(body.prefix(16))),
            endpointID: Data(body.dropFirst(17).prefix(idLength)),
            bluetoothEndpointID: body.count == base + idLength ? Data(body.suffix(idLength)) : nil,
            isListening: body[body.startIndex + 16] == 1
        )
    }
}
