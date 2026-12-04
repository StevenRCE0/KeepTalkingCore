import Foundation
import NIOConcurrencyHelpers

/// Admission gate for a single store: caps concurrent operations per lane,
/// serializes writers, and dispatches waiting requests highest-urgency-first.
final class DatabaseGate: Sendable {
    enum HeldPermit: Sendable {
        case read
        case write
    }

    @TaskLocal static var heldPermits: [ObjectIdentifier: HeldPermit] = [:]

    var gateID: ObjectIdentifier { ObjectIdentifier(self) }

    func hasPermit(forWrite isWrite: Bool) -> Bool {
        guard let held = Self.heldPermits[gateID] else { return false }
        return !isWrite || held == .write
    }

    func withHeldPermit<T>(isWrite: Bool, _ operation: () throws -> T) rethrows -> T {
        var next = Self.heldPermits
        if isWrite || next[gateID] == nil {
            next[gateID] = isWrite ? .write : .read
        }
        return try Self.$heldPermits.withValue(next, operation: operation)
    }

    func withHeldPermit<T>(
        isWrite: Bool,
        _ operation: nonisolated(nonsending) () async throws -> T
    ) async rethrows -> T {
        var next = Self.heldPermits
        if isWrite || next[gateID] == nil {
            next[gateID] = isWrite ? .write : .read
        }
        return try await Self.$heldPermits.withValue(next, operation: operation)
    }

    struct Permit: Sendable {
        let lane: KeepTalkingDatabaseLane
        let isWrite: Bool
    }

    struct Snapshot: Sendable, Equatable {
        var interactive = 0
        var utility = 0
        var background = 0
        var waiting = 0
        var writerHeld = false

        mutating func adjust(_ lane: KeepTalkingDatabaseLane, delta: Int) {
            switch lane {
                case .interactive: interactive += delta
                case .utility: utility += delta
                case .background: background += delta
            }
        }

        func count(for lane: KeepTalkingDatabaseLane) -> Int {
            switch lane {
                case .interactive: interactive
                case .utility: utility
                case .background: background
            }
        }
    }

    private struct Waiter {
        let lane: KeepTalkingDatabaseLane
        let isWrite: Bool
        let continuation: CheckedContinuation<Permit, Never>
    }

    private struct State {
        var snapshot = Snapshot()
        var waiters: [Waiter] = []
    }

    private let total: Int
    private let nonInteractiveCap: Int
    private let utilityCap: Int
    private let backgroundCap = 1
    private let onBegin: @Sendable () -> Void
    private let onEnd: @Sendable () -> Void
    private let state = NIOLockedValueBox(State())

    init(
        connections: Int,
        onBegin: @escaping @Sendable () -> Void = KeepTalkingDatabaseActivity.begin,
        onEnd: @escaping @Sendable () -> Void = KeepTalkingDatabaseActivity.end
    ) {
        let count = max(1, connections)
        self.total = count
        self.nonInteractiveCap = max(1, count - 1)
        self.utilityCap = max(1, count / 2)
        self.onBegin = onBegin
        self.onEnd = onEnd
    }

    func snapshot() -> Snapshot {
        state.withLockedValue {
            var current = $0.snapshot
            current.waiting = $0.waiters.count
            return current
        }
    }

    func tryAcquire(lane: KeepTalkingDatabaseLane, isWrite: Bool) -> Permit? {
        let permit = state.withLockedValue { state -> Permit? in
            guard canRun(lane: lane, isWrite: isWrite, in: state.snapshot) else { return nil }
            return grant(lane: lane, isWrite: isWrite, in: &state.snapshot)
        }
        if permit != nil { onBegin() }
        return permit
    }

    func acquire(lane: KeepTalkingDatabaseLane, isWrite: Bool) async -> Permit {
        if let permit = tryAcquire(lane: lane, isWrite: isWrite) {
            return permit
        }
        return await withCheckedContinuation { continuation in
            let immediate = state.withLockedValue { state -> Permit? in
                if canRun(lane: lane, isWrite: isWrite, in: state.snapshot) {
                    return grant(lane: lane, isWrite: isWrite, in: &state.snapshot)
                }
                state.waiters.append(
                    Waiter(lane: lane, isWrite: isWrite, continuation: continuation)
                )
                return nil
            }
            if let immediate {
                onBegin()
                continuation.resume(returning: immediate)
            }
        }
    }

    func release(_ permit: Permit) {
        let grants = state.withLockedValue { state -> [(Waiter, Permit)] in
            state.snapshot.adjust(permit.lane, delta: -1)
            if permit.isWrite { state.snapshot.writerHeld = false }

            var ready: [(Waiter, Permit)] = []
            while let index = nextEligibleWaiterIndex(in: state) {
                let waiter = state.waiters.remove(at: index)
                let granted = grant(
                    lane: waiter.lane,
                    isWrite: waiter.isWrite,
                    in: &state.snapshot
                )
                ready.append((waiter, granted))
            }
            return ready
        }
        for _ in grants { onBegin() }
        for (waiter, granted) in grants {
            waiter.continuation.resume(returning: granted)
        }
        onEnd()
    }

    private func laneCap(_ lane: KeepTalkingDatabaseLane) -> Int {
        switch lane {
            case .interactive: total
            case .utility: utilityCap
            case .background: backgroundCap
        }
    }

    private func canRun(
        lane: KeepTalkingDatabaseLane,
        isWrite: Bool,
        in snapshot: Snapshot
    ) -> Bool {
        let running = snapshot.interactive + snapshot.utility + snapshot.background
        guard running < total else { return false }
        guard snapshot.count(for: lane) < laneCap(lane) else { return false }
        if lane != .interactive {
            guard snapshot.utility + snapshot.background < nonInteractiveCap else { return false }
        }
        return !(isWrite && snapshot.writerHeld)
    }

    private func grant(
        lane: KeepTalkingDatabaseLane,
        isWrite: Bool,
        in snapshot: inout Snapshot
    ) -> Permit {
        snapshot.adjust(lane, delta: 1)
        if isWrite { snapshot.writerHeld = true }
        return Permit(lane: lane, isWrite: isWrite)
    }

    /// Selects the lowest-rawValue (most urgent) eligible waiter in FIFO order.
    private func nextEligibleWaiterIndex(in state: State) -> Int? {
        var bestIndex: Int?
        var bestLane: KeepTalkingDatabaseLane?
        for (index, waiter) in state.waiters.enumerated() {
            guard canRun(lane: waiter.lane, isWrite: waiter.isWrite, in: state.snapshot) else {
                continue
            }
            if let currentBest = bestLane, waiter.lane >= currentBest {
                continue
            }
            bestIndex = index
            bestLane = waiter.lane
            if bestLane == .interactive { break }
        }
        return bestIndex
    }
}
