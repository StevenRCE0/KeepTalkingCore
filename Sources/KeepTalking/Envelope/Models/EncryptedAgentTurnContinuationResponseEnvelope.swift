import Foundation

public struct KeepTalkingEncryptedAgentTurnContinuationResponseEnvelope:
    KeepTalkingAsymmetricEncryptedEnvelope
{
    public static var kind: KeepTalkingEnvelopeKind { .encryptedAgentTurnContinuationResponse }

    public let payload: KeepTalkingAsymmetricCipherEnvelope

    public init(_ payload: KeepTalkingAsymmetricCipherEnvelope) {
        self.payload = payload
    }
}

extension KeepTalkingEnvelopeAsyncHandlers {
    public mutating func onEncryptedAgentTurnContinuationResponse(
        _ handler: @escaping @Sendable (KeepTalkingAsymmetricCipherEnvelope) async throws -> Void
    ) {
        register(KeepTalkingEncryptedAgentTurnContinuationResponseEnvelope.self) { envelope in
            try await handler(envelope.payload)
        }
    }
}
