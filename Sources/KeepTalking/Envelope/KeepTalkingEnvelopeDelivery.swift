import Foundation

/// How a transport carries an envelope kind, whatever the route.
///
/// Each lane is its own ordered QUIC stream on every route, so traffic on one
/// lane never waits behind another: a context-sync page can't hold up a chat
/// message, and neither holds up an ack or a voice heartbeat.
public struct KeepTalkingEnvelopeDelivery: Sendable, Hashable {
    public enum Lane: UInt8, Sendable, CaseIterable {
        /// Small and urgent: presence, trust, voice call state, acks, blob
        /// negotiation.
        case control = 0x01
        /// What a person or an agent waits on: messages, attachment records,
        /// transcript lines, action calls and their results.
        case interactive = 0x02
        /// Background bulk: context sync and node state. Each envelope rides
        /// its own stream, so a large page never blocks another.
        case bulk = 0x03
    }

    public let lane: Lane
    public let isIdempotent: Bool
}

extension KeepTalkingEnvelopeKind {
    public var delivery: KeepTalkingEnvelopeDelivery {
        switch self {
            case .p2pPresence,
                .voiceCallStarted,
                .voiceCallEnded,
                .requestAck,
                .blobTransfer,
                .workspaceStage,
                .workspaceViewport,
                .workspaceCatalog,
                .workspaceResources,
                .peerInvite,
                .oneTimeBlob:
                return .init(lane: .control, isIdempotent: true)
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
                .ownedDeviceApproval:
                return .init(lane: .interactive, isIdempotent: true)
            case .node,
                .nodeStatus,
                .ownedDeviceState,
                .encryptedNodeStatus,
                .contextSync,
                .oneTimeBlobChunk,
                .blobChunk:
                return .init(lane: .bulk, isIdempotent: true)
        }
    }
}
