import Foundation
import NIOConcurrencyHelpers

/// Runs one catch-up at a time with each device. Coming online brings every
/// shared conversation at once; the one on screen goes first, then the rest in
/// the order the host gave.
public final class KeepTalkingCatchUpQueue: Sendable {
    private struct Waiting: Sendable {
        let contextID: UUID
        let turn: CheckedContinuation<Void, Never>
    }

    private struct State: Sendable {
        var onScreen: UUID?
        var rank: [UUID: Int] = [:]
        /// Devices with a catch-up running, and who waits for each, oldest first.
        var waiting: [UUID: [Waiting]] = [:]

        mutating func next(with node: UUID) -> Waiting? {
            guard var queue = waiting[node] else { return nil }
            guard
                let index = queue.indices.min(by: { rank(of: queue[$0].contextID) < rank(of: queue[$1].contextID) })
            else {
                waiting[node] = nil
                return nil
            }
            let next = queue.remove(at: index)
            waiting[node] = queue
            return next
        }

        private func rank(of contextID: UUID) -> Int {
            contextID == onScreen ? -1 : rank[contextID] ?? .max
        }
    }

    private let state = NIOLockedValueBox(State())

    func rank(_ contextIDs: [UUID]) {
        state.withLockedValue { state in
            for (index, contextID) in contextIDs.enumerated() { state.rank[contextID] = index }
        }
    }

    public var onScreen: UUID? {
        get { state.withLockedValue { $0.onScreen } }
        set { state.withLockedValue { $0.onScreen = newValue } }
    }

    func run(with node: UUID, for contextID: UUID, _ operation: () async -> Void) async {
        await withCheckedContinuation { turn in
            let isFree = state.withLockedValue { state in
                guard state.waiting[node] != nil else {
                    state.waiting[node] = []
                    return true
                }
                state.waiting[node]?.append(Waiting(contextID: contextID, turn: turn))
                return false
            }
            if isFree { turn.resume() }
        }
        await operation()
        state.withLockedValue { $0.next(with: node) }?.turn.resume()
    }
}
