import Foundation

/// Blob negotiation. Bytes are never pushed: the holder sends them, as
/// ``KeepTalkingBlobChunkEnvelope``s to the puller alone, only when asked.
///
/// Attachments, and the avatars shared aliases name:
/// 1. `wanted` — a node missing attachment blobs broadcasts their ids.
/// 2. `offer` — each member holding some of them tells the asker.
/// 3. `pull` — the asker picks one holder per blob and asks it for `count`
///    chunks from an offset (whatever it already has), then for the next
///    window as they land.
/// 4. The holder sends those chunks, or answers `unavailable` if it can't
///    after all.
public struct KeepTalkingBlobTransferEnvelope: Codable, Sendable, Equatable {
    public enum Item: Codable, Hashable, Sendable {
        /// A content-addressed blob, by its hash: a context attachment's, or
        /// the avatar a shared alias names.
        case attachment(blobID: String)
    }

    public struct Offered: Codable, Hashable, Sendable {
        public let item: Item
        public let byteCount: Int
        public let mimeType: String?
        public let pathExtension: String?

        public init(item: Item, byteCount: Int, mimeType: String? = nil, pathExtension: String? = nil) {
            self.item = item
            self.byteCount = byteCount
            self.mimeType = mimeType
            self.pathExtension = pathExtension
        }
    }

    /// Where the negotiation is. (Not `message`: every envelope already has
    /// a `message` accessor for chat messages.)
    public enum Step: Codable, Sendable, Equatable {
        case wanted([Item])
        case offer([Offered])
        case pull(Item, offset: Int, count: Int)
        case unavailable(Item)
    }

    public let context: UUID
    public let sender: UUID
    public let recipient: UUID?
    public let step: Step

    public init(context: UUID, sender: UUID, recipient: UUID?, step: Step) {
        self.context = context
        self.sender = sender
        self.recipient = recipient
        self.step = step
    }
}

extension KeepTalkingBlobTransferEnvelope: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .blobTransfer }
    public var targetPeerNodeID: UUID? { recipient }
    public var transportContextID: UUID? { context }
}

/// One chunk of a blob, sent to the node pulling it at `offset`.
public struct KeepTalkingBlobChunkEnvelope: Codable, Sendable, Equatable {
    public let context: UUID
    public let sender: UUID
    public let recipient: UUID
    public let item: KeepTalkingBlobTransferEnvelope.Item
    public let offset: Int
    public let data: Data
}

extension KeepTalkingBlobChunkEnvelope: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .blobChunk }
    public var targetPeerNodeID: UUID? { recipient }
    public var transportContextID: UUID? { context }
}

extension KeepTalkingBlobChunkEnvelope: KeepTalkingBinaryBodyEnvelope {
    var body: Data { data }

    func withBody(_ body: Data) -> Self {
        Self(context: context, sender: sender, recipient: recipient, item: item, offset: offset, data: body)
    }
}

extension KeepTalkingEnvelopeAsyncHandlers {
    /// Blob negotiation never surfaces as an applied envelope.
    mutating func registerBlobTransferHandlers(for client: KeepTalkingClient) {
        registerReportingApplied(KeepTalkingBlobTransferEnvelope.self) { kt, envelope -> Bool in
            await KeepTalkingTransferActuator.handleBlobTransferEnvelope(envelope)(kt)
            return false
        }
        registerReportingApplied(KeepTalkingBlobChunkEnvelope.self) { kt, envelope -> Bool in
            await KeepTalkingTransferActuator.handleBlobChunk(envelope)(kt)
            return false
        }
    }
}
