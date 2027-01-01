import Foundation
import Testing

@testable import KeepTalkingSDK

struct EnvelopeDeliveryTests {
    @Test("Every kind rides the lane its urgency calls for")
    func lanes() {
        for kind in [
            KeepTalkingEnvelopeKind.voiceCallStarted, .voiceCallEnded, .requestAck, .blobTransfer, .workspaceStage,
            .workspaceViewport, .workspaceCatalog, .workspaceResources, .peerInvite, .oneTimeBlob,
        ] {
            #expect(kind.lane == .control, "\(kind)")
        }
        for kind in [
            KeepTalkingEnvelopeKind.message, .attachment, .voiceCallTranscriptLine, .actionCallRequest,
            .actionCallResult, .actionCatalogRequest, .actionCatalogResult, .encryptedAgentTurnContinuationResponse,
            .workspaceDelta, .ownedContextJoinRequest, .ownedContextJoinBundle, .directTransactionSync,
            .ownedDeviceExecutions, .remoteAction, .planShare,
        ] {
            #expect(kind.lane == .interactive, "\(kind)")
        }
        for kind in [
            KeepTalkingEnvelopeKind.node, .nodeStatus, .ownedDeviceState, .encryptedNodeStatus, .contextSync,
            .oneTimeBlobChunk, .blobChunk,
        ] {
            #expect(kind.lane == .bulk, "\(kind)")
        }
    }

    @Test("A blob negotiation survives the envelope packet and names its recipient")
    func blobTransferPacket() throws {
        let holder = UUID()
        let envelope = KeepTalkingBlobTransferEnvelope(
            context: UUID(),
            sender: UUID(),
            recipient: holder,
            step: .pull(.attachment(blobID: "ab"), offset: 3, count: 4)
        )
        let decoded = try JSONDecoder().decode(
            KeepTalkingEnvelopePacket.self,
            from: JSONEncoder().encode(KeepTalkingEnvelopePacket(envelope))
        ).envelope
        let roundTripped = try #require(decoded as? KeepTalkingBlobTransferEnvelope)
        #expect(roundTripped == envelope)
        #expect(roundTripped.targetPeerNodeID == holder)
        #expect(roundTripped.transportContextID == envelope.context)

        let wanted = KeepTalkingBlobTransferEnvelope(
            context: UUID(), sender: UUID(), recipient: nil, step: .wanted([.attachment(blobID: "ab")])
        )
        #expect(wanted.targetPeerNodeID == nil)
    }

    @Test("A blob chunk survives the envelope packet, goes to its puller alone and rides the bulk lane")
    func blobChunkPacket() throws {
        let puller = UUID()
        let chunk = KeepTalkingBlobChunkEnvelope(
            context: UUID(),
            sender: UUID(),
            recipient: puller,
            item: .attachment(blobID: "ab"),
            offset: 131_072,
            data: Data([7, 8, 9])
        )
        let decoded = try JSONDecoder().decode(
            KeepTalkingEnvelopePacket.self,
            from: JSONEncoder().encode(KeepTalkingEnvelopePacket(chunk))
        ).envelope
        #expect(decoded as? KeepTalkingBlobChunkEnvelope == chunk)
        #expect(chunk.targetPeerNodeID == puller)
        #expect(chunk.kind.lane == .bulk)
        #expect(chunk.kind.directPeerGate == .ownerOnly)
    }

    @Test("One-time blob pulls and chunks survive the envelope packet; chunks ride the bulk lane")
    func oneTimeBlobPacket() throws {
        let pull = KeepTalkingOneTimeBlobEnvelope.pull(transferID: UUID(), fromChunk: 3, count: 4)
        let chunk = KeepTalkingOneTimeBlobChunk(transferID: UUID(), index: 2, data: Data([1, 2, 3]))
        func roundTrip(_ envelope: any KeepTalkingEnvelope) throws -> any KeepTalkingEnvelope {
            try JSONDecoder().decode(
                KeepTalkingEnvelopePacket.self,
                from: JSONEncoder().encode(KeepTalkingEnvelopePacket(envelope))
            ).envelope
        }
        #expect(try roundTrip(pull) as? KeepTalkingOneTimeBlobEnvelope == pull)
        #expect(try roundTrip(chunk) as? KeepTalkingOneTimeBlobChunk == chunk)
        #expect(pull.kind.lane == .control)
        #expect(chunk.kind.lane == .bulk)
        #expect(pull.kind.directPeerGate == .anyTrusted)
        #expect(chunk.kind.directPeerGate == .anyTrusted)
    }

    @Test("Plan share offers and answers survive the envelope packet and may come from any trusted peer")
    func planSharePacket() throws {
        let offer = KeepTalkingPlanShareEnvelope.offer(
            KeepTalkingPlanShareOffer(
                endpoint: URL(string: "https://plans.example/v1")!, inviteID: UUID(), secret: "s", tier: "extra",
                monthlyCap: 500, expiresAt: Date(timeIntervalSince1970: 1_800_000_000)))
        for envelope in [
            offer, .response(inviteID: UUID(), accepted: false), .revoke(inviteID: UUID()),
            .membershipChanged(endpoint: URL(string: "https://plans.example/v1")!),
        ] {
            let decoded = try JSONDecoder().decode(
                KeepTalkingEnvelopePacket.self, from: JSONEncoder().encode(KeepTalkingEnvelopePacket(envelope))
            ).envelope
            #expect(decoded as? KeepTalkingPlanShareEnvelope == envelope)
        }
        #expect(KeepTalkingEnvelopeKind.planShare.directPeerGate == .anyTrusted)
    }

    @Test("Chunk envelopes travel as raw bytes behind a JSON header, a few hundred bytes over their data")
    func chunksTravelBinary() throws {
        let data = Data((0..<131_072).map { UInt8($0 % 251) })
        let blob = KeepTalkingBlobChunkEnvelope(
            context: UUID(),
            sender: UUID(),
            recipient: UUID(),
            item: .attachment(blobID: String(repeating: "a", count: 64)),
            offset: 262_144,
            data: data
        )
        let oneTime = KeepTalkingOneTimeBlobChunk(transferID: UUID(), index: 7, data: data)

        let blobBytes = try KeepTalkingEnvelopePacket.encode(blob)
        let oneTimeBytes = try KeepTalkingEnvelopePacket.encode(oneTime)
        #expect(blobBytes.first == 0x01)
        #expect(blobBytes.count < data.count + 512, "\(blobBytes.count) bytes for \(data.count)")
        #expect(oneTimeBytes.count < data.count + 256, "\(oneTimeBytes.count) bytes for \(data.count)")
        #expect(try KeepTalkingEnvelopePacket.decode(blobBytes) as? KeepTalkingBlobChunkEnvelope == blob)
        #expect(try KeepTalkingEnvelopePacket.decode(oneTimeBytes) as? KeepTalkingOneTimeBlobChunk == oneTime)

        let sliced = (Data([0xFF, 0xFF]) + oneTimeBytes).dropFirst(2)
        #expect(try KeepTalkingEnvelopePacket.decode(sliced) as? KeepTalkingOneTimeBlobChunk == oneTime)
        #expect(throws: (any Error).self) { try KeepTalkingEnvelopePacket.decode(blobBytes.prefix(40)) }
    }

    @Test("Every other envelope still travels as JSON through the same codec")
    func othersTravelJSON() throws {
        let pull = KeepTalkingOneTimeBlobEnvelope.pull(transferID: UUID(), fromChunk: 3, count: 4)
        let bytes = try KeepTalkingEnvelopePacket.encode(pull)
        #expect(bytes.first == UInt8(ascii: "{"))
        #expect(try KeepTalkingEnvelopePacket.decode(bytes) as? KeepTalkingOneTimeBlobEnvelope == pull)
    }
}

/// Node-status snapshots ride the bulk lane, a stream each, so they can
/// arrive out of order.
struct NodeStatusOrderingTests {
    private func status(node: UUID, context: UUID, at ms: UInt64) -> KeepTalkingNodeStatus {
        KeepTalkingNodeStatus(node: KeepTalkingNode(id: node), contextID: context, nodeRelations: [], revision: ms)
    }

    @Test("An older snapshot arriving after a newer one is dropped; other senders and contexts are separate")
    func watermarks() {
        let marks = KeepTalkingNodeStatusWatermarks()
        let node = UUID()
        let context = UUID()
        #expect(marks.admit(status(node: node, context: context, at: 20)))
        #expect(!marks.admit(status(node: node, context: context, at: 10)))
        #expect(!marks.admit(status(node: node, context: context, at: 20)))
        #expect(marks.admit(status(node: node, context: context, at: 21)))
        #expect(marks.admit(status(node: UUID(), context: context, at: 5)))
        #expect(marks.admit(status(node: node, context: UUID(), at: 5)))
    }

    @Test("Revisions strictly increase even when the clock steps back")
    func revisions() {
        let later = KeepTalkingNodeStatus.nextRevision(now: Date(timeIntervalSince1970: 2_000_000_000))
        let earlier = KeepTalkingNodeStatus.nextRevision(now: Date(timeIntervalSince1970: 1_000_000_000))
        #expect(earlier > later)
    }

    @Test("KeepTalkingNodeStatus carries matching transportContextID")
    func transportContextID() {
        let contextID = UUID()
        let nodeStatus = status(node: UUID(), context: contextID, at: 1)
        #expect(nodeStatus.transportContextID == contextID)
    }
}
