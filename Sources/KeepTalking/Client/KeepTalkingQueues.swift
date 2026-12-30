import FluentKit
import Foundation

/// The identity's AI queue, as it is in the database.
public final class KeepTalkingQueues: Sendable {
    public let ai: KeepTalkingStored<KeepTalkingStateSignal<[KeepTalkingAgentRunSnapshot]>>
    public let turnCompletions = KeepTalkingSignal<KeepTalkingAgentTurnCompletion>()
    let aiRunner = KeepTalkingAIQueueRunner()

    init(localStore: any KeepTalkingLocalStore) {
        ai = KeepTalkingStored(KeepTalkingStateSignal([]), in: localStore, watching: [KeepTalkingAIQueueEntry.self]) {
            _, snapshots in
            snapshots.send(
                try await KeepTalkingAIQueueEntry.query(on: localStore.database)
                    .sort(\.$createdAt, .ascending)
                    .all()
                    .compactMap(\.snapshot)
            )
        }
    }
}
