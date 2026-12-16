import Foundation

public enum KeepTalkingDirectPeerGate: Sendable, Equatable {
    case anyTrusted
    case ownerOnly

    public func admits(_ relationship: KeepTalkingRelationship) -> Bool {
        switch self {
            case .anyTrusted: return relationship.isTrustedOrOwner
            case .ownerOnly: return relationship == .owner
        }
    }
}

extension KeepTalkingEnvelopeKind {
    public var directPeerGate: KeepTalkingDirectPeerGate? {
        switch self {
            case .actionCatalogRequest, .actionCatalogResult, .actionCallRequest, .requestAck, .actionCallResult,
                .oneTimeBlob, .oneTimeBlobChunk:
                return .anyTrusted
            case .ownedContextJoinRequest, .ownedContextJoinBundle, .directTransactionSync, .ownedDeviceState,
                .ownedDeviceManage, .ownedDeviceApproval:
                return .ownerOnly
            case .message, .attachment, .node, .nodeStatus, .encryptedNodeStatus, .contextSync,
                .encryptedAgentTurnContinuationResponse, .p2pPresence,
                .voiceCallStarted,
                .voiceCallEnded, .voiceCallTranscriptLine, .blobTransfer, .blobChunk, .workspaceDelta,
                .workspaceStage, .workspaceViewport, .workspaceCatalog, .workspaceResources, .peerInvite:
                return nil
        }
    }
}
