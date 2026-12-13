import Crypto
import Foundation
import NIOConcurrencyHelpers

final class KeepTalkingIrohDirectSession: Sendable {
    typealias Lane = KeepTalkingEnvelopeDelivery.Lane
    typealias Frame = KeepTalkingIrohDirectFrame

    enum SessionError: Error, Equatable {
        case versionMismatch(UInt8)
        case senderMismatch
        case ephemeralChanged
        case malformed
        case cannotOpen
        case wrongConfirm
        case untrusted
    }

    enum Outcome: Equatable {
        case none
        case reply(Data)
        case trusted
        case envelope(Data)
    }

    let localNodeID: UUID
    let remoteNodeID: UUID
    private let localPrivateKey: Curve25519.KeyAgreement.PrivateKey
    private let ephemeralPublicKey: Data
    private let sealer: KeepTalkingDirectCrypto.Sealer
    private let challenge: Data
    private let state = NIOLockedValueBox(State())

    private struct State {
        var opener: KeepTalkingDirectCrypto.Opener?
        var peerEphemeral: Data?
        var trusted = false
        var closed = false
        var waiters: [CheckedContinuation<Bool, Never>] = []
    }

    init(
        localNodeID: UUID,
        remoteNodeID: UUID,
        remotePublicKey: Data,
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey
    ) throws {
        let ephemeral = KeepTalkingDirectCrypto.makeEphemeral()
        self.localNodeID = localNodeID
        self.remoteNodeID = remoteNodeID
        self.localPrivateKey = localPrivateKey
        ephemeralPublicKey = Data(ephemeral.publicKey.rawRepresentation)
        sealer = .init(
            key: try KeepTalkingDirectCrypto.sendKey(
                ephemeral: ephemeral,
                recipientPublicKey: remotePublicKey,
                senderNodeID: localNodeID,
                recipientNodeID: remoteNodeID
            )
        )
        challenge = KeepTalkingDirectCrypto.makeChallenge()
    }

    var isTrusted: Bool { state.withLockedValue { $0.trusted } }

    func streamHeader(lane: Lane) -> Data {
        var header = Data([
            KeepTalkingIrohPeerFrame.StreamType.lane(lane).preamble, KeepTalkingDirectCrypto.protocolVersion,
        ])
        header.append(localNodeID.rfc4122Bytes)
        header.append(ephemeralPublicKey)

        return header
    }

    func helloFrame() throws -> Data {
        try sealedFrame(.hello, challenge)
    }

    func confirmFrame(echo: Data) throws -> Data {
        try sealedFrame(.confirm, echo)
    }

    func envelopeFrame(_ payload: Data) throws -> Data {
        try sealedFrame(.envelope, payload)
    }

    func acceptHeader(_ header: Data, allowRekey: Bool = false) throws -> Lane {
        let bytes = Data(header)
        guard bytes.count == Frame.streamHeaderLength,
            case .lane(let lane)? = KeepTalkingIrohPeerFrame.StreamType(preamble: bytes[0])
        else {
            throw SessionError.malformed
        }
        guard bytes[1] == KeepTalkingDirectCrypto.protocolVersion else {
            throw SessionError.versionMismatch(bytes[1])
        }
        guard UUID(rfc4122Bytes: Data(bytes[2..<18])) == remoteNodeID else { throw SessionError.senderMismatch }
        let ephemeral = Data(bytes[18..<Frame.streamHeaderLength])
        try state.withLockedValue { state in
            if let existing = state.peerEphemeral {
                if existing == ephemeral { return }
                guard allowRekey else { throw SessionError.ephemeralChanged }
            }
            let key: SymmetricKey
            do {
                key = try KeepTalkingDirectCrypto.receiveKey(
                    localPrivateKey: localPrivateKey,
                    senderEphemeralPublicKey: ephemeral,
                    senderNodeID: remoteNodeID,
                    recipientNodeID: localNodeID
                )
            } catch {
                throw SessionError.malformed
            }
            if state.peerEphemeral != nil { state.trusted = false }
            state.opener = .init(key: key)
            state.peerEphemeral = ephemeral
        }

        return lane
    }

    func receive(_ frame: Data) throws -> Outcome {
        let bytes = Data(frame)
        guard let first = bytes.first, let kind = Frame.Kind(rawValue: first),
            let opener = state.withLockedValue({ $0.opener })
        else { throw SessionError.malformed }
        let plaintext: Data
        do {
            plaintext = try opener.open(Data(bytes.dropFirst()), authenticating: kind.associatedData)
        } catch KeepTalkingDirectCrypto.DirectCryptoError.replayed {
            return .none
        } catch KeepTalkingDirectCrypto.DirectCryptoError.malformedFrame {
            throw SessionError.malformed
        } catch {
            throw SessionError.cannotOpen
        }
        switch kind {
            case .hello:
                guard plaintext.count == KeepTalkingDirectCrypto.challengeLength else { throw SessionError.malformed }

                return .reply(try confirmFrame(echo: plaintext))
            case .confirm:
                guard KeepTalkingDirectCrypto.confirms(echo: plaintext, challenge: challenge) else {
                    throw SessionError.wrongConfirm
                }
                let waiters = state.withLockedValue { state -> [CheckedContinuation<Bool, Never>]? in
                    guard !state.trusted, !state.closed else { return nil }
                    state.trusted = true
                    defer { state.waiters = [] }

                    return state.waiters
                }
                guard let waiters else { return .none }
                waiters.forEach { $0.resume(returning: true) }

                return .trusted
            case .envelope:
                return .envelope(plaintext)
        }
    }

    func waitUntilTrusted() async -> Bool {
        await withCheckedContinuation { continuation in
            let settled = state.withLockedValue { state -> Bool? in
                if state.trusted { return true }
                if state.closed { return false }
                state.waiters.append(continuation)

                return nil
            }
            if let settled { continuation.resume(returning: settled) }
        }
    }

    func close() {
        let waiters = state.withLockedValue { state -> [CheckedContinuation<Bool, Never>] in
            state.closed = true
            defer { state.waiters = [] }

            return state.waiters
        }
        waiters.forEach { $0.resume(returning: false) }
    }

    private func sealedFrame(_ kind: Frame.Kind, _ plaintext: Data) throws -> Data {
        Frame.encode(kind, try sealer.seal(plaintext, authenticating: kind.associatedData))
    }
}
