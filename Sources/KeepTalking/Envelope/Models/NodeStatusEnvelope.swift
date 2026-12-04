import Foundation

extension KeepTalkingNodeStatus: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .nodeStatus }
    public var transportContextID: UUID? { contextID }
}

extension KeepTalkingEnvelopeHandlers {
    public mutating func onNodeStatus(
        _ handler: @escaping @Sendable (KeepTalkingNodeStatus) -> Void
    ) {
        register(KeepTalkingNodeStatus.self, handler)
    }
}

extension KeepTalkingEnvelopeAsyncHandlers {
    public mutating func onNodeStatus(
        _ handler: @escaping @Sendable (KeepTalkingClientContext, KeepTalkingNodeStatus) async throws -> Void
    ) {
        register(KeepTalkingNodeStatus.self, handler)
    }
}
