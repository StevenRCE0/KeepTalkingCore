import Foundation

public struct KeepTalkingEncryptedActionCatalogResultEnvelope: KeepTalkingAsymmetricEncryptedEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .encryptedActionCatalogResult }

    public let payload: KeepTalkingAsymmetricCipherEnvelope

    public init(_ payload: KeepTalkingAsymmetricCipherEnvelope) {
        self.payload = payload
    }
}

extension KeepTalkingEnvelopeHandlers {
    public mutating func onEncryptedActionCatalogResult(
        _ handler: @escaping @Sendable (KeepTalkingAsymmetricCipherEnvelope) -> Void
    ) {
        register(KeepTalkingEncryptedActionCatalogResultEnvelope.self) { envelope in
            handler(envelope.payload)
        }
    }
}

extension KeepTalkingEnvelopeAsyncHandlers {
    public mutating func onEncryptedActionCatalogResult(
        _ handler: @escaping @Sendable (KeepTalkingAsymmetricCipherEnvelope) async throws -> Void
    ) {
        register(KeepTalkingEncryptedActionCatalogResultEnvelope.self) { envelope in
            try await handler(envelope.payload)
        }
    }
}
