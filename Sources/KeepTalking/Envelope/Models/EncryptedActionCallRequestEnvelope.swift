import Foundation

public struct KeepTalkingEncryptedActionCallRequestEnvelope: KeepTalkingAsymmetricEncryptedEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .encryptedActionCallRequest }

    public let payload: KeepTalkingAsymmetricCipherEnvelope

    public init(_ payload: KeepTalkingAsymmetricCipherEnvelope) {
        self.payload = payload
    }
}

extension KeepTalkingEnvelopeHandlers {
    public mutating func onEncryptedActionCallRequest(
        _ handler: @escaping @Sendable (KeepTalkingAsymmetricCipherEnvelope) -> Void
    ) {
        register(KeepTalkingEncryptedActionCallRequestEnvelope.self) { envelope in
            handler(envelope.payload)
        }
    }
}

extension KeepTalkingEnvelopeAsyncHandlers {
    public mutating func onEncryptedActionCallRequest(
        _ handler:
            @escaping @Sendable (KeepTalkingClientContext, KeepTalkingAsymmetricCipherEnvelope) async throws -> Void
    ) {
        register(KeepTalkingEncryptedActionCallRequestEnvelope.self) { kt, envelope in
            try await handler(kt, envelope.payload)
        }
    }
}
