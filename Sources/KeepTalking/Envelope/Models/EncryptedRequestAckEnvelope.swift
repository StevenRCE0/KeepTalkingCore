import Foundation

public struct KeepTalkingEncryptedRequestAckEnvelope: KeepTalkingAsymmetricEncryptedEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .encryptedRequestAck }

    public let payload: KeepTalkingAsymmetricCipherEnvelope

    public init(_ payload: KeepTalkingAsymmetricCipherEnvelope) {
        self.payload = payload
    }
}

extension KeepTalkingEnvelopeHandlers {
    public mutating func onEncryptedRequestAck(
        _ handler: @escaping @Sendable (KeepTalkingAsymmetricCipherEnvelope) -> Void
    ) {
        register(KeepTalkingEncryptedRequestAckEnvelope.self) { envelope in
            handler(envelope.payload)
        }
    }
}

extension KeepTalkingEnvelopeAsyncHandlers {
    public mutating func onEncryptedRequestAck(
        _ handler:
            @escaping @Sendable (KeepTalkingClientContext, KeepTalkingAsymmetricCipherEnvelope) async throws -> Void
    ) {
        register(KeepTalkingEncryptedRequestAckEnvelope.self) { kt, envelope in
            try await handler(kt, envelope.payload)
        }
    }
}
