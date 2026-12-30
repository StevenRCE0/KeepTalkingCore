import FluentKit
import Foundation

public final class KeepTalkingOperatorContext: Model, @unchecked Sendable {
    public static let schema = "kt_operator_context"

    @ID(key: .id)
    public var id: UUID?

    @Parent(key: "operator")
    public var `operator`: KeepTalkingNode

    @Parent(key: "context")
    public var context: KeepTalkingContext

    public init() {}

    public init(
        id: UUID? = UUID.v7(),
        `operator`: KeepTalkingNode,
        context: KeepTalkingContext
    ) {
        self.id = id
        self.operator = `operator`
        self.context = context
    }
}

public final class KeepTalkingContext: Model, Equatable, Hashable,
    @unchecked Sendable
{
    public static func == (lhs: KeepTalkingContext, rhs: KeepTalkingContext)
        -> Bool
    {
        guard lhs.id != nil, rhs.id != nil else {
            return false
        }
        return lhs.id == rhs.id && lhs.updatedAt == rhs.updatedAt && lhs.consumedMarks == rhs.consumedMarks
            && lhs.deletedMessages == rhs.deletedMessages && lhs.acceptDeletion == rhs.acceptDeletion
            && lhs.syncRevision == rhs.syncRevision
    }

    public static let schema = "kt_contexts"

    @ID(key: .id)
    public var id: UUID?

    @Siblings(
        through: KeepTalkingOperatorContext.self,
        from: \.$context,
        to: \.$operator
    )
    public var operators: [KeepTalkingNode]

    @Field(key: "updated_at")
    public var updatedAt: Date

    @OptionalField(key: "consumed_marks")
    public var consumedMarks: [UUID]?

    @OptionalField(key: "deleted_messages")
    public var deletedMessages: [KeepTalkingMessageTombstone]?

    @OptionalField(key: "accept_deletion")
    var acceptDeletion: Bool?

    /// Moves with every change to the messages or attachments. The database
    /// counts it; never set it.
    @OptionalField(key: "sync_revision")
    var syncRevision: Int?

    public var acceptsDeletion: Bool { acceptDeletion ?? true }

    @Children(for: \.$context)
    public var messages: [KeepTalkingContextMessage]

    @Children(for: \.$context)
    public var attachments: [KeepTalkingContextAttachment]

    @Children(for: \.$context)
    public var threads: [KeepTalkingThread]

    @Children(for: \.$context)
    public var sideNotes: [KeepTalkingSideNote]

    /// The local node's alias rows with a sharing decision here; the pivot
    /// says which way.
    @Siblings(
        through: KeepTalkingContextWiseAliasRelation.self,
        from: \.$context,
        to: \.$alias
    )
    public var aliases: [KeepTalkingMapping]

    public init() {
        updatedAt = .now
    }

    public init(
        id: UUID = UUID.v7(),
        updatedAt: Date = .now,
        messages: [KeepTalkingContextMessage] = [],
        attachments: [KeepTalkingContextAttachment] = []
    ) {
        self.id = id
        self.updatedAt = updatedAt
        self.$messages.value = messages
        self.$attachments.value = attachments
    }

    /// The Hasher protocol is merely satisfied by the ID, no message comparison logic.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

extension KeepTalkingContext: Codable {
    private enum CodingKeys: String, CodingKey {
        case id
        case updatedAt
        case messages
        case attachments
    }

    public convenience init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID.v7()
        let updatedAt =
            try container.decodeIfPresent(
                Date.self,
                forKey: .updatedAt
            ) ?? .now
        self.init(
            id: id,
            updatedAt: updatedAt
        )
        self.$messages.value =
            try container.decodeIfPresent(
                [KeepTalkingContextMessage].self,
                forKey: .messages
            ) ?? []
        self.$attachments.value =
            try container.decodeIfPresent(
                [KeepTalkingContextAttachment].self,
                forKey: .attachments
            ) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(id, forKey: .id)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode($messages.value ?? [], forKey: .messages)
        try container.encode($attachments.value ?? [], forKey: .attachments)
    }
}
