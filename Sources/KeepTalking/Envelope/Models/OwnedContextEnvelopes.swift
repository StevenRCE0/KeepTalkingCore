import Foundation

public struct KeepTalkingOwnedContextJoinRequest: Codable, Sendable, Equatable {
    public let contextIDs: [UUID]

    public init(contextIDs: [UUID]) {
        self.contextIDs = contextIDs
    }
}

public struct KeepTalkingOwnedContextJoin: Codable, Sendable, Equatable {
    public let contextID: UUID
    public let groupSecret: Data
    public let name: String?
    public let updatedAt: Date?

    public init(contextID: UUID, groupSecret: Data, name: String?, updatedAt: Date?) {
        self.contextID = contextID
        self.groupSecret = groupSecret
        self.name = name
        self.updatedAt = updatedAt
    }
}

public struct KeepTalkingOwnedContextJoinBundle: Codable, Sendable, Equatable {
    public let joins: [KeepTalkingOwnedContextJoin]

    public init(joins: [KeepTalkingOwnedContextJoin]) {
        self.joins = joins
    }
}

extension KeepTalkingOwnedContextJoinRequest: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .ownedContextJoinRequest }
}

extension KeepTalkingOwnedContextJoinBundle: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .ownedContextJoinBundle }
}
