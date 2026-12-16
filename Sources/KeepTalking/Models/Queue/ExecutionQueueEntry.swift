import FluentKit
import Foundation

/// An action call in progress or ended a moment ago: one this device runs, or
/// one it asked another device to run. Its ID is the call's request ID.
public final class KeepTalkingExecutionQueueEntry: KeepTalkingQueueEntry, @unchecked Sendable {
    public static let schema = "kt_execution_queue"

    @ID(key: .id)
    public var id: UUID?

    @Field(key: "context")
    public var contextID: UUID

    @Field(key: "action")
    public var actionID: UUID

    @Field(key: "caller")
    public var callerNodeID: UUID

    @Field(key: "target")
    public var targetNodeID: UUID

    @Field(key: "state")
    public var state: KeepTalkingQueueState

    @OptionalField(key: "error_message")
    public var errorMessage: String?

    @Field(key: "created_at")
    public var createdAt: Date

    @OptionalField(key: "started_at")
    public var startedAt: Date?

    @Field(key: "updated_at")
    public var updatedAt: Date

    public init() {}

    init(_ request: KeepTalkingActionCallRequest) {
        id = request.id
        contextID = request.contextID
        actionID = request.call.action
        callerNodeID = request.callerNodeID
        targetNodeID = request.targetNodeID
        state = .running
        createdAt = Date()
        startedAt = createdAt
        updatedAt = createdAt
    }

    public struct Snapshot: Codable, Sendable, Equatable, Identifiable {
        public let id: UUID
        public let contextID: UUID
        public let actionID: UUID
        public let callerNodeID: UUID
        public let targetNodeID: UUID
        public let state: KeepTalkingQueueState
        public let createdAt: Date
        public let endedAt: Date?

        public init(
            id: UUID, contextID: UUID, actionID: UUID, callerNodeID: UUID, targetNodeID: UUID,
            state: KeepTalkingQueueState, createdAt: Date, endedAt: Date? = nil
        ) {
            self.id = id
            self.contextID = contextID
            self.actionID = actionID
            self.callerNodeID = callerNodeID
            self.targetNodeID = targetNodeID
            self.state = state
            self.createdAt = createdAt
            self.endedAt = endedAt
        }
    }

    public var snapshot: Snapshot? {
        id.map {
            Snapshot(
                id: $0, contextID: contextID, actionID: actionID, callerNodeID: callerNodeID,
                targetNodeID: targetNodeID, state: state, createdAt: createdAt,
                endedAt: state == .finished ? updatedAt : nil)
        }
    }

    public static var stateField:
        KeyPath<KeepTalkingExecutionQueueEntry, FieldProperty<KeepTalkingExecutionQueueEntry, KeepTalkingQueueState>>
    { \.$state }
    public static var updatedAtField:
        KeyPath<KeepTalkingExecutionQueueEntry, FieldProperty<KeepTalkingExecutionQueueEntry, Date>>
    { \.$updatedAt }
    public static var createdAtField:
        KeyPath<KeepTalkingExecutionQueueEntry, FieldProperty<KeepTalkingExecutionQueueEntry, Date>>
    { \.$createdAt }
    public static func signal(in queues: KeepTalkingQueues) -> KeepTalkingStoredStateSignal<[Snapshot]> {
        queues.execution
    }
}
