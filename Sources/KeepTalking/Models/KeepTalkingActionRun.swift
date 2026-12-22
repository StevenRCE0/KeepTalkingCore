import Foundation

/// One caller's use of one action on one device, now or a moment ago. The
/// caller's next call of the action amends it instead of adding another.
public struct KeepTalkingActionRun: Codable, Sendable, Equatable, Identifiable {
    public enum State: String, Codable, Sendable {
        case running, waitingForApproval, finished
    }

    public struct Use: Codable, Sendable, Hashable {
        public let targetNodeID: UUID
        public let callerNodeID: UUID
        public let actionID: UUID

        public init(targetNodeID: UUID, callerNodeID: UUID, actionID: UUID) {
            self.targetNodeID = targetNodeID
            self.callerNodeID = callerNodeID
            self.actionID = actionID
        }
    }

    /// Its ID is the call's request ID.
    public struct Call: Codable, Sendable, Equatable, Identifiable {
        public let id: UUID
        public let contextID: UUID
        public let agentTurnID: UUID?
        public let parameters: [String: String]
        public let startedAt: Date
        public var endedAt: Date?

        public init(
            id: UUID, contextID: UUID, agentTurnID: UUID? = nil, parameters: [String: String] = [:],
            startedAt: Date, endedAt: Date? = nil
        ) {
            self.id = id
            self.contextID = contextID
            self.agentTurnID = agentTurnID
            self.parameters = parameters
            self.startedAt = startedAt
            self.endedAt = endedAt
        }
    }

    public struct ID: Sendable, Hashable {
        public let use: Use
        public let slot: Int
    }

    static let keepsEarlier = 20

    public let use: Use
    /// Tells apart calls of the same use that run side by side.
    public internal(set) var slot: Int
    public internal(set) var state: State
    public internal(set) var call: Call
    /// Newest first.
    public internal(set) var earlier: [Call]

    public init(use: Use, slot: Int = 0, state: State, call: Call, earlier: [Call] = []) {
        self.use = use
        self.slot = slot
        self.state = state
        self.call = call
        self.earlier = earlier
    }

    public var id: ID { ID(use: use, slot: slot) }

    /// The run as its last call left it, before the current one.
    public var previous: KeepTalkingActionRun? {
        guard let last = earlier.first else { return nil }
        return KeepTalkingActionRun(
            use: use, slot: slot, state: .finished, call: last, earlier: Array(earlier.dropFirst()))
    }

    mutating func begin(_ next: Call) {
        keep([call])
        (call, state) = (next, .running)
    }

    mutating func keep(_ calls: [Call]) {
        earlier = Array((calls + earlier).sorted { $0.startedAt > $1.startedAt }.prefix(Self.keepsEarlier))
    }
}

extension [KeepTalkingActionRun] {
    /// Adds what the user's other devices report. A call this device made of one
    /// of them is in both lists, and this device's own word on it is newer.
    public func merging(_ reported: some Sequence<KeepTalkingActionRun>) -> [KeepTalkingActionRun] {
        var merged = self
        let known = Set(flatMap { [$0.call.id] + $0.earlier.map(\.id) })
        for var run in reported where !known.contains(run.call.id) {
            if let index = merged.firstIndex(where: { $0.id == run.id }), merged[index].state == .finished {
                merged[index] = run
                continue
            }
            while merged.contains(where: { $0.id == run.id }) { run.slot += 1 }
            merged.append(run)
        }
        var listed = Set(merged.filter { $0.state != .finished }.map(\.use))
        return merged.filter { $0.state != .finished || listed.insert($0.use).inserted }
    }
}
