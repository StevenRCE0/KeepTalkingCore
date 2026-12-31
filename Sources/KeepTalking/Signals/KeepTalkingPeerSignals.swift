import Foundation

public struct KeepTalkingPeerLifecycle: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case idle
        case starting
        case running
        case failed(String)
        case stopped
    }

    public var state: State
}

public enum KeepTalkingOwnedContextChange: Sendable, Equatable {
    case joined(KeepTalkingOwnedContextJoin)
    case renamed(UUID)
    case left(UUID)
}

public struct KeepTalkingPeerConnection: Sendable, Equatable {
    public let nodeID: UUID
    public let inviteID: UUID
    public let contextID: UUID?
    public let asInviter: Bool
}

public final class KeepTalkingPeerSignals: Sendable {
    public let lifecycle = KeepTalkingStateSignal<KeepTalkingPeerLifecycle>(.init(state: .idle))
    public let onlinePeerNodeIDs = KeepTalkingStateSignal<Set<UUID>>([])
    public let ownedContextChanges = KeepTalkingSignal<KeepTalkingOwnedContextChange>()
    /// Another of the user's devices changed a shared setting.
    public let preferenceChanges = KeepTalkingSignal<Void>()
    /// Another of the user's devices changed what something is called or how it looks.
    public let aliasChanges = KeepTalkingSignal<KeepTalkingAliasChange>()
    public let connections = KeepTalkingSignal<KeepTalkingPeerConnection>()
    public let invites = KeepTalkingStateSignal<KeepTalkingPeerInviteState>(.empty)
    public let inviteFailures = KeepTalkingSignal<KeepTalkingPeerInviteFailure>()
    public let ownedDeviceStates = KeepTalkingStateSignal<[UUID: KeepTalkingOwnedDeviceState]>([:])
    /// What the user's other devices are running, by device.
    public let ownedDeviceActionRuns = KeepTalkingStateSignal<[UUID: [KeepTalkingActionRun]]>([:])
    /// An action of this device whose settings another of the user's changed.
    public let hostedActionChanges = KeepTalkingSignal<UUID>()
    public let approvalSettlements = KeepTalkingSignal<KeepTalkingApprovalSettlement>()
    public let planShares = KeepTalkingSignal<KeepTalkingPlanShareDelivery>()
    public let log = KeepTalkingSignal<String>()
}
