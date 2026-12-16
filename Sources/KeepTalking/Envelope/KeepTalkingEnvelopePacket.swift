import Foundation

public struct KeepTalkingEnvelopePacket: Codable, Sendable {
    public let envelope: any KeepTalkingEnvelope

    enum CodingKeys: String, CodingKey {
        case kind
        case payload
    }

    public init(_ envelope: any KeepTalkingEnvelope) {
        self.envelope = envelope
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(
            KeepTalkingEnvelopeKind.self,
            forKey: .kind
        )
        envelope = try Self.decodeEnvelope(kind: kind, from: container)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(envelope.kind, forKey: .kind)

        switch envelope.kind {
            case .message:
                try container.encode(
                    try cast(KeepTalkingContextMessage.self),
                    forKey: .payload
                )
            case .attachment:
                try container.encode(
                    try cast(KeepTalkingContextAttachmentDTO.self),
                    forKey: .payload
                )
            case .node:
                try container.encode(
                    try cast(KeepTalkingNode.self),
                    forKey: .payload
                )
            case .nodeStatus:
                try container.encode(
                    try cast(KeepTalkingNodeStatus.self),
                    forKey: .payload
                )
            case .encryptedNodeStatus:
                try container.encode(
                    try cast(KeepTalkingEncryptedNodeStatusEnvelope.self),
                    forKey: .payload
                )
            case .contextSync:
                try container.encode(
                    try cast(KeepTalkingContextSyncEnvelope.self),
                    forKey: .payload
                )
            case .actionCallRequest:
                try container.encode(
                    try cast(KeepTalkingActionCallRequest.self),
                    forKey: .payload
                )
            case .requestAck:
                try container.encode(
                    try cast(KeepTalkingRequestAck.self),
                    forKey: .payload
                )
            case .actionCallResult:
                try container.encode(
                    try cast(KeepTalkingActionCallResult.self),
                    forKey: .payload
                )
            case .actionCatalogRequest:
                try container.encode(
                    try cast(KeepTalkingActionCatalogRequest.self),
                    forKey: .payload
                )
            case .actionCatalogResult:
                try container.encode(
                    try cast(KeepTalkingActionCatalogResult.self),
                    forKey: .payload
                )
            case .encryptedAgentTurnContinuationResponse:
                try container.encode(
                    try cast(KeepTalkingEncryptedAgentTurnContinuationResponseEnvelope.self),
                    forKey: .payload
                )
            case .p2pPresence:
                try container.encode(
                    try cast(KeepTalkingP2PPresencePayload.self),
                    forKey: .payload
                )
            case .voiceCallStarted:
                try container.encode(
                    try cast(KeepTalkingVoiceCallStartedPayload.self),
                    forKey: .payload
                )
            case .voiceCallEnded:
                try container.encode(
                    try cast(KeepTalkingVoiceCallEndedPayload.self),
                    forKey: .payload
                )
            case .voiceCallTranscriptLine:
                try container.encode(
                    try cast(KeepTalkingVoiceCallTranscriptLinePayload.self),
                    forKey: .payload
                )
            case .blobTransfer:
                try container.encode(
                    try cast(KeepTalkingBlobTransferEnvelope.self),
                    forKey: .payload
                )
            case .workspaceDelta:
                try container.encode(try cast(KeepTalkingWorkspaceDeltaPayload.self), forKey: .payload)
            case .workspaceStage:
                try container.encode(try cast(KeepTalkingWorkspaceStagePayload.self), forKey: .payload)
            case .workspaceViewport:
                try container.encode(try cast(KeepTalkingWorkspaceViewportPayload.self), forKey: .payload)
            case .workspaceCatalog:
                try container.encode(try cast(KeepTalkingWorkspaceCatalogPayload.self), forKey: .payload)
            case .workspaceResources:
                try container.encode(try cast(KeepTalkingWorkspaceResourcesPayload.self), forKey: .payload)
            case .ownedContextJoinRequest:
                try container.encode(try cast(KeepTalkingOwnedContextJoinRequest.self), forKey: .payload)
            case .ownedContextJoinBundle:
                try container.encode(try cast(KeepTalkingOwnedContextJoinBundle.self), forKey: .payload)
            case .directTransactionSync:
                try container.encode(try cast(KeepTalkingDirectTransactionSyncEnvelope.self), forKey: .payload)
            case .ownedDeviceState:
                try container.encode(try cast(KeepTalkingOwnedDeviceState.self), forKey: .payload)
            case .ownedDeviceManage:
                try container.encode(try cast(KeepTalkingOwnedDeviceManageEnvelope.self), forKey: .payload)
            case .ownedDeviceApproval:
                try container.encode(try cast(KeepTalkingOwnedApprovalEnvelope.self), forKey: .payload)
            case .peerInvite:
                try container.encode(try cast(KeepTalkingPeerInviteEnvelope.self), forKey: .payload)
            case .oneTimeBlob:
                try container.encode(try cast(KeepTalkingOneTimeBlobEnvelope.self), forKey: .payload)
            case .oneTimeBlobChunk:
                try container.encode(try cast(KeepTalkingOneTimeBlobChunk.self), forKey: .payload)
            case .blobChunk:
                try container.encode(try cast(KeepTalkingBlobChunkEnvelope.self), forKey: .payload)
        }
    }

    private func cast<Envelope: KeepTalkingEnvelope>(
        _ type: Envelope.Type
    ) throws -> Envelope {
        guard let envelope = envelope as? Envelope else {
            throw EncodingError.invalidValue(
                self.envelope,
                .init(
                    codingPath: [CodingKeys.payload],
                    debugDescription: "Envelope kind \(self.envelope.kind.rawValue) did not match \(type)."
                )
            )
        }
        return envelope
    }

    private static func decodeEnvelope(
        kind: KeepTalkingEnvelopeKind,
        from container: KeyedDecodingContainer<CodingKeys>
    ) throws -> any KeepTalkingEnvelope {
        switch kind {
            case .message:
                return try container.decode(
                    KeepTalkingContextMessage.self,
                    forKey: .payload
                )
            case .attachment:
                return try container.decode(
                    KeepTalkingContextAttachmentDTO.self,
                    forKey: .payload
                )
            case .node:
                return try container.decode(
                    KeepTalkingNode.self,
                    forKey: .payload
                )
            case .nodeStatus:
                return try container.decode(
                    KeepTalkingNodeStatus.self,
                    forKey: .payload
                )
            case .encryptedNodeStatus:
                return try container.decode(
                    KeepTalkingEncryptedNodeStatusEnvelope.self,
                    forKey: .payload
                )
            case .contextSync:
                return try container.decode(
                    KeepTalkingContextSyncEnvelope.self,
                    forKey: .payload
                )
            case .actionCallRequest:
                return try container.decode(
                    KeepTalkingActionCallRequest.self,
                    forKey: .payload
                )
            case .requestAck:
                return try container.decode(
                    KeepTalkingRequestAck.self,
                    forKey: .payload
                )
            case .actionCallResult:
                return try container.decode(
                    KeepTalkingActionCallResult.self,
                    forKey: .payload
                )
            case .actionCatalogRequest:
                return try container.decode(
                    KeepTalkingActionCatalogRequest.self,
                    forKey: .payload
                )
            case .actionCatalogResult:
                return try container.decode(
                    KeepTalkingActionCatalogResult.self,
                    forKey: .payload
                )
            case .encryptedAgentTurnContinuationResponse:
                return try container.decode(
                    KeepTalkingEncryptedAgentTurnContinuationResponseEnvelope.self,
                    forKey: .payload
                )
            case .p2pPresence:
                return try container.decode(
                    KeepTalkingP2PPresencePayload.self,
                    forKey: .payload
                )
            case .voiceCallStarted:
                return try container.decode(
                    KeepTalkingVoiceCallStartedPayload.self,
                    forKey: .payload
                )
            case .voiceCallEnded:
                return try container.decode(
                    KeepTalkingVoiceCallEndedPayload.self,
                    forKey: .payload
                )
            case .voiceCallTranscriptLine:
                return try container.decode(
                    KeepTalkingVoiceCallTranscriptLinePayload.self,
                    forKey: .payload
                )
            case .blobTransfer:
                return try container.decode(
                    KeepTalkingBlobTransferEnvelope.self,
                    forKey: .payload
                )
            case .workspaceDelta:
                return try container.decode(KeepTalkingWorkspaceDeltaPayload.self, forKey: .payload)
            case .workspaceStage:
                return try container.decode(KeepTalkingWorkspaceStagePayload.self, forKey: .payload)
            case .workspaceViewport:
                return try container.decode(KeepTalkingWorkspaceViewportPayload.self, forKey: .payload)
            case .workspaceCatalog:
                return try container.decode(KeepTalkingWorkspaceCatalogPayload.self, forKey: .payload)
            case .workspaceResources:
                return try container.decode(KeepTalkingWorkspaceResourcesPayload.self, forKey: .payload)
            case .ownedContextJoinRequest:
                return try container.decode(KeepTalkingOwnedContextJoinRequest.self, forKey: .payload)
            case .ownedContextJoinBundle:
                return try container.decode(KeepTalkingOwnedContextJoinBundle.self, forKey: .payload)
            case .directTransactionSync:
                return try container.decode(KeepTalkingDirectTransactionSyncEnvelope.self, forKey: .payload)
            case .ownedDeviceState:
                return try container.decode(KeepTalkingOwnedDeviceState.self, forKey: .payload)
            case .ownedDeviceManage:
                return try container.decode(KeepTalkingOwnedDeviceManageEnvelope.self, forKey: .payload)
            case .ownedDeviceApproval:
                return try container.decode(KeepTalkingOwnedApprovalEnvelope.self, forKey: .payload)
            case .peerInvite:
                return try container.decode(KeepTalkingPeerInviteEnvelope.self, forKey: .payload)
            case .oneTimeBlob:
                return try container.decode(KeepTalkingOneTimeBlobEnvelope.self, forKey: .payload)
            case .oneTimeBlobChunk:
                return try container.decode(KeepTalkingOneTimeBlobChunk.self, forKey: .payload)
            case .blobChunk:
                return try container.decode(KeepTalkingBlobChunkEnvelope.self, forKey: .payload)
        }
    }
}

/// An envelope whose bulk is one opaque byte field. A packet carries it as a
/// JSON header with that field empty, followed by the raw bytes, so chunk data
/// isn't inflated by base64.
protocol KeepTalkingBinaryBodyEnvelope: KeepTalkingEnvelope {
    var body: Data { get }
    func withBody(_ body: Data) -> Self
}

extension KeepTalkingEnvelopePacket {
    enum BinaryError: Error {
        case truncated
        case notBinaryKind(KeepTalkingEnvelopeKind)
    }

    private static let binaryMarker: UInt8 = 0x01

    /// The bytes a transport carries: JSON, or for an envelope with a binary
    /// body, `0x01`, the header's length (UInt32, big-endian), the header, then
    /// the body.
    public static func encode(_ envelope: any KeepTalkingEnvelope) throws -> Data {
        guard let binary = envelope as? any KeepTalkingBinaryBodyEnvelope else {
            return try JSONEncoder().encode(KeepTalkingEnvelopePacket(envelope))
        }
        let header = try JSONEncoder().encode(KeepTalkingEnvelopePacket(binary.withBody(Data())))
        let body = binary.body
        var data = Data(capacity: 5 + header.count + body.count)
        data.append(binaryMarker)
        data.appendBigEndian(UInt32(header.count))
        data.append(header)
        data.append(body)

        return data
    }

    public static func decode(_ data: Data) throws -> any KeepTalkingEnvelope {
        guard data.first == binaryMarker else {
            return try JSONDecoder().decode(KeepTalkingEnvelopePacket.self, from: data).envelope
        }
        let start = data.startIndex
        guard data.count >= 5 else { throw BinaryError.truncated }
        let headerLength = Int(data.readBigEndianUInt32(at: start + 1))
        guard data.count - 5 >= headerLength else { throw BinaryError.truncated }
        let headerEnd = start + 5 + headerLength
        let envelope = try JSONDecoder().decode(KeepTalkingEnvelopePacket.self, from: data[(start + 5)..<headerEnd])
            .envelope
        guard let binary = envelope as? any KeepTalkingBinaryBodyEnvelope else {
            throw BinaryError.notBinaryKind(envelope.kind)
        }

        return binary.withBody(Data(data[headerEnd...]))
    }
}
