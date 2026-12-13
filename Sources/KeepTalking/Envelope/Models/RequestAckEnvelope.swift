import Foundation

extension KeepTalkingRequestAck: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .requestAck }

    public var targetPeerNodeID: UUID? {
        callerNodeID
    }
}
