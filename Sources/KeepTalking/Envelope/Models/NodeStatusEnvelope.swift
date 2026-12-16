import Foundation

extension KeepTalkingNodeStatus: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .nodeStatus }
    public var transportContextID: UUID? { contextID }
}
