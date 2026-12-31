import FluentKit
import Foundation

public enum KeepTalkingThreadState: String, Codable, Sendable, CaseIterable {
    /// The live, active tail of the conversation. Always exactly one per context.
    case contextMain
    /// A frozen segment committed by marking a turning point.
    case stored
    /// A frozen segment that has been archived.
    case archived
}

/// A thread as the turning points derive it.
///
/// Turning-point marks are what syncs; every node derives this from the marks
/// it holds and makes its thread rows match. Row UUIDs, chitter-chatter flags,
/// archiving and semantic digests are local concerns, so the derivation says
/// only where a thread starts, where it ends, and what it is called. A `nil`
/// `endMessageID` is what marks the live thread, which is why state is not
/// carried separately.
public struct KeepTalkingThreadDTO: Codable, Sendable, Hashable {
    public var startMessageID: UUID
    public var endMessageID: UUID?
    public var topicName: String?

    public init(
        startMessageID: UUID,
        endMessageID: UUID? = nil,
        topicName: String? = nil
    ) {
        self.startMessageID = startMessageID
        self.endMessageID = endMessageID
        self.topicName = topicName
    }
}

public final class KeepTalkingThread: Model, @unchecked Sendable {
    public static let schema = "kt_threads"

    @ID(key: .id)
    public var id: UUID?

    @Parent(key: "context")
    public var context: KeepTalkingContext

    @OptionalParent(key: "start_message")
    public var startMessage: KeepTalkingContextMessage?

    @OptionalParent(key: "end_message")
    public var endMessage: KeepTalkingContextMessage?

    @Field(key: "state")
    public var state: KeepTalkingThreadState

    @OptionalField(key: "summary")
    public var summary: String?

    @Field(key: "chitter_chatter")
    public var chitterChatter: [UUID]

    @OptionalField(key: "semantic_document_digest")
    public var semanticDocumentDigest: String?

    @Timestamp(key: "created_at", on: .create)
    public var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    public var updatedAt: Date?

    @Children(for: \.$thread)
    public var workspaces: [KeepTalkingThreadWorkspace]

    public init() {}

    public init(
        id: UUID = UUID.v7(),
        context: KeepTalkingContext,
        startMessage: KeepTalkingContextMessage?,
        endMessage: KeepTalkingContextMessage?,
        state: KeepTalkingThreadState,
        chitterChatter: [UUID] = [],
        semanticDocumentDigest: String? = nil
    ) {
        self.id = id
        self.$context.id = context.id!
        self.$startMessage.id = startMessage?.id
        self.$endMessage.id = endMessage?.id
        self.state = state
        self.chitterChatter = chitterChatter
        self.semanticDocumentDigest = semanticDocumentDigest
    }
}

extension KeepTalkingThread: Equatable {
    public static func == (lhs: KeepTalkingThread, rhs: KeepTalkingThread) -> Bool {
        lhs.id == rhs.id && lhs.$context.id == rhs.$context.id && lhs.$startMessage.id == rhs.$startMessage.id
            && lhs.$endMessage.id == rhs.$endMessage.id && lhs.state == rhs.state && lhs.summary == rhs.summary
            && lhs.chitterChatter == rhs.chitterChatter && lhs.semanticDocumentDigest == rhs.semanticDocumentDigest
            && lhs.createdAt == rhs.createdAt && lhs.updatedAt == rhs.updatedAt
    }
}
