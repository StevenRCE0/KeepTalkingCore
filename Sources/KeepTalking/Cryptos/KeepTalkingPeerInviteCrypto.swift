#if canImport(IrohLib)
import Crypto
import Foundation

struct KeepTalkingPeerInviteHello: Codable, Sendable, Equatable {
    let nodeID: UUID
    let publicKey: Data
}

enum KeepTalkingPeerInviteCrypto {
    enum InviteError: LocalizedError {
        case malformedFrame
        case wrongNode

        var errorDescription: String? {
            switch self {
                case .malformedFrame: return "The invite frame is malformed."
                case .wrongNode: return "The invite was answered by a node it wasn't made for."
            }
        }
    }

    enum Direction: String {
        case hello
        case welcome
    }

    static func key(for invite: UUID, secret: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret),
            salt: Data("KTDirectInvite/v1".utf8),
            info: invite.rfc4122Bytes,
            outputByteCount: 32
        )
    }

    static func seal(_ hello: KeepTalkingPeerInviteHello, _ direction: Direction, invite: UUID, secret: Data) throws
        -> Data
    {
        let sealed = try AES.GCM.seal(
            try JSONEncoder().encode(hello),
            using: key(for: invite, secret: secret),
            authenticating: aad(direction, invite: invite)
        )
        guard let combined = sealed.combined else { throw InviteError.malformedFrame }
        return direction == .hello ? invite.rfc4122Bytes + combined : combined
    }

    static func inviteID(of helloFrame: Data) -> UUID? {
        guard helloFrame.count > 16 else { return nil }
        return UUID(rfc4122Bytes: Data(helloFrame.prefix(16)))
    }

    static func open(
        _ frame: Data,
        _ direction: Direction,
        invite: UUID,
        secret: Data
    ) throws -> KeepTalkingPeerInviteHello {
        let body = direction == .hello ? frame.dropFirst(16) : frame[...]
        let opened = try AES.GCM.open(
            try AES.GCM.SealedBox(combined: body),
            using: key(for: invite, secret: secret),
            authenticating: aad(direction, invite: invite)
        )
        let hello = try JSONDecoder().decode(KeepTalkingPeerInviteHello.self, from: opened)
        guard (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.publicKey)) != nil else {
            throw InviteError.malformedFrame
        }
        return hello
    }

    private static func aad(_ direction: Direction, invite: UUID) -> Data {
        Data("kt-direct-invite-v1/\(direction.rawValue)".utf8) + invite.rfc4122Bytes
    }
}
#endif
