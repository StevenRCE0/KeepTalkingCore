import Foundation

extension KeepTalkingActionCallRequest: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .actionCallRequest }

    public var targetPeerNodeID: UUID? {
        targetNodeID
    }
}
