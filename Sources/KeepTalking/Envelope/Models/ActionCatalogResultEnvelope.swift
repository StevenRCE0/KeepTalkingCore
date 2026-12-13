import Foundation

extension KeepTalkingActionCatalogResult: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .actionCatalogResult }

    public var targetPeerNodeID: UUID? {
        callerNodeID
    }
}
