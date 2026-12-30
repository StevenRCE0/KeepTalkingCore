//
//  NodeRelationActionRelation.swift
//  KeepTalking
//
//  Created by 砚渤 on 23/02/2026.
//

import FluentKit
import Foundation

public final class KeepTalkingNodeRelationActionRelation: Model,
    @unchecked Sendable
{
    public static let schema = "kt_node_relation_action_relation"

    public typealias ApprovingContext =
        KeepTalkingNodeRelationApprovingContext

    @ID(key: .id)
    public var id: UUID?

    @Parent(key: "relation")
    public var relation: KeepTalkingNodeRelation

    @Parent(key: "action")
    public var action: KeepTalkingAction

    @OptionalField(key: "approving_context")
    public var approvingContext: ApprovingContext?

    @OptionalField(key: "wake_handles")
    public var wakeHandles: [KeepTalkingPushWakeHandle]?

    @OptionalField(key: "permission")
    public var permission: KeepTalkingActionScope?

    @OptionalField(key: "allow_remote_confirmation")
    public var allowRemoteConfirmation: Bool?

    public init() {}

    init(
        id: UUID = UUID.v7(),
        relation: KeepTalkingNodeRelation,
        action: KeepTalkingAction,
        approvingContext: ApprovingContext,
        permission: KeepTalkingActionScope? = nil,
        allowRemoteConfirmation: Bool? = nil
    ) throws {
        self.id = id
        self.$relation.id = try relation.requireID()
        self.$action.id = try action.requireID()
        self.approvingContext = approvingContext
        self.wakeHandles = nil
        self.permission = permission
        self.allowRemoteConfirmation = allowRemoteConfirmation
    }

    public func applicable(in context: KeepTalkingContext?) -> Bool {
        approvingContext?.applicable(in: context) ?? false
    }

}

extension KeepTalkingNodeRelationActionRelation: Equatable {
    public static func == (
        lhs: KeepTalkingNodeRelationActionRelation,
        rhs: KeepTalkingNodeRelationActionRelation
    ) -> Bool {
        lhs.id == rhs.id && lhs.$relation.id == rhs.$relation.id && lhs.$action.id == rhs.$action.id
            && lhs.approvingContext == rhs.approvingContext && lhs.wakeHandles == rhs.wakeHandles
            && lhs.permission == rhs.permission && lhs.allowRemoteConfirmation == rhs.allowRemoteConfirmation
    }
}
