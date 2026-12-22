import Foundation

/// Why a person or their settings kept a call from going through. It holds for
/// the whole agent run: the run gets one last reply and ends.
public enum KeepTalkingActionCallRefusal: String, Codable, Sendable, Equatable, LocalizedError {
    case denied
    case stopped
    case unanswered
    /// Turned off or unshared after the run was offered it.
    case revoked

    public var errorDescription: String? {
        switch self {
            case .denied: "The person asked denied this call."
            case .stopped: "A person stopped this call."
            case .unanswered: "Nobody answered the request to approve this call."
            case .revoked: "The action was turned off, or is no longer shared with the caller."
        }
    }
}

public enum KeepTalkingActionCallOutcome: Codable, Sendable, Equatable {
    case done
    /// The reason is nil when the call's content explains it.
    case failed(reason: String?)
    case refused(KeepTalkingActionCallRefusal)

    init(_ error: any Error) {
        self =
            (error as? KeepTalkingActionCallRefusal).map(Self.refused)
            ?? .failed(reason: error.localizedDescription)
    }

    public var refusal: KeepTalkingActionCallRefusal? {
        if case .refused(let refusal) = self { refusal } else { nil }
    }

    public var reason: String? {
        switch self {
            case .done: nil
            case .failed(let reason): reason
            case .refused(let refusal): refusal.errorDescription
        }
    }

    /// How every agent is told.
    var agentFields: [String: Any] {
        let name =
            switch self {
                case .done: "done"
                case .failed: "failed"
                case .refused: "refused"
            }
        var fields: [String: Any] = ["outcome": name]
        if let reason { fields["reason"] = reason }
        return fields
    }
}
