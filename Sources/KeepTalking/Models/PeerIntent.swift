import FluentKit
import Foundation

public final class KeepTalkingPeerIntent: Model, @unchecked Sendable {
    public static let schema = "kt_peer_intents"

    @ID(key: .id)
    public var id: UUID?

    @Parent(key: "context")
    public var context: KeepTalkingContext

    @Field(key: "node")
    public var nodeID: UUID

    @Timestamp(key: "created_at", on: .create)
    public var createdAt: Date?

    public init() {}

    init(id: UUID = UUID.v7(), contextID: UUID, nodeID: UUID) {
        self.id = id
        self.$context.id = contextID
        self.nodeID = nodeID
    }
}

extension KeepTalkingPeerIntent: Equatable {
    public static func == (lhs: KeepTalkingPeerIntent, rhs: KeepTalkingPeerIntent) -> Bool {
        lhs.id == rhs.id && lhs.$context.id == rhs.$context.id && lhs.nodeID == rhs.nodeID
            && lhs.createdAt == rhs.createdAt
    }
}
