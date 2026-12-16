import Foundation

public enum KeepTalkingOneTimeBlobEnvelope: Codable, Sendable, Equatable {
    case pull(transferID: UUID, fromChunk: Int, count: Int)
    case unavailable(transferID: UUID)
}

extension KeepTalkingOneTimeBlobEnvelope: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .oneTimeBlob }
}

public struct KeepTalkingOneTimeBlobChunk: Codable, Sendable, Equatable {
    public let transferID: UUID
    public let index: Int
    public let data: Data
}

extension KeepTalkingOneTimeBlobChunk: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .oneTimeBlobChunk }
}

extension KeepTalkingOneTimeBlobChunk: KeepTalkingBinaryBodyEnvelope {
    var body: Data { data }

    func withBody(_ body: Data) -> Self {
        Self(transferID: transferID, index: index, data: body)
    }
}
