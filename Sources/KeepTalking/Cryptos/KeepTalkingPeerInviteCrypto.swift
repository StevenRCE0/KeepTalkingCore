#if canImport(IrohLib)
import Crypto
import Foundation

struct KeepTalkingPeerInviteHello: Codable, Sendable, Equatable {
    let nodeID: UUID
    let publicKey: Data
    var name: String? = nil

    func isSameClaimant(as other: KeepTalkingPeerInviteHello) -> Bool {
        nodeID == other.nodeID && publicKey == other.publicKey
    }
}

/// Without a public key or a refusal, the inviter hasn't confirmed yet.
struct KeepTalkingPeerInviteReply: Codable, Sendable, Equatable {
    enum Refusal: String, Codable, Sendable {
        case declined
        case alreadyTrusted
    }

    let nodeID: UUID
    var publicKey: Data? = nil
    var name: String? = nil
    var refusal: Refusal? = nil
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

    static func seal(_ payload: some Encodable, _ direction: Direction, invite: UUID, secret: Data) throws -> Data {
        let sealed = try AES.GCM.seal(
            try JSONEncoder().encode(payload),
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

    static func openHello(_ frame: Data, invite: UUID, secret: Data) throws -> KeepTalkingPeerInviteHello {
        let hello = try open(
            KeepTalkingPeerInviteHello.self, frame.dropFirst(16), .hello, invite: invite, secret: secret)
        try requirePublicKey(hello.publicKey)

        return hello
    }

    static func openReply(_ frame: Data, invite: UUID, secret: Data) throws -> KeepTalkingPeerInviteReply {
        let reply = try open(KeepTalkingPeerInviteReply.self, frame, .welcome, invite: invite, secret: secret)
        if let publicKey = reply.publicKey { try requirePublicKey(publicKey) }

        return reply
    }

    private static func open<Payload: Decodable>(
        _ type: Payload.Type,
        _ body: Data,
        _ direction: Direction,
        invite: UUID,
        secret: Data
    ) throws -> Payload {
        let opened = try AES.GCM.open(
            try AES.GCM.SealedBox(combined: body),
            using: key(for: invite, secret: secret),
            authenticating: aad(direction, invite: invite)
        )

        return try JSONDecoder().decode(type, from: opened)
    }

    private static func requirePublicKey(_ publicKey: Data) throws {
        guard (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)) != nil else {
            throw InviteError.malformedFrame
        }
    }

    private static func aad(_ direction: Direction, invite: UUID) -> Data {
        Data("kt-direct-invite-v1/\(direction.rawValue)".utf8) + invite.rfc4122Bytes
    }
}
#endif
