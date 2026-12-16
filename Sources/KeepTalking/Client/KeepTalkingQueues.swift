import FluentKit
import Foundation

/// The identity's queues, read back from the database after every change.
public final class KeepTalkingQueues: Sendable {
    public let outbox: KeepTalkingStoredStateSignal<[KeepTalkingOutboxEntry.Snapshot]>

    init(localStore: any KeepTalkingLocalStore) {
        outbox = Self.signal(of: KeepTalkingOutboxEntry.self, in: localStore)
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
