import FluentKit
import Foundation

/// Every change to a queue row: one transaction, then a refresh of the
/// queue's signal.
public enum KeepTalkingQueueActuator {
    @KeepTalkingOperation
    private static func enqueue<Entry: KeepTalkingQueueEntry>(
        _ kt: any KeepTalkingOperationContext,
        _ entry: Entry
    ) async throws {
        try await entry.create(on: kt.database)
        await Entry.signal(in: kt.queues).refresh()
    }

    /// Moves the row to `state` if it's still in one of `states`, and returns
    /// it; nil when something else moved it first.
    @discardableResult
    @KeepTalkingOperation
    private static func move<Entry: KeepTalkingQueueEntry>(
        _ kt: any KeepTalkingOperationContext,
        _ id: UUID,
        of type: Entry.Type,
        from states: Set<KeepTalkingQueueState>,
        to state: KeepTalkingQueueState,
        change: @escaping @Sendable (Entry) -> Void = { _ in }
    ) async throws -> Entry? {
        let moved = try await kt.database.transaction { db -> Entry? in
            // Write first: a transaction that reads before it writes can be
            // refused when another one commits in between.
            try await Entry.query(on: db)
                .filter(\._$id == id)
                .set(Entry.updatedAtField, to: Date())
                .update()
            guard
                let entry = try await Entry.query(on: db)
                    .filter(\._$id == id)
                    .filter(Entry.stateField ~~ Array(states))
                    .first()
            else { return nil }
            entry.state = state
            if state == .running, entry.startedAt == nil { entry.startedAt = Date() }
            if state != .failed { entry.errorMessage = nil }
            change(entry)
            try await entry.save(on: db)
            return entry
        }
        if moved != nil { await Entry.signal(in: kt.queues).refresh() }
        return moved
    }

    /// Changes a row without moving it.
    @KeepTalkingOperation
    private static func update<Entry: KeepTalkingQueueEntry>(
        _ kt: any KeepTalkingOperationContext,
        _ id: UUID,
        of type: Entry.Type,
        change: @escaping @Sendable (Entry) -> Void
    ) async throws {
        try await kt.database.transaction { db in
            try await Entry.query(on: db)
                .filter(\._$id == id)
                .set(Entry.updatedAtField, to: Date())
                .update()
            guard let entry = try await Entry.find(id, on: db) else { return }
            change(entry)
            try await entry.save(on: db)
        }
        await Entry.signal(in: kt.queues).refresh()
    }

    /// Deletes the row and returns it; nil when it's already gone.
    @discardableResult
    @KeepTalkingOperation
    private static func finish<Entry: KeepTalkingQueueEntry>(
        _ kt: any KeepTalkingOperationContext,
        _ id: UUID,
        of type: Entry.Type
    ) async throws -> Entry? {
        let finished = try await kt.database.transaction { db -> Entry? in
            try await Entry.query(on: db)
                .filter(\._$id == id)
                .set(Entry.updatedAtField, to: Date())
                .update()
            guard let entry = try await Entry.find(id, on: db) else { return nil }
            try await entry.delete(on: db)
            return entry
        }
        if finished != nil { await Entry.signal(in: kt.queues).refresh() }
        return finished
    }

    @KeepTalkingOperation
    private static func clear<Entry: KeepTalkingQueueEntry>(
        _ kt: any KeepTalkingOperationContext,
        _ type: Entry.Type,
        in states: Set<KeepTalkingQueueState>,
        updatedBefore date: Date
    ) async throws {
        try await Entry.query(on: kt.database)
            .filter(Entry.stateField ~~ Array(states))
            .filter(Entry.updatedAtField < date)
            .delete()
        await Entry.signal(in: kt.queues).refresh()
    }

    /// Moves whatever a stopped process left behind.
    @KeepTalkingOperation
    private static func recover<Entry: KeepTalkingQueueEntry>(
        _ kt: any KeepTalkingOperationContext,
        _ type: Entry.Type,
        from states: Set<KeepTalkingQueueState>,
        to state: KeepTalkingQueueState
    ) async throws {
        try await Entry.query(on: kt.database)
            .filter(Entry.stateField ~~ Array(states))
            .set(Entry.stateField, to: state)
            .set(Entry.updatedAtField, to: Date())
            .update()
        await Entry.signal(in: kt.queues).refresh()
    }
}
