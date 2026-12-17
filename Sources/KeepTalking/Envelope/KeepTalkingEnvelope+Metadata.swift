import Foundation

extension KeepTalkingEnvelope {
    public var message: KeepTalkingContextMessage? {
        self as? KeepTalkingContextMessage
    }

    public var attachment: KeepTalkingContextAttachmentDTO? {
        self as? KeepTalkingContextAttachmentDTO
    }

    public var contextSync: KeepTalkingContextSyncEnvelope? {
        self as? KeepTalkingContextSyncEnvelope
    }
}
