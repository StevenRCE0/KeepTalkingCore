import Foundation

extension KeepTalkingContextSyncEnvelope: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .contextSync }

    public var transportContextID: UUID? {
        contextID
    }
}
