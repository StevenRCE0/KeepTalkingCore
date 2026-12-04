import Foundation

public struct KeepTalkingEncryptedActionCallResultEnvelope: KeepTalkingAsymmetricEncryptedEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .encryptedActionCallResult }

    public let payload: KeepTalkingAsymmetricCipherEnvelope

    public init(_ payload: KeepTalkingAsymmetricCipherEnvelope) {
        self.payload = payload
    }
}

extension KeepTalkingEnvelopeHandlers {
    public mutating func onEncryptedActionCallResult(
        _ handler: @escaping @Sendable (KeepTalkingAsymmetricCipherEnvelope) -> Void
    ) {
        register(KeepTalkingEncryptedActionCallResultEnvelope.self) { envelope in
            handler(envelope.payload)
        }
    }
}

extension KeepTalkingEnvelopeAsyncHandlers {
    public mutating func onEncryptedActionCallResult(
        _ handler:
            @escaping @Sendable (KeepTalkingClientContext, KeepTalkingAsymmetricCipherEnvelope) async throws -> Void
    ) {
        register(KeepTalkingEncryptedActionCallResultEnvelope.self) { kt, envelope in
            try await handler(kt, envelope.payload)
        }
    }
}
