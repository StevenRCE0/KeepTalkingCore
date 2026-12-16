import FluentKit
import Foundation

/// The identity's queues, read back from the database after every change.
public final class KeepTalkingQueues: Sendable {
    public let ai: KeepTalkingStoredStateSignal<[KeepTalkingAgentRunSnapshot]>
    public let outbox: KeepTalkingStoredStateSignal<[KeepTalkingOutboxEntry.Snapshot]>
    public let execution: KeepTalkingStoredStateSignal<[KeepTalkingExecutionQueueEntry.Snapshot]>
    let aiRunner = KeepTalkingAIQueueRunner()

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
