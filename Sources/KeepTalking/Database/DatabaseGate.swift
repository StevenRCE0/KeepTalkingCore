import Foundation
import NIOConcurrencyHelpers

/// Admission gate for a single store: caps concurrent operations per lane,
/// serializes writers, and dispatches waiting requests highest-urgency-first.
/// While `activity` is paused it grants nothing.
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
    private let activity: KeepTalkingDatabaseActivity
    private let state = NIOLockedValueBox(State())

    init(connections: Int, activity: KeepTalkingDatabaseActivity = .shared) {
        let count = max(1, connections)
        self.total = count
        self.nonInteractiveCap = max(1, count - 1)
        self.utilityCap = max(1, count / 2)
        self.activity = activity
        activity.onResume(of: gateID) { [weak self] in self?.grantWaiters() }
    }

    deinit {
        activity.onResume(of: gateID, nil)
    }

    func snapshot() -> Snapshot {
        state.withLockedValue {
            var current = $0.snapshot
            current.waiting = $0.waiters.count
            return current
        }
    }

    func withPermit<T>(
        isWrite: Bool,
        _ operation: () async throws -> T
    ) async rethrows -> T {
        let permit = await acquire(lane: .current, isWrite: isWrite)
        defer { release(permit) }
        return try await withHeldPermit(isWrite: isWrite) { try await operation() }
    }

    func tryAcquire(lane: KeepTalkingDatabaseLane, isWrite: Bool) -> Permit? {
        state.withLockedValue { grant(lane: lane, isWrite: isWrite, in: &$0.snapshot) }
    }

    func acquire(lane: KeepTalkingDatabaseLane, isWrite: Bool) async -> Permit {
        if let permit = tryAcquire(lane: lane, isWrite: isWrite) {
            return permit
        }
        return await withCheckedContinuation { continuation in
            let immediate = state.withLockedValue { state -> Permit? in
                if let permit = grant(lane: lane, isWrite: isWrite, in: &state.snapshot) {
                    return permit
                }
                state.waiters.append(
                    Waiter(lane: lane, isWrite: isWrite, continuation: continuation)
                )
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            } else {
                activity.reportWaiting()
            }
        }
    }

    func release(_ permit: Permit) {
        let leavesWaiters = grantWaiters { state in
            state.snapshot.adjust(permit.lane, delta: -1)
            if permit.isWrite { state.snapshot.writerHeld = false }
        }
        activity.end()
        if leavesWaiters { activity.reportWaiting() }
    }

    @discardableResult
    private func grantWaiters(after change: (inout State) -> Void = { _ in }) -> Bool {
        let (grants, leavesWaiters) = state.withLockedValue { state in
            change(&state)
            var ready: [(Waiter, Permit)] = []
            while let index = nextEligibleWaiterIndex(in: state) {
                let waiter = state.waiters[index]
                guard let permit = grant(lane: waiter.lane, isWrite: waiter.isWrite, in: &state.snapshot) else { break }
                state.waiters.remove(at: index)
                ready.append((waiter, permit))
            }
            return (ready, !state.waiters.isEmpty)
        }
        for (waiter, permit) in grants {
            waiter.continuation.resume(returning: permit)
        }
        return leavesWaiters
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
    ) -> Permit? {
        guard canRun(lane: lane, isWrite: isWrite, in: snapshot), activity.begin() else { return nil }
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
