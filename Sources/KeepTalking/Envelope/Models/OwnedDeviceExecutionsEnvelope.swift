import Foundation

/// The calls a device is running or ended a moment ago, for its owner's other
/// devices.
public struct KeepTalkingOwnedDeviceExecutions: Codable, Sendable, Equatable {
    public let revision: UInt64
    public let executions: [KeepTalkingExecutionQueueEntry.Snapshot]
}

extension KeepTalkingOwnedDeviceExecutions: KeepTalkingEnvelope {
    public static var kind: KeepTalkingEnvelopeKind { .ownedDeviceExecutions }
}
