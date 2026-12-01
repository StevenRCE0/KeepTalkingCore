import Foundation
import NIOConcurrencyHelpers

final class KeepTalkingContextSyncSingleFlight: Sendable {
    private struct Flight: Sendable {
        let id: UUID
        let task: Task<Void, Never>
    }

    private struct State: Sendable {
        var flights: [UUID: Flight] = [:]
        var draining: [UUID: Flight] = [:]
        var isOpen = true
        var activeGeneration: UInt64?
    }

    private let state = NIOLockedValueBox(State())

    func run(
        for peer: UUID,
        generation: UInt64? = nil,
        operation: @escaping @Sendable () async -> Void
    ) async {
        guard
            let flight = state.withLockedValue({ state -> Flight? in
                guard
                    state.isOpen,
                    generation == nil || generation == state.activeGeneration
                else { return nil }
                if let flight = state.flights[peer] {
                    return flight
                }
                let predecessor = state.draining.removeValue(forKey: peer)?.task
                let flight = Flight(
                    id: UUID(),
                    task: Task {
                        if let predecessor {
                            await predecessor.value
                        }
                        guard !Task.isCancelled else { return }
                        await operation()
                    }
                )
                state.flights[peer] = flight
                return flight
            })
        else { return }

        await flight.task.value
        state.withLockedValue { state in
            if state.flights[peer]?.id == flight.id {
                state.flights[peer] = nil
            }
            if state.draining[peer]?.id == flight.id {
                state.draining[peer] = nil
            }
        }
    }

    func open(generation: UInt64? = nil) {
        state.withLockedValue { state in
            state.activeGeneration = generation
            state.isOpen = true
        }
    }

    func cancelAll() {
        let tasks = state.withLockedValue { state in
            state.isOpen = false
            state.activeGeneration = nil
            let tasks = state.flights.values.map(\.task)
            for (peer, flight) in state.flights {
                state.draining[peer] = flight
            }
            state.flights.removeAll()
            return tasks
        }
        tasks.forEach { $0.cancel() }
    }
}
