import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

/// Shared aliases on the wire: the scoped one through context sync to every
/// member, the global one in node status to trusted members only, each
/// kept on arrival as a suggestion — and its avatar pulled like any blob.
struct AliasSharingWireTests {
    private struct Node {
        let store: KeepTalkingInMemoryStore
        let client: KeepTalkingClient
        let nodeID: UUID
        var database: any Database { store.database }
    }

    private let contextID = UUID()

    // MARK: - Scoped, through context sync

    @Test("a scoped alias reaches members by push and on the summary exchange, both ways")
    func scopedAliasReachesMembers() async throws {
        let alice = try await makeNode()
        let bob = try await makeNode()
        try await know([alice, bob])
        try await KeepTalkingNodesActuator.setAlias(
            "Ada", for: .node(alice.nodeID), scopeContextID: contextID)(alice.database)

        try await withKeepTalkingClient(alice.client) { kt in
            let push = try await KeepTalkingNodesActuator.ownAliasPush()(kt)
            #expect(push.alias.name == "Ada")
            #expect(push.alias.contextID == contextID)
            try await withKeepTalkingClient(bob.client) { kt in
                try await KeepTalkingSyncActuator.handleIncomingContextSyncEnvelope(.aliasPush(push))(kt)
                #expect(try await suggestion(on: bob, from: alice, in: contextID)?.alias.name == "Ada")
                #expect(try await suggestion(on: bob, from: alice, in: nil) == nil)

                // The summary exchange carries the requester's alias up and the
                // responder's back.
                try await KeepTalkingNodesActuator.setAlias(
                    "Bea", for: .node(bob.nodeID), scopeContextID: contextID)(bob.database)
                try await KeepTalkingNodesActuator.setAlias(
                    "Adeline", for: .node(alice.nodeID), scopeContextID: contextID)(alice.database)
                let alias = try await KeepTalkingNodesActuator.ownScopedAlias()(kt)
                let result = try await withKeepTalkingClient(alice.client) { kt in
                    try await KeepTalkingSyncActuator.executeContextSyncSummaryRequest(
                        KeepTalkingContextSyncSummaryRequest(
                            context: contextID,
                            requester: bob.nodeID,
                            recipient: alice.nodeID,
                            alias: alias
                        )
                    )(kt)
                }
                #expect(result.alias?.name == "Adeline")
                #expect(try await suggestion(on: alice, from: bob, in: contextID)?.alias.name == "Bea")

                try await KeepTalkingSyncActuator.absorbSummarySets(
                    result,
                    pages: pages(from: alice)
                )(kt)
            }
            #expect(try await suggestion(on: bob, from: alice, in: contextID)?.alias.name == "Adeline")
        }
    }

    @Test("not sharing the scoped alias here sends an empty one, which clears it")
    func scopedSharingOffClears() async throws {
        let alice = try await makeNode()
        let bob = try await makeNode()
        try await know([alice, bob])
        try await KeepTalkingNodesActuator.setAlias(
            "Ada", for: .node(alice.nodeID), scopeContextID: contextID)(alice.database)
        let firstPush = try await withKeepTalkingClient(alice.client) { kt in
            try await KeepTalkingNodesActuator.ownAliasPush()(kt)
        }
        try await withKeepTalkingClient(bob.client) { kt in
            try await KeepTalkingSyncActuator.handleIncomingContextSyncEnvelope(.aliasPush(firstPush))(kt)
        }
        #expect(try await suggestion(on: bob, from: alice, in: contextID) != nil)

        try await KeepTalkingNodesActuator.setAliasShared(
            false, .scoped, in: contextID, localNodeID: alice.nodeID)(alice.database)
        try await withKeepTalkingClient(alice.client) { kt in
            let push = try await KeepTalkingNodesActuator.ownAliasPush()(kt)
            #expect(push.alias.isEmpty)
            try await withKeepTalkingClient(bob.client) { kt in
                try await KeepTalkingSyncActuator.handleIncomingContextSyncEnvelope(.aliasPush(push))(kt)
            }
            #expect(try await suggestion(on: bob, from: alice, in: contextID) == nil)
        }
    }

    // MARK: - Global, in node status

    @Test("the global alias rides node status only to trusted recipients, where it's shared")
    func globalAliasOnlyToTrusted() async throws {
        let alice = try await makeNode()
        let bob = UUID()
        let carol = UUID()
        try await saveNodes([bob, carol], on: alice.database)
        try await relate(alice.nodeID, to: bob, .trusted, on: alice.database)
        try await relate(alice.nodeID, to: carol, .seen, on: alice.database)
        try await KeepTalkingNodesActuator.setAlias("Ada", for: .node(alice.nodeID))(alice.database)

        let toBob = try await status(from: alice, to: bob)
        #expect(toBob.alias?.name == "Ada")
        #expect(toBob.alias?.contextID == nil)
        #expect(toBob.alias?.revision == toBob.revision)
        #expect(try await status(from: alice, to: carol).alias == nil)

        // Not shared in this context: nothing said, so nothing cleared.
        try await KeepTalkingNodesActuator.setAliasShared(
            false, .global, in: contextID, localNodeID: alice.nodeID)(alice.database)
        #expect(try await status(from: alice, to: bob).alias == nil)
    }

    @Test("a status's global alias is kept only sealed, and from a node the user trusts")
    func globalAliasNeedsSealAndTrust() async throws {
        let alice = try await makeNode()
        let bob = try await makeNode()
        let carol = try await makeNode()
        try await know([alice, bob, carol])
        for recipient in [bob, carol] {
            try await relate(alice.nodeID, to: recipient.nodeID, .trusted, on: alice.database)
        }
        try await relate(bob.nodeID, to: alice.nodeID, .trusted, on: bob.database)
        try await KeepTalkingNodesActuator.setAlias("Ada", for: .node(alice.nodeID))(alice.database)

        try await withKeepTalkingClient(bob.client) { kt in
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(
                try await status(from: alice, to: bob.nodeID)
            )(kt)
            #expect(try await suggestion(on: bob, from: alice, in: nil) == nil)

            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(
                try await status(from: alice, to: bob.nodeID),
                sealed: true
            )(kt)
            #expect(try await suggestion(on: bob, from: alice, in: nil)?.alias.name == "Ada")

            // Carol doesn't trust Alice back.
            try await withKeepTalkingClient(carol.client) { kt in
                try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(
                    try await status(from: alice, to: carol.nodeID),
                    sealed: true
                )(kt)
            }
            #expect(try await suggestion(on: carol, from: alice, in: nil) == nil)
        }
    }

    @Test("once the global alias is gone, an empty one goes out and clears it")
    func deletedGlobalAliasClears() async throws {
        let alice = try await makeNode()
        let bob = try await makeNode()
        try await know([alice, bob])
        try await relate(alice.nodeID, to: bob.nodeID, .trusted, on: alice.database)
        try await relate(bob.nodeID, to: alice.nodeID, .trusted, on: bob.database)
        try await KeepTalkingNodesActuator.setAlias("Ada", for: .node(alice.nodeID))(alice.database)
        try await withKeepTalkingClient(bob.client) { kt in
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(
                try await status(from: alice, to: bob.nodeID),
                sealed: true
            )(kt)
            #expect(try await suggestion(on: bob, from: alice, in: nil) != nil)

            try await KeepTalkingNodesActuator.setAlias(nil, for: .node(alice.nodeID))(alice.database)
            let cleared = try await status(from: alice, to: bob.nodeID)
            #expect(cleared.alias?.isEmpty == true)
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(cleared, sealed: true)(kt)
            #expect(try await suggestion(on: bob, from: alice, in: nil) == nil)
        }
    }

    // MARK: - Avatars

    @Test("a shared avatar is asked for, offered by its holder, and pulled in chunks")
    func avatarIsPulled() async throws {
        let aliceRoom = FakeMultiplexer()
        let bobRoom = FakeMultiplexer()
        let alice = try await makeNode()
        let bob = try await makeNode()
        try await know([alice, bob])
        try await alice.client.activate(on: aliceRoom)
        try await bob.client.activate(on: bobRoom)

        let avatar = Data("an avatar".utf8)
        let blobID = try await KeepTalkingTransferActuator.storeBlob(
            avatar,
            mimeType: "image/png",
            pathExtension: "png",
            blobStore: alice.client.blobStore
        )(alice.database)
        try await KeepTalkingNodesActuator.setAppearance(
            KeepTalkingMappingAppearance(avatar: .init(blobID: blobID)),
            for: .node(alice.nodeID),
            scopeContextID: contextID,
            blobStore: alice.client.blobStore
        )(alice.database)

        try await withKeepTalkingClient(alice.client) { kt in
            let push = try await KeepTalkingNodesActuator.ownAliasPush()(kt)
            #expect(push.alias.appearance?.avatar?.blobID == blobID)
            try await withKeepTalkingClient(bob.client) { kt in
                try await KeepTalkingSyncActuator.handleIncomingContextSyncEnvelope(.aliasPush(push))(kt)
                #expect(try await KeepTalkingNodesActuator.missingAvatarBlobIDs()(kt) == [blobID])
            }

            let wanted = try #require(
                blobEnvelopes(bobRoom).first {
                    if case .wanted(let items) = $0.step { return items.contains(.attachment(blobID: blobID)) }
                    return false
                })
            #expect(wanted.recipient == nil)

            // Alice holds it, so she offers it to Bob…
            await KeepTalkingTransferActuator.handleBlobTransferEnvelope(wanted)(kt)
            let offer = try #require(
                blobEnvelopes(aliceRoom).first {
                    if case .offer = $0.step { return $0.recipient == bob.nodeID }
                    return false
                })
            #expect(
                offer.step
                    == .offer([
                        .init(
                            item: .attachment(blobID: blobID),
                            byteCount: avatar.count,
                            mimeType: "image/png",
                            pathExtension: "png"
                        )
                    ]))

            // …and Bob pulls it from her.
            await withKeepTalkingClient(bob.client) { kt in
                await KeepTalkingTransferActuator.handleBlobTransferEnvelope(offer)(kt)
            }
            let pull = try #require(
                blobEnvelopes(bobRoom).first {
                    guard $0.recipient == alice.nodeID, case .pull(.attachment(blobID: blobID), 0, _) = $0.step
                    else { return false }
                    return true
                })

            // …she answers with its chunks, to Bob alone…
            await KeepTalkingTransferActuator.handleBlobTransferEnvelope(pull)(kt)
            var chunks: [KeepTalkingBlobChunkEnvelope] = []
            _ = await eventually {
                chunks = aliceRoom.all.flatMap(\.envelopes).compactMap { $0 as? KeepTalkingBlobChunkEnvelope }
                return !chunks.isEmpty
            }
            #expect(chunks.map(\.recipient) == [bob.nodeID])

            // …and the blob is Bob's once they land.
            let ready = try await withKeepTalkingClient(bob.client) { kt in
                for chunk in chunks { await KeepTalkingTransferActuator.handleBlobChunk(chunk)(kt) }
                return try await KeepTalkingTransferActuator.isBlobReady(blobID: blobID)(kt)
            }
            #expect(ready)

            alice.client.deactivate()
            bob.client.deactivate()
        }
    }

    @Test("chunks that land together all count, and the blob is stored once they're in")
    func chunksLandTogether() async throws {
        let bob = try await makeNode()
        let alice = UUID()
        try await saveNodes([alice], on: bob.database)
        try await bob.client.activate(on: FakeMultiplexer())
        let size = KeepTalkingAttachmentPulls.chunkSize
        for round in 0..<60 {
            let data = Data(repeating: UInt8(round), count: size + 1)
            let blobID = KeepTalkingTransferActuator.hexDigest(for: data)
            await KeepTalkingTransferActuator.handleBlobTransferEnvelope(
                KeepTalkingBlobTransferEnvelope(
                    context: contextID, sender: alice, recipient: bob.nodeID,
                    step: .offer([.init(item: .attachment(blobID: blobID), byteCount: data.count)]))
            )(bob.client)
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<2 {
                    let chunk = KeepTalkingBlobChunkEnvelope(
                        context: contextID, sender: alice, recipient: bob.nodeID,
                        item: .attachment(blobID: blobID), offset: index * size,
                        data: data.dropFirst(index * size).prefix(size))
                    group.addTask { await KeepTalkingTransferActuator.handleBlobChunk(chunk)(bob.client) }
                }
            }
            #expect(try await KeepTalkingTransferActuator.isBlobReady(blobID: blobID)(bob.client), "round \(round)")
        }
    }

    // MARK: - Helpers

    private func makeNode() async throws -> Node {
        let store = try await KeepTalkingInMemoryStore.make()
        try await KeepTalkingContext(id: contextID).save(on: store.database)
        let nodeID = UUID()
        try await KeepTalkingNode(id: nodeID).save(on: store.database)
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: nodeID),
            identity: KeepTalkingIdentity(node: nodeID, localStore: store)
        )
        return Node(store: store, client: client, nodeID: nodeID)
    }

    /// Every node holds a row for every other, as after discovery.
    private func know(_ nodes: [Node]) async throws {
        for node in nodes {
            try await saveNodes(nodes.map(\.nodeID).filter { $0 != node.nodeID }, on: node.database)
        }
    }

    private func saveNodes(_ ids: [UUID], on database: any Database) async throws {
        for id in ids {
            try await KeepTalkingNode(id: id).save(on: database)
        }
    }

    private func relate(
        _ from: UUID,
        to: UUID,
        _ relationship: KeepTalkingRelationship,
        on database: any Database
    ) async throws {
        try await KeepTalkingNodeRelation(
            from: KeepTalkingNode(id: from),
            to: KeepTalkingNode(id: to),
            relationship: relationship
        ).save(on: database)
    }

    private func status(from node: Node, to recipient: UUID) async throws -> KeepTalkingNodeStatus {
        return try await withKeepTalkingClient(node.client) { kt in
            try await KeepTalkingNodesActuator.currentNodeStatus(
                context: KeepTalkingContext(id: contextID),
                recipientNodeID: recipient
            )(kt)
        }
    }

    /// What `node` keeps of what `sender` shared, in exactly that scope.
    private func suggestion(on node: Node, from sender: Node, in scope: UUID?) async throws
        -> KeepTalkingAliasSuggestion?
    {
        try await KeepTalkingMapping.query(on: node.database)
            .filter(\.$node.$id == sender.nodeID)
            .filter(\.$kind, .equal, .alias)
            .filter(\.$scopeContext.$id == scope)
            .filter(\.$deletedAt == nil)
            .first()?
            .suggestion
    }

    private func pages(from responder: Node) -> KeepTalkingContextSyncSetPages {
        let context = responder.client

        return KeepTalkingContextSyncSetPages(
            sideNotes: { request in
                try await withKeepTalkingClient(context) { kt in
                    try await KeepTalkingSyncActuator.executeSideNotesPageRequest(request)(kt)
                }
            },
            messageDeletions: { request in
                try await withKeepTalkingClient(context) { kt in
                    try await KeepTalkingSyncActuator.executeMessageDeletionsPageRequest(request)(kt)
                }
            }
        )
    }

    private func blobEnvelopes(_ room: FakeMultiplexer) -> [KeepTalkingBlobTransferEnvelope] {
        room.all.flatMap(\.envelopes).compactMap { $0 as? KeepTalkingBlobTransferEnvelope }
    }
}
