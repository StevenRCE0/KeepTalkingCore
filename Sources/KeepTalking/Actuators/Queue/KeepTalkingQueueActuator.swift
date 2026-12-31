import FluentKit
import Foundation

/// Every change to an AI queue row: one transaction, then a refresh of the
/// queue's signal.
public enum KeepTalkingQueueActuator {
    @KeepTalkingOperation
    private static func enqueue(
        _ kt: any KeepTalkingOperationContext,
        _ entry: KeepTalkingAIQueueEntry
    ) async throws {
        try await entry.create(on: kt.database)
        try? await kt.queues.ai.caughtUp()
    }

    /// Moves the row to `state` if it's still in one of `states`, and returns
    /// it; nil when something else moved it first.
    @discardableResult
    @KeepTalkingOperation
    private static func move(
        _ kt: any KeepTalkingOperationContext,
        _ id: UUID,
        from states: Set<KeepTalkingQueueState>,
        to state: KeepTalkingQueueState,
        change: @escaping @Sendable (KeepTalkingAIQueueEntry) -> Void = { _ in }
    ) async throws -> KeepTalkingAIQueueEntry? {
        let moved = try await kt.database.transaction { db -> KeepTalkingAIQueueEntry? in
            // Write first: a transaction that reads before it writes can be
            // refused when another one commits in between.
            try await KeepTalkingAIQueueEntry.query(on: db)
                .filter(\.$id == id)
                .set(\.$updatedAt, to: Date())
                .update()
            guard
                let entry = try await KeepTalkingAIQueueEntry.query(on: db)
                    .filter(\.$id == id)
                    .filter(\.$state ~~ Array(states))
                    .first()
            else { return nil }
            entry.state = state
            if state != .failed { entry.errorMessage = nil }
            change(entry)
            try await entry.save(on: db)
            return entry
        }
        if moved != nil { try? await kt.queues.ai.caughtUp() }
        return moved
    }

    /// Changes a row without moving it.
    @KeepTalkingOperation
    private static func update(
        _ kt: any KeepTalkingOperationContext,
        _ id: UUID,
        change: @escaping @Sendable (KeepTalkingAIQueueEntry) -> Void
    ) async throws {
        try await kt.database.transaction { db in
            try await KeepTalkingAIQueueEntry.query(on: db)
                .filter(\.$id == id)
                .set(\.$updatedAt, to: Date())
                .update()
            guard let entry = try await KeepTalkingAIQueueEntry.find(id, on: db) else { return }
            change(entry)
            try await entry.save(on: db)
        }
        try? await kt.queues.ai.caughtUp()
    }

    /// Deletes the row and returns it; nil when it's already gone.
    @discardableResult
    @KeepTalkingOperation
    private static func finish(
        _ kt: any KeepTalkingOperationContext,
        _ id: UUID
    ) async throws -> KeepTalkingAIQueueEntry? {
        let finished = try await kt.database.transaction { db -> KeepTalkingAIQueueEntry? in
            try await KeepTalkingAIQueueEntry.query(on: db)
                .filter(\.$id == id)
                .set(\.$updatedAt, to: Date())
                .update()
            guard let entry = try await KeepTalkingAIQueueEntry.find(id, on: db) else { return nil }
            try await entry.delete(on: db)
            return entry
        }
        if finished != nil { try? await kt.queues.ai.caughtUp() }
        return finished
    }

    /// Whatever a stopped process left behind waits again.
    @KeepTalkingOperation
    private static func recover(
        _ kt: any KeepTalkingOperationContext,
        from states: Set<KeepTalkingQueueState>
    ) async throws {
        try await KeepTalkingAIQueueEntry.query(on: kt.database)
            .filter(\.$state ~~ Array(states))
            .set(\.$state, to: .waiting)
            .set(\.$updatedAt, to: Date())
            .update()
        try? await kt.queues.ai.caughtUp()
    }
}
