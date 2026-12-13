import Foundation

public struct KeepTalkingDirectTransactionDigestResult: Codable, Sendable, Equatable {
    public let request: UUID
    public let firstPage: [KeepTalkingDirectTransactionDTO]?
    public let nextBefore: String?
}

public struct KeepTalkingDirectTransactionPageRequest: Codable, Sendable, Equatable {
    public var request = UUID()
    public let before: String?
}

public struct KeepTalkingDirectTransactionPageResult: Codable, Sendable, Equatable {
    public let request: UUID
    public let items: [KeepTalkingDirectTransactionDTO]
    public let nextBefore: String?
}

public enum KeepTalkingDirectTransactionSyncEnvelope: Codable, Sendable {
    case digest(request: UUID, digest: Data)
    case digestResult(KeepTalkingDirectTransactionDigestResult)
    case pageRequest(KeepTalkingDirectTransactionPageRequest)
    case pageResult(KeepTalkingDirectTransactionPageResult)
    case push([KeepTalkingDirectTransactionDTO])
}

extension KeepTalkingDirectTransactionSyncEnvelope: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .directTransactionSync }
}

extension KeepTalkingDirectTransactionPageRequest: KeepTalkingSyncPageRequest {
    func continuing(before: String) -> Self {
        Self(before: before)
    }
}

extension KeepTalkingDirectTransactionPageResult: KeepTalkingSyncSetPageResult {}
