import Foundation

public enum KeepTalkingExecutorRegistration: Sendable, Equatable {
    case idle
    case registering(source: String, name: String, completed: Int, total: Int)
    case finalizing
}

public struct KeepTalkingBlobAvailabilityChange: Sendable, Equatable {
    public let contextID: UUID
    public let blobID: String

    public init(contextID: UUID, blobID: String) {
        self.contextID = contextID
        self.blobID = blobID
    }
}

public struct KeepTalkingAgentRunCompletion: Sendable, Equatable {
    public let contextID: UUID
    public let errorDescription: String?

    public init(contextID: UUID, errorDescription: String?) {
        self.contextID = contextID
        self.errorDescription = errorDescription
    }
}
