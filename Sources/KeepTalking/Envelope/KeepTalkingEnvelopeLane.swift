public enum KeepTalkingEnvelopeLane: UInt8, Sendable, CaseIterable {
    case control = 0x01
    case interactive = 0x02
    case bulk = 0x03
}

extension KeepTalkingEnvelopeKind {
    public var lane: KeepTalkingEnvelopeLane {
        switch self {
            case .voiceCallStarted,
                .voiceCallEnded,
                .requestAck,
                .blobTransfer,
                .workspaceStage,
                .workspaceViewport,
                .workspaceCatalog,
                .workspaceResources,
                .peerInvite,
                .oneTimeBlob:
                return .control
            case .message,
                .attachment,
                .voiceCallTranscriptLine,
                .actionCallRequest,
                .actionCallResult,
                .actionCatalogRequest,
                .actionCatalogResult,
                .encryptedAgentTurnContinuationResponse,
                .workspaceDelta,
                .ownedContextJoinRequest,
                .ownedContextJoinBundle,
                .directTransactionSync,
                .ownedDeviceManage,
                .ownedDeviceApproval,
                .ownedDeviceExecutions:
                return .interactive
            case .node,
                .nodeStatus,
                .ownedDeviceState,
                .encryptedNodeStatus,
                .contextSync,
                .oneTimeBlobChunk,
                .blobChunk:
                return .bulk
        }
    }
}
