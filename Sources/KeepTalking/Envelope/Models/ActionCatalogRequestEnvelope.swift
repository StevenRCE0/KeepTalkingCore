import Foundation

extension KeepTalkingActionCatalogRequest: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .actionCatalogRequest }

    public var targetPeerNodeID: UUID? {
        targetNodeID
    }
}
