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

    init(store: any KeepTalkingLocalStore) {
        nodes = .table(in: store, related: [KeepTalkingNodeRelation.self]) { $0.with(\.$outgoingNodeRelations) }
        contexts = .table(in: store)
        threads = .table(in: store)
        mappings = .table(in: store) { $0.filter(\.$deletedAt == nil) }
        actions = .table(in: store)
        grants = .table(in: store)
        peerIntents = .table(in: store) { $0.sort(\.$createdAt, .descending) }
    }
}
