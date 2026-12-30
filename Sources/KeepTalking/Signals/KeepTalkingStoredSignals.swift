import FluentKit
import Foundation

/// What an identity keeps in its database, as signals.
public final class KeepTalkingStoredSignals: Sendable {
    public let nodes: KeepTalkingTableSignal<KeepTalkingNode>
    public let contexts: KeepTalkingTableSignal<KeepTalkingContext>
    public let threads: KeepTalkingTableSignal<KeepTalkingThread>
    public let mappings: KeepTalkingTableSignal<KeepTalkingMapping>
    public let actions: KeepTalkingTableSignal<KeepTalkingAction>
    public let grants: KeepTalkingTableSignal<KeepTalkingNodeRelationActionRelation>
    public let peerIntents: KeepTalkingTableSignal<KeepTalkingPeerIntent>
    public let sideNotes: KeepTalkingTableSignal<KeepTalkingSideNote>
    /// Each conversation's thread boundaries, read for the conversations that are asked for.
    public let threadBoundaries: KeepTalkingStored<KeepTalkingBatchSignal<UUID, [KeepTalkingThreadBoundary]>>

    init(store: any KeepTalkingLocalStore) {
        nodes = .table(in: store, related: [KeepTalkingNodeRelation.self]) { $0.with(\.$outgoingNodeRelations) }
        contexts = .table(in: store)
        threads = .table(in: store)
        mappings = .table(in: store) { $0.filter(\.$deletedAt == nil) }
        actions = .table(in: store)
        grants = .table(in: store)
        peerIntents = .table(in: store) { $0.sort(\.$createdAt, .descending) }
        sideNotes = .table(in: store)
        threadBoundaries = .entries(
            in: store, watching: [KeepTalkingThread.self], isSame: { $0 == $1 },
            touched: { missed in
                guard case .rows(let ids) = missed[KeepTalkingThread.self] else { return nil }
                let threads = try await KeepTalkingThread.query(on: store.database).filter(\.$id ~~ ids).all()
                return threads.count == ids.count ? Set(threads.map(\.$context.id)) : nil
            },
            read: { try await KeepTalkingMessagingActuator.threadBoundaries(in: $0)(store.database) }
        )
    }
}
