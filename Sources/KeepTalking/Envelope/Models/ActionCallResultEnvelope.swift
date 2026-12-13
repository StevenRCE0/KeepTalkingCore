import Foundation

extension KeepTalkingActionCallResult: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .actionCallResult }

    public var targetPeerNodeID: UUID? {
        callerNodeID
    }
}
