//
//  NodeRelation.swift
//  KeepTalking
//
//  Created by 砚渤 on 23/02/2026.
//

import FluentKit
import Foundation

public enum KeepTalkingRelationship: String, Codable, Sendable, Comparable {
    case seen
    case trusted
    case owner

    public var isTrustedOrOwner: Bool { self != .seen }

    private var rank: Int {
        switch self {
            case .seen: 0
            case .trusted: 1
            case .owner: 2
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

public enum KeepTalkingRelationEligibility: Sendable {
    case trustedOnly
    case grantStaging

    func admits(_ relationship: KeepTalkingRelationship) -> Bool {
        self == .grantStaging || relationship.isTrustedOrOwner
    }
}

public final class KeepTalkingNodeRelation: Model, @unchecked Sendable {
    public static let schema = "kt_node_relation"

    @ID(key: .id)
    public var id: UUID?

    @Field(key: "relationship")
    public var relationship: KeepTalkingRelationship

    @Parent(key: "from")
    public var from: KeepTalkingNode

    @Parent(key: "to")
    public var to: KeepTalkingNode

    @Children(for: \.$relation)
    public var actionRelations: [KeepTalkingNodeRelationActionRelation]

    @Siblings(
        through: KeepTalkingNodeRelationAliasRelation.self,
        from: \.$relation,
        to: \.$alias
    )
    public var aliases: [KeepTalkingMapping]

    @Children(for: \.$relation)
    public var identityKeys: [KeepTalkingNodeIdentityKey]

    public init() {
        relationship = .seen
    }

    public init(
        id: UUID = UUID.v7(),
        from: KeepTalkingNode,
        to: KeepTalkingNode,
        relationship: KeepTalkingRelationship,
    ) throws {
        self.id = id
        self.$from.id = try from.requireID()
        self.$to.id = try to.requireID()
        self.relationship = relationship
    }
}

extension KeepTalkingNodeRelation: Equatable {
    public static func == (lhs: KeepTalkingNodeRelation, rhs: KeepTalkingNodeRelation) -> Bool {
        lhs.id == rhs.id && lhs.$from.id == rhs.$from.id && lhs.$to.id == rhs.$to.id
            && lhs.relationship == rhs.relationship
    }
}

/// A pair may hold rows of several kinds, and nothing in the schema stops a
/// race from adding one more. Every read here is strongest first, so a pair
/// with several rows answers the same way on every read.
extension KeepTalkingNodeRelation {
    public convenience init(
        id: UUID = UUID.v7(),
        fromID: UUID,
        toID: UUID,
        relationship: KeepTalkingRelationship
    ) {
        self.init()
        self.id = id
        self.$from.id = fromID
        self.$to.id = toID
        self.relationship = relationship
    }

    public static func strongestFirst(
        _ relations: [KeepTalkingNodeRelation]
    ) -> [KeepTalkingNodeRelation] {
        relations.sorted {
            let lhs = $0.relationship
            let rhs = $1.relationship
            return lhs == rhs
                ? ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "")
                : lhs > rhs
        }
    }

    public static func rows(
        from fromID: UUID,
        to toID: UUID,
        on database: any Database
    ) async throws -> [KeepTalkingNodeRelation] {
        strongestFirst(
            try await query(on: database)
                .filter(\.$from.$id == fromID)
                .filter(\.$to.$id == toID)
                .all()
        )
    }

    public static func strongest(
        from fromID: UUID,
        to toID: UUID,
        on database: any Database
    ) async throws -> KeepTalkingNodeRelation? {
        try await rows(from: fromID, to: toID, on: database).first
    }

    @discardableResult
    public static func firstOrCreate(
        from fromID: UUID,
        to toID: UUID,
        initial: KeepTalkingRelationship,
        accepting accepts: @escaping @Sendable (KeepTalkingRelationship) -> Bool = { _ in true },
        on database: any Database
    ) async throws -> KeepTalkingNodeRelation {
        try await firstOrCreate(
            on: database,
            matching: { $0.filter(\.$from.$id == fromID).filter(\.$to.$id == toID) },
            choosing: { strongestFirst($0).first { accepts($0.relationship) } },
            create: { KeepTalkingNodeRelation(fromID: fromID, toID: toID, relationship: initial) }
        )
    }
}
