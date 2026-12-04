import Foundation

public struct KeepTalkingEncryptedActionCatalogRequestEnvelope: KeepTalkingAsymmetricEncryptedEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .encryptedActionCatalogRequest }

    public let payload: KeepTalkingAsymmetricCipherEnvelope

    public init(_ payload: KeepTalkingAsymmetricCipherEnvelope) {
        self.payload = payload
    }
}

extension KeepTalkingEnvelopeHandlers {
    public mutating func onEncryptedActionCatalogRequest(
        _ handler: @escaping @Sendable (KeepTalkingAsymmetricCipherEnvelope) -> Void
    ) {
        register(KeepTalkingEncryptedActionCatalogRequestEnvelope.self) { envelope in
            handler(envelope.payload)
        }
    }
}

extension KeepTalkingEnvelopeAsyncHandlers {
    public mutating func onEncryptedActionCatalogRequest(
        _ handler:
            @escaping @Sendable (KeepTalkingClientContext, KeepTalkingAsymmetricCipherEnvelope) async throws -> Void
    ) {
        register(KeepTalkingEncryptedActionCatalogRequestEnvelope.self) { kt, envelope in
            try await handler(kt, envelope.payload)
        }
    }
}
