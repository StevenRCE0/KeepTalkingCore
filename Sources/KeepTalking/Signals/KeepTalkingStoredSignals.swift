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
    public let tagGrants: KeepTalkingTableSignal<KeepTalkingNodeRelationAliasRelation>
    public let peerIntents: KeepTalkingTableSignal<KeepTalkingPeerIntent>
    public let sideNotes: KeepTalkingTableSignal<KeepTalkingSideNote>
    /// Each conversation's thread boundaries, read for the conversations that are asked for.
    public let threadBoundaries: KeepTalkingStored<KeepTalkingBatchSignal<UUID, [KeepTalkingThreadBoundary]>>

    private let store: any KeepTalkingLocalStore

    init(store: any KeepTalkingLocalStore) {
        self.store = store
        nodes = .table(in: store, related: [KeepTalkingNodeRelation.self]) { $0.with(\.$outgoingNodeRelations) }
        contexts = .table(in: store)
        threads = .table(in: store)
        mappings = .table(in: store) { $0.filter(\.$deletedAt == nil) }
        actions = .table(in: store)
        grants = .table(in: store)
        tagGrants = .table(in: store)
        peerIntents = .table(in: store) { $0.sort(\.$createdAt, .descending) }
        sideNotes = .table(in: store)
        threadBoundaries = .entries(
            in: store, watching: [KeepTalkingThread.self, KeepTalkingContextMessage.self], isSame: { $0 == $1 },
            touched: { missed in
                var contexts: Set<UUID> = []
                switch missed[KeepTalkingThread.self] {
                    case .all:
                        return nil
                    case .rows(let ids) where !ids.isEmpty:
                        let threads = try await KeepTalkingThread.query(on: store.database)
                            .filter(\.$id ~~ ids).all()
                        guard threads.count == ids.count else { return nil }
                        contexts.formUnion(threads.map(\.$context.id))
                    case .rows:
                        break
                }
                switch missed[KeepTalkingContextMessage.self] {
                    case .all:
                        return nil
                    case .rows(let ids) where !ids.isEmpty:
                        let threads = try await KeepTalkingThread.query(on: store.database)
                            .group(.or) { group in
                                group.filter(\.$startMessage.$id ~~ ids)
                                group.filter(\.$endMessage.$id ~~ ids)
                            }
                            .all()
                        contexts.formUnion(threads.map(\.$context.id))
                    case .rows:
                        break
                }
                return contexts
            },
            read: { try await KeepTalkingMessagingActuator.threadBoundaries(in: $0)(store.database) }
        )
    }

    /// A window onto a conversation's messages, or onto the `scope` of it that a thread covers. Each call makes one;
    /// it follows the database for as long as it is kept.
    public func messages(
        in contextID: UUID,
        scope: KeepTalkingMessageRange = .all,
        pageSize: Int = 50,
        maxLoaded: Int = 200
    ) -> KeepTalkingMessageWindow {
        KeepTalkingMessageWindow(
            contextID: contextID, scope: scope, pageSize: pageSize, maxLoaded: maxLoaded, in: store)
    }
}
