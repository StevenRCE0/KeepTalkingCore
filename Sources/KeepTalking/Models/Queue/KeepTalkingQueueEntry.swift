import FluentKit
import Foundation

public enum KeepTalkingQueueState: String, Codable, Sendable, CaseIterable {
    case waiting
    case waitingForApproval
    case running
    /// Started, and waiting for an answer from elsewhere.
    case parked
    /// Was running when the app stopped.
    case interrupted
    case failed
    case finished
}

/// A row in one of the identity's queues. Only `KeepTalkingQueueActuator`
/// writes these tables.
public protocol KeepTalkingQueueEntry: Model, Sendable where IDValue == UUID {
    associatedtype Snapshot: Sendable, Equatable, Identifiable where Snapshot.ID == UUID

    var state: KeepTalkingQueueState { get set }
    var startedAt: Date? { get set }
    var errorMessage: String? { get set }
    var updatedAt: Date { get set }
    var snapshot: Snapshot? { get }

    static var stateField: KeyPath<Self, FieldProperty<Self, KeepTalkingQueueState>> { get }
    static var updatedAtField: KeyPath<Self, FieldProperty<Self, Date>> { get }
    static var createdAtField: KeyPath<Self, FieldProperty<Self, Date>> { get }
    static func signal(in queues: KeepTalkingQueues) -> KeepTalkingStoredStateSignal<[Snapshot]>
}
