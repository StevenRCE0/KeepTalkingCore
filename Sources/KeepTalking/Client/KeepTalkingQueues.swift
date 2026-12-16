import FluentKit
import Foundation
import NIOConcurrencyHelpers

/// The identity's queues, read back from the database after every change.
public final class KeepTalkingQueues: Sendable {
    public let ai: KeepTalkingStoredStateSignal<[KeepTalkingAgentRunSnapshot]>
    public let outbox: KeepTalkingStoredStateSignal<[KeepTalkingOutboxEntry.Snapshot]>
    public let execution: KeepTalkingStoredStateSignal<[KeepTalkingExecutionQueueEntry.Snapshot]>
    let aiRunner = KeepTalkingAIQueueRunner()
    /// How often each conversation's outbox was asked to drain. A send that
    /// fails compares it with before: its row was out of a drain's sight.
    let outboxDrains = NIOLockedValueBox<[UUID: Int]>([:])

    init(localStore: any KeepTalkingLocalStore) {
        ai = Self.signal(of: KeepTalkingAIQueueEntry.self, in: localStore)
        outbox = Self.signal(of: KeepTalkingOutboxEntry.self, in: localStore)
        execution = Self.signal(of: KeepTalkingExecutionQueueEntry.self, in: localStore)
    }

    private static func signal<Entry: KeepTalkingQueueEntry>(
        of _: Entry.Type, in localStore: any KeepTalkingLocalStore
    ) -> KeepTalkingStoredStateSignal<[Entry.Snapshot]> {
        KeepTalkingStoredStateSignal([]) {
            try await Entry.query(on: localStore.database)
                .sort(Entry.createdAtField, .ascending)
                .all()
                .compactMap(\.snapshot)
        }
    }
}
