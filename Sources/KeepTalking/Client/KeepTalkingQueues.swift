import FluentKit
import Foundation

/// The identity's AI queue, read back from the database after every change.
public final class KeepTalkingQueues: Sendable {
    public let ai: KeepTalkingStoredStateSignal<[KeepTalkingAgentRunSnapshot]>
    public let turnCompletions = KeepTalkingSignal<KeepTalkingAgentTurnCompletion>()
    let aiRunner = KeepTalkingAIQueueRunner()

    init(localStore: any KeepTalkingLocalStore) {
        ai = KeepTalkingStoredStateSignal([]) {
            try await KeepTalkingAIQueueEntry.query(on: localStore.database)
                .sort(\.$createdAt, .ascending)
                .all()
                .compactMap(\.snapshot)
        }
    }
}
