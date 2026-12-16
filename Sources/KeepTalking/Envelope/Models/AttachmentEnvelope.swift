import Foundation

extension KeepTalkingContextAttachmentDTO: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .attachment }

    public var transportContextID: UUID? {
        contextID
    }
}
