import Foundation

/// One action call in use: running on this device, or asked of another one.
/// Its ID is the call's request ID.
public struct KeepTalkingActionRun: Codable, Sendable, Equatable, Identifiable {
    public enum State: String, Codable, Sendable {
        case running, waitingForApproval, finished
    }

    public let id: UUID
    public let contextID: UUID
    public let actionID: UUID
    public let callerNodeID: UUID
    public let targetNodeID: UUID
    public var state: State
    public let createdAt: Date
    public var endedAt: Date?
    public let parameters: [String: String]?

    public init(
        id: UUID, contextID: UUID, actionID: UUID, callerNodeID: UUID, targetNodeID: UUID, state: State,
        createdAt: Date, endedAt: Date? = nil, parameters: [String: String]? = nil
    ) {
        self.id = id
        self.contextID = contextID
        self.actionID = actionID
        self.callerNodeID = callerNodeID
        self.targetNodeID = targetNodeID
        self.state = state
        self.createdAt = createdAt
        self.endedAt = endedAt
        self.parameters = parameters
    }
}
