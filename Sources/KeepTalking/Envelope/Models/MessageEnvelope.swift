import Foundation

extension KeepTalkingContextMessage: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .message }

    public var transportContextID: UUID? {
        $context.id
    }
}
