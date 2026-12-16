import Foundation

public struct KeepTalkingEncryptedNodeStatusEnvelope: KeepTalkingAsymmetricEncryptedEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .encryptedNodeStatus }

    public let payload: KeepTalkingAsymmetricCipherEnvelope

    public init(_ payload: KeepTalkingAsymmetricCipherEnvelope) {
        self.payload = payload
    }
}
