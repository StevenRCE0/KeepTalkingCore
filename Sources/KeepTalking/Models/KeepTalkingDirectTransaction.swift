import FluentKit
import Foundation

public enum KeepTalkingDirectTransactionBody: Codable, Sendable, Equatable {
    case contextMembership(contextID: UUID, member: Bool)
    case contextName(contextID: UUID, name: String?)
    case preference(KeepTalkingPreference)

    public var subject: String {
        switch self {
            case .contextMembership(let contextID, _):
                "context/\(contextID.uuidString.lowercased())/membership"
            case .contextName(let contextID, _):
                "context/\(contextID.uuidString.lowercased())/name"
            case .preference(let preference):
                preference.subject
        }
    }

    /// A preference takes effect by being stored; the others change something
    /// else, which can have to wait.
    var isPreference: Bool {
        if case .preference = self { true } else { false }
    }
}

public final class KeepTalkingDirectTransaction: Model, @unchecked Sendable {
    public static let schema = "kt_direct_transactions"

    @ID(key: .id)
    public var id: UUID?

    @Field(key: "subject")
    public var subject: String

    @Field(key: "body")
    public var body: KeepTalkingDirectTransactionBody

    @Field(key: "version_counter")
    public var versionCounter: Int

    @Field(key: "version_writer")
    public var versionWriter: UUID

    @OptionalField(key: "applied_at")
    public var appliedAt: Date?

    @Timestamp(key: "created_at", on: .create)
    public var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    public var updatedAt: Date?

    public init() {}

    init(
        id: UUID = UUID.v7(),
        body: KeepTalkingDirectTransactionBody,
        versionCounter: Int,
        versionWriter: UUID,
        appliedAt: Date?
    ) {
        self.id = id
        self.subject = body.subject
        self.body = body
        self.versionCounter = versionCounter
        self.versionWriter = versionWriter
        self.appliedAt = appliedAt
    }

    var version: KeepTalkingRegisterVersion {
        KeepTalkingRegisterVersion(counter: versionCounter, writer: versionWriter)
    }
}

public struct KeepTalkingDirectTransactionDTO: Codable, Sendable, Equatable {
    public let body: KeepTalkingDirectTransactionBody
    public let versionCounter: Int
    public let versionWriter: UUID

    public var subject: String { body.subject }

    public var version: KeepTalkingRegisterVersion {
        KeepTalkingRegisterVersion(counter: versionCounter, writer: versionWriter)
    }
}

extension KeepTalkingDirectTransactionDTO {
    init(_ model: KeepTalkingDirectTransaction) {
        self.init(
            body: model.body,
            versionCounter: model.versionCounter,
            versionWriter: model.versionWriter
        )
    }
}
