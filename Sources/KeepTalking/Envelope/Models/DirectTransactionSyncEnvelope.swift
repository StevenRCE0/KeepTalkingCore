import Foundation

public struct KeepTalkingDirectTransactionDigestResult: Codable, Sendable, Equatable {
    public let request: UUID
    public let firstPage: KeepTalkingLenientList<KeepTalkingDirectTransactionDTO>?
    public let nextBefore: String?
}

public struct KeepTalkingDirectTransactionPageRequest: Codable, Sendable, Equatable {
    public var request = UUID()
    public let before: String?
}

public struct KeepTalkingDirectTransactionPageResult: Codable, Sendable, Equatable {
    public let request: UUID
    public let page: KeepTalkingLenientList<KeepTalkingDirectTransactionDTO>
    public let nextBefore: String?

    public var items: [KeepTalkingDirectTransactionDTO] { page.elements }

    private enum CodingKeys: String, CodingKey {
        case request
        case page = "items"
        case nextBefore
    }
}

public enum KeepTalkingDirectTransactionSyncEnvelope: Codable, Sendable {
    case digest(request: UUID, digest: Data)
    case digestResult(KeepTalkingDirectTransactionDigestResult)
    case pageRequest(KeepTalkingDirectTransactionPageRequest)
    case pageResult(KeepTalkingDirectTransactionPageResult)
    case push(KeepTalkingLenientList<KeepTalkingDirectTransactionDTO>)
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
