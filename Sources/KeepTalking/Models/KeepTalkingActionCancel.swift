import Foundation

public enum KeepTalkingActionCancelReason: String, Codable, Sendable {
    case userCancelled
    case runAborted
    case timeout
    case upstreamCancelled
}
