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
