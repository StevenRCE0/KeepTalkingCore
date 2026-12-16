import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct WorkspaceSyncTests {
    private struct Node {
        let store: KeepTalkingInMemoryStore
        let client: KeepTalkingClient
        let nodeID: UUID
        let room: FakeMultiplexer
    }

    private let contextID = UUID()
    private static let schema = "excalidraw-scene"

    private func makeNode() async throws -> Node {
        let store = try await KeepTalkingInMemoryStore.make()
        try await KeepTalkingContext(id: contextID).save(on: store.database)
        let nodeID = UUID()
        try await KeepTalkingNode(id: nodeID).save(on: store.database)
        let room = FakeMultiplexer()
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: nodeID),
            transport: room.transport,
            localStore: store
        )
        try await client.connect()
        return Node(store: store, client: client, nodeID: nodeID, room: room)
    }

    private func sent<T>(_ room: FakeMultiplexer, _ type: T.Type) -> [T] {
        room.current?.envelopes.compactMap { $0 as? T } ?? []
    }

    private func export(_ state: String) -> KeepTalkingWorkspaceExport {
        .init(data: Data(state.utf8), mimeType: "application/json", pathExtension: "excalidraw")
    }

    /// The stores are left to the process: a store shut down while a client's
    /// connection tasks wind down crashes in `FluentManager.db`.
    private func withNodes(_ count: Int, _ body: ([Node]) async throws -> Void) async throws {
        var nodes: [Node] = []
        for _ in 0..<count { nodes.append(try await makeNode()) }
        defer { for node in nodes { node.client.disconnect() } }
        try await body(nodes)
    }

    @Test("a live delta reaches the room and a peer's page as sent; own echoes are dropped; nothing is stored")
    func liveDeltas() async throws {
        try await withNodes(2) { nodes in
            let (alice, bob) = (nodes[0], nodes[1])
            let (changes, sink) = AsyncStream.makeStream(of: KeepTalkingWorkspaceChange.self)
            let subscription = bob.client.workspaceChanges.observe { sink.yield($0) }
            defer { subscription.cancel() }
            let inbox = AsyncInbox(changes)

            let change = Data(#"{"elements":[{"id":"a","version":2}],"deletedElementIDs":[]}"#.utf8)
            try await withKeepTalkingClient(alice.client.context) { kt in
                KeepTalkingWorkspaceActuator.publishWorkspaceDelta(schema: Self.schema, change: change)(kt)
                let delta = try #require(sent(alice.room, KeepTalkingWorkspaceDeltaPayload.self).last)
                #expect(delta.change == change && delta.schema == Self.schema)

                try await withKeepTalkingClient(bob.client.context) { kt in
                    try await KeepTalkingTransferActuator.handleIncomingEnvelope(delta)(kt)
                }
                let received = await inbox.next()
                #expect(received?.change == change && received?.origin == alice.nodeID)
                #expect(KeepTalkingWorkspaceActuator.handleIncomingWorkspaceDelta(delta)(kt) == false)
                #expect(try await KeepTalkingWorkspaceStageRow.query(on: bob.store.database).count() == 0)
            }
        }
    }

    @Test("the stage is written as a blob, announced, pulled by a peer and offered to its page once the bytes are here")
    func stageExchange() async throws {
        try await withNodes(2) { nodes in
            let (alice, bob) = (nodes[0], nodes[1])
            let (offers, sink) = AsyncStream.makeStream(of: KeepTalkingWorkspacePendingStage.self)
            let subscription = bob.client.workspaceStages.observe { sink.yield($0) }
            defer { subscription.cancel() }
            let inbox = AsyncInbox(offers)

            try await withKeepTalkingClient(alice.client.context) { kt in
                let first = try await KeepTalkingWorkspaceActuator.recordWorkspaceStage(
                    schema: Self.schema, export: export("scene v1"))(kt)
                #expect(first.holder == alice.nodeID)
                #expect(
                    try await KeepTalkingWorkspaceActuator.workspaceStageData(schema: Self.schema)(kt)?.data
                        == Data("scene v1".utf8))
                let announced = try #require(sent(alice.room, KeepTalkingWorkspaceStagePayload.self).last)
                #expect(announced.stage == first)

                try await withKeepTalkingClient(bob.client.context) { kt in
                    try await KeepTalkingTransferActuator.handleIncomingEnvelope(announced)(kt)
                    #expect(
                        try await KeepTalkingWorkspaceActuator.pendingWorkspaceStages(schema: Self.schema)(kt).isEmpty)
                }
                #expect(!sent(bob.room, KeepTalkingBlobTransferEnvelope.self).isEmpty)
                try await withKeepTalkingClient(bob.client.context) { kt async throws in
                    #expect(try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceStage(announced)(kt) == false)
                }

                _ = try await KeepTalkingTransferActuator.storeBlob(
                    Data("scene v1".utf8), mimeType: "application/json", blobStore: bob.client.blobStore)(
                        bob.store.database)
                await withKeepTalkingClient(bob.client.context) { kt in
                    await KeepTalkingWorkspaceActuator.offerStagesIfArrived(blobID: first.blobID)(kt)
                }
                let offered = await inbox.next()
                #expect(offered?.stage == first && offered?.data == Data("scene v1".utf8))
                try await withKeepTalkingClient(bob.client.context) { kt async throws in
                    #expect(
                        try await KeepTalkingWorkspaceActuator.pendingWorkspaceStages(schema: Self.schema)(kt).map(
                            \.stage)
                            == [first])
                }

                let bobs = try await withKeepTalkingClient(bob.client.context) { kt in
                    try await KeepTalkingWorkspaceActuator.recordWorkspaceStage(
                        schema: Self.schema, export: export("scene v1"))(kt)
                }
                #expect(bobs.blobID == first.blobID)
                try await withKeepTalkingClient(bob.client.context) { kt async throws in
                    #expect(
                        try await KeepTalkingWorkspaceActuator.pendingWorkspaceStages(schema: Self.schema)(kt).isEmpty)
                }
                try await KeepTalkingTransferActuator.handleIncomingEnvelope(
                    try #require(sent(bob.room, KeepTalkingWorkspaceStagePayload.self).last))(kt)
                #expect(try await KeepTalkingWorkspaceActuator.pendingWorkspaceStages(schema: Self.schema)(kt).isEmpty)

                let second = try await KeepTalkingWorkspaceActuator.recordWorkspaceStage(
                    schema: Self.schema, export: export("scene v2"))(kt)
                #expect(second.blobID != first.blobID)
                let aliceBlobs = {
                    Set(try await KeepTalkingBlobRecord.query(on: alice.store.database).all(\.$id).compactMap { $0 })
                }
                #expect(try await aliceBlobs() == [first.blobID, second.blobID])
                try await KeepTalkingTransferActuator.handleIncomingEnvelope(
                    KeepTalkingWorkspaceStagePayload(
                        from: bob.nodeID, contextID: contextID,
                        stage: .init(
                            schema: Self.schema, holder: bob.nodeID, blobID: second.blobID, mimeType: "application/json"
                        )))(kt)
                #expect(
                    try await KeepTalkingTransferActuator.pruneAllStrayBlobs(
                        blobStore: alice.client.blobStore)(alice.store.database) == [first.blobID])

                await KeepTalkingWorkspaceActuator.broadcastWorkspaceStages()(kt)
                #expect(sent(alice.room, KeepTalkingWorkspaceStagePayload.self).count == 3)
            }
        }
    }

    @Test("a peer's stage already here is offered at once, and one identical to ours needs no merge")
    func stageAlreadyHere() async throws {
        try await withNodes(2) { nodes in
            let (alice, bob) = (nodes[0], nodes[1])
            let (offers, sink) = AsyncStream.makeStream(of: KeepTalkingWorkspacePendingStage.self)
            let subscription = bob.client.workspaceStages.observe { sink.yield($0) }
            defer { subscription.cancel() }
            let inbox = AsyncInbox(offers)

            _ = try await KeepTalkingTransferActuator.storeBlob(
                Data("shared".utf8), mimeType: "application/json", blobStore: bob.client.blobStore)(bob.store.database)
            try await withKeepTalkingClient(alice.client.context) { kt in
                let stage = try await KeepTalkingWorkspaceActuator.recordWorkspaceStage(
                    schema: Self.schema, export: export("shared"))(kt)
                try await withKeepTalkingClient(bob.client.context) { kt in
                    try await KeepTalkingTransferActuator.handleIncomingEnvelope(
                        try #require(sent(alice.room, KeepTalkingWorkspaceStagePayload.self).last))(kt)
                    #expect(await inbox.next()?.stage == stage)

                    let own = try await KeepTalkingWorkspaceActuator.recordWorkspaceStage(
                        schema: Self.schema, export: export("shared"))(kt)
                    #expect(own.blobID == stage.blobID)
                    #expect(
                        try await KeepTalkingWorkspaceActuator.pendingWorkspaceStages(schema: Self.schema)(kt).isEmpty)
                }
            }
        }
    }

    private func wanted(_ room: FakeMultiplexer, _ blobID: String) -> Int {
        sent(room, KeepTalkingBlobTransferEnvelope.self).filter {
            guard case .wanted(let items) = $0.step else { return false }
            return items.contains(.attachment(blobID: blobID))
        }.count
    }

    @Test("a stage whose bytes never came is asked for again: announced again, on opening, and on the heartbeat")
    func stageBlobAskedAgain() async throws {
        try await withNodes(2) { nodes in
            let (alice, bob) = (nodes[0], nodes[1])
            let stage = try await withKeepTalkingClient(alice.client.context) { kt in
                try await KeepTalkingWorkspaceActuator.recordWorkspaceStage(
                    schema: Self.schema, export: export("scene v1"))(kt)
            }
            let announced = try #require(sent(alice.room, KeepTalkingWorkspaceStagePayload.self).last)

            try await withKeepTalkingClient(bob.client.context) { kt in
                #expect(try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceStage(announced)(kt))
                #expect(wanted(bob.room, stage.blobID) == 1)

                await bob.client.blobPulls.finish(stage.blobID)
                #expect(try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceStage(announced)(kt) == false)
                #expect(wanted(bob.room, stage.blobID) == 2)

                await bob.client.blobPulls.finish(stage.blobID)
                #expect(try await KeepTalkingWorkspaceActuator.pendingWorkspaceStages(schema: Self.schema)(kt).isEmpty)
                #expect(wanted(bob.room, stage.blobID) == 3)

                await bob.client.blobPulls.finish(stage.blobID)
                await KeepTalkingWorkspaceActuator.reconcileWorkspaceStages()(kt)
                #expect(wanted(bob.room, stage.blobID) == 4)

                _ = try await KeepTalkingTransferActuator.storeBlob(
                    Data("scene v1".utf8), mimeType: "application/json", blobStore: bob.client.blobStore)(
                        bob.store.database)
                await bob.client.blobPulls.finish(stage.blobID)
                #expect(try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceStage(announced)(kt) == false)
                await KeepTalkingWorkspaceActuator.reconcileWorkspaceStages()(kt)
                #expect(wanted(bob.room, stage.blobID) == 4)
            }
        }
    }

    @Test("the same bytes announced again a moment later are not news, and the heartbeat re-announces own stages")
    func sameStageAgain() async throws {
        try await withNodes(2) { nodes in
            let (alice, bob) = (nodes[0], nodes[1])
            let stage = try await withKeepTalkingClient(alice.client.context) { kt in
                try await KeepTalkingWorkspaceActuator.recordWorkspaceStage(
                    schema: Self.schema, export: export("scene v1"))(kt)
            }
            #expect(sent(alice.room, KeepTalkingWorkspaceStagePayload.self).count == 1)
            await withKeepTalkingClient(alice.client.context) { kt in
                await KeepTalkingWorkspaceActuator.reconcileWorkspaceStages()(kt)
            }
            let reannounced = sent(alice.room, KeepTalkingWorkspaceStagePayload.self)
            #expect(reannounced.count == 2 && reannounced.last?.stage == stage)

            var later = stage
            later.updatedAt = stage.updatedAt.addingTimeInterval(0.000_001)
            try await withKeepTalkingClient(bob.client.context) { kt async throws in
                #expect(
                    try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceStage(
                        KeepTalkingWorkspaceStagePayload(from: alice.nodeID, contextID: contextID, stage: stage))(kt))
                #expect(
                    try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceStage(
                        KeepTalkingWorkspaceStagePayload(from: alice.nodeID, contextID: contextID, stage: later))(kt)
                        == false)
            }
        }
    }

    @Test("a held stage of an absent peer is passed on once its bytes are here, and its holder ignores it")
    func heldStagePassedOn() async throws {
        try await withNodes(3) { nodes in
            let (alice, bob, carol) = (nodes[0], nodes[1], nodes[2])
            let stage = try await withKeepTalkingClient(alice.client.context) { kt in
                try await KeepTalkingWorkspaceActuator.recordWorkspaceStage(
                    schema: Self.schema, export: export("scene v1"))(kt)
            }
            let announced = try #require(sent(alice.room, KeepTalkingWorkspaceStagePayload.self).last)

            try await withKeepTalkingClient(bob.client.context) { kt async throws in
                #expect(try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceStage(announced)(kt))
                await KeepTalkingWorkspaceActuator.broadcastWorkspaceStages()(kt)
                #expect(sent(bob.room, KeepTalkingWorkspaceStagePayload.self).isEmpty)

                _ = try await KeepTalkingTransferActuator.storeBlob(
                    Data("scene v1".utf8), mimeType: "application/json", blobStore: bob.client.blobStore)(
                        bob.store.database)
                await KeepTalkingWorkspaceActuator.broadcastWorkspaceStages()(kt)
            }
            let passedOn = sent(bob.room, KeepTalkingWorkspaceStagePayload.self)
            #expect(passedOn.count == 1)
            let relayed = try #require(passedOn.last)
            #expect(relayed.from == bob.nodeID)
            #expect(relayed.stage.holder == alice.nodeID && relayed.stage.blobID == stage.blobID)

            try await withKeepTalkingClient(carol.client.context) { kt async throws in
                #expect(try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceStage(relayed)(kt))
                #expect(wanted(carol.room, stage.blobID) == 1)
                _ = try await KeepTalkingTransferActuator.storeBlob(
                    Data("scene v1".utf8), mimeType: "application/json", blobStore: carol.client.blobStore)(
                        carol.store.database)
                let pending = try await KeepTalkingWorkspaceActuator.pendingWorkspaceStages(schema: Self.schema)(kt)
                #expect(pending.map(\.stage.holder) == [alice.nodeID])
                #expect(pending.first?.data == Data("scene v1".utf8))
            }
            try await withKeepTalkingClient(alice.client.context) { kt async throws in
                #expect(try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceStage(relayed)(kt) == false)
            }

            try await withKeepTalkingClient(bob.client.context) { kt async throws in
                try await KeepTalkingWorkspaceActuator.recordWorkspaceStage(
                    schema: Self.schema, export: export("scene v1"))(kt)
                let before = sent(bob.room, KeepTalkingWorkspaceStagePayload.self).count
                await KeepTalkingWorkspaceActuator.broadcastWorkspaceStages()(kt)
                let after = sent(bob.room, KeepTalkingWorkspaceStagePayload.self)
                #expect(after.count == before + 1 && after.last?.stage.holder == bob.nodeID)
            }
        }
    }

    @Test("viewports leave only while broadcasting and arrive only from the followed peer")
    func viewportFollowMode() async throws {
        try await withNodes(2) { nodes in
            let (alice, bob) = (nodes[0], nodes[1])
            let (updates, sink) = AsyncStream.makeStream(of: KeepTalkingWorkspaceViewportUpdate.self)
            let subscription = bob.client.workspaceViewports.observe { sink.yield($0) }
            defer { subscription.cancel() }
            let inbox = AsyncInbox(updates)
            let state = KeepTalkingWorkspaceViewport(centerX: 10, centerY: 20, zoom: 1.5, timestamp: 1)

            try await withKeepTalkingClient(alice.client.context) { kt in
                KeepTalkingWorkspaceActuator.publishWorkspaceViewport(schema: Self.schema, state)(kt)
                #expect(sent(alice.room, KeepTalkingWorkspaceViewportPayload.self).isEmpty)
                KeepTalkingWorkspaceActuator.setWorkspaceFollowMode(.broadcasting)(kt)
                KeepTalkingWorkspaceActuator.publishWorkspaceViewport(schema: Self.schema, state)(kt)
                let payload = try #require(sent(alice.room, KeepTalkingWorkspaceViewportPayload.self).last)

                try await withKeepTalkingClient(bob.client.context) { kt in
                    try await KeepTalkingTransferActuator.handleIncomingEnvelope(payload)(kt)
                    KeepTalkingWorkspaceActuator.setWorkspaceFollowMode(.following(UUID()))(kt)
                    try await KeepTalkingTransferActuator.handleIncomingEnvelope(payload)(kt)
                    KeepTalkingWorkspaceActuator.setWorkspaceFollowMode(.following(alice.nodeID))(kt)
                    try await KeepTalkingTransferActuator.handleIncomingEnvelope(payload)(kt)
                }
                let update = await inbox.next()
                #expect(update?.from == alice.nodeID && update?.state == state)
            }
        }
    }

    @Test("an image the canvas holds outlives its message, and goes when the canvas lets it go")
    func resourceClaims() async throws {
        try await withNodes(2) { nodes in
            let (alice, bob) = (nodes[0], nodes[1])
            let bytes = Data("png bytes".utf8)
            let blobID = try await KeepTalkingTransferActuator.storeBlob(
                bytes, mimeType: "image/png", pathExtension: "png", blobStore: alice.client.blobStore)(
                    alice.store.database)
            let context = try #require(try await KeepTalkingContext.find(contextID, on: alice.store.database))
            let message = KeepTalkingContextMessage(context: context, sender: .node(node: alice.nodeID), content: "pic")
            try await message.save(on: alice.store.database)
            let attachment = KeepTalkingContextAttachment(
                context: context, parentMessageID: try message.requireID(), sender: .node(node: alice.nodeID),
                blobID: blobID, filename: "pic.png", mimeType: "image/png", byteCount: bytes.count)
            try await attachment.save(on: alice.store.database)
            let attachmentID = try attachment.requireID()

            try await withKeepTalkingClient(alice.client.context) { kt in
                let held = try await KeepTalkingWorkspaceActuator.claimWorkspaceResource(
                    schema: Self.schema, attachmentID: attachmentID)(kt)
                #expect(held.blobID == blobID && held.filename == "pic.png")
                #expect(
                    try await KeepTalkingWorkspaceActuator.claimWorkspaceResource(
                        schema: Self.schema, attachmentID: attachmentID)(kt) == held)
                let payload = try #require(sent(alice.room, KeepTalkingWorkspaceResourcesPayload.self).last)
                #expect(payload.resources == [held])

                try await withKeepTalkingClient(bob.client.context) { kt in
                    try await KeepTalkingTransferActuator.handleIncomingEnvelope(payload)(kt)
                    #expect(
                        try await KeepTalkingWorkspaceActuator.workspaceResources(schema: Self.schema)(kt) == [held])
                    await #expect(throws: KeepTalkingWorkspaceError.self) {
                        try await KeepTalkingWorkspaceActuator.workspaceResource(attachmentID)(kt)
                    }
                }
                #expect(!sent(bob.room, KeepTalkingBlobTransferEnvelope.self).isEmpty)
                _ = try await KeepTalkingTransferActuator.storeBlob(
                    bytes, mimeType: "image/png", pathExtension: "png", blobStore: bob.client.blobStore)(
                        bob.store.database)
                let resolved = try await withKeepTalkingClient(bob.client.context) { kt in
                    try await KeepTalkingWorkspaceActuator.workspaceResource(attachmentID)(kt)
                }
                #expect(resolved.name == "pic.png")
                #expect(resolved.dataURL == "data:image/png;base64,\(bytes.base64EncodedString())")
                #expect(
                    try await KeepTalkingTransferActuator.pruneAllStrayBlobs(blobStore: bob.client.blobStore)(
                        bob.store.database
                    )
                    .isEmpty)

                try await message.delete(on: alice.store.database)
                #expect(
                    try await KeepTalkingOrchestrationActuator.contextAttachment(attachmentID, in: contextID)(
                        alice.store.database) == nil)
                #expect(
                    try await KeepTalkingTransferActuator.pruneStrayBlobs(
                        among: [blobID], blobStore: alice.client.blobStore
                    )(alice.store.database).isEmpty)
                #expect(try await KeepTalkingWorkspaceActuator.workspaceResource(attachmentID)(kt).name == "pic.png")

                try await KeepTalkingWorkspaceActuator.releaseWorkspaceResources(schema: Self.schema, keeping: [])(kt)
                let release = try #require(sent(alice.room, KeepTalkingWorkspaceResourcesPayload.self).last)
                #expect(release.resources.first?.isRemoved == true)
                #expect(
                    try await KeepTalkingTransferActuator.pruneStrayBlobs(
                        among: [blobID], blobStore: alice.client.blobStore)(alice.store.database) == [blobID])
                try await withKeepTalkingClient(bob.client.context) { kt in
                    try await KeepTalkingTransferActuator.handleIncomingEnvelope(release)(kt)
                    #expect(try await KeepTalkingWorkspaceActuator.workspaceResources(schema: Self.schema)(kt).isEmpty)
                }
                #expect(
                    try await KeepTalkingTransferActuator.pruneAllStrayBlobs(blobStore: bob.client.blobStore)(
                        bob.store.database)
                        == [blobID])

                await KeepTalkingWorkspaceActuator.broadcastWorkspaceStages()(kt)
                #expect(sent(alice.room, KeepTalkingWorkspaceResourcesPayload.self).count == 3)
            }
        }
    }

    @Test("the context's workspace list syncs by newest write, with removal as a tombstone")
    func workspaceCatalog() async throws {
        try await withNodes(2) { nodes in
            let (alice, bob) = (nodes[0], nodes[1])
            let (changes, sink) = AsyncStream.makeStream(of: UUID.self)
            let subscription = bob.client.workspaceCatalogChanges.observe { sink.yield($0) }
            defer { subscription.cancel() }
            let inbox = AsyncInbox(changes)

            try await withKeepTalkingClient(alice.client.context) { kt in
                let added = try await KeepTalkingWorkspaceActuator.addContextWorkspace(
                    schema: Self.schema, title: "Canvas", kind: .canvas, provider: "canvas")(kt)
                #expect(try await KeepTalkingWorkspaceActuator.contextWorkspaces()(kt).map(\.schema) == [Self.schema])
                let catalog = try #require(sent(alice.room, KeepTalkingWorkspaceCatalogPayload.self).last)
                #expect(catalog.workspaces == [added])

                try await withKeepTalkingClient(bob.client.context) { kt in
                    try await KeepTalkingTransferActuator.handleIncomingEnvelope(catalog)(kt)
                    #expect(await inbox.next() == contextID)
                    #expect(try await KeepTalkingWorkspaceActuator.contextWorkspaces()(kt).map(\.title) == ["Canvas"])
                    #expect(try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceCatalog(catalog)(kt) == false)
                }

                try await KeepTalkingWorkspaceActuator.renameContextWorkspace(
                    schema: Self.schema, title: "  Architecture  ")(kt)
                let renamed = try #require(sent(alice.room, KeepTalkingWorkspaceCatalogPayload.self).last)
                #expect(renamed.workspaces.first?.title == "Architecture")
                try await withKeepTalkingClient(bob.client.context) { kt in
                    try await KeepTalkingTransferActuator.handleIncomingEnvelope(renamed)(kt)
                    #expect(
                        try await KeepTalkingWorkspaceActuator.contextWorkspaces()(kt).map(\.title) == ["Architecture"])
                }

                try await KeepTalkingWorkspaceActuator.removeContextWorkspace(schema: Self.schema)(kt)
                let removal = try #require(sent(alice.room, KeepTalkingWorkspaceCatalogPayload.self).last)
                #expect(removal.workspaces.first?.isRemoved == true)
                try await withKeepTalkingClient(bob.client.context) { kt in
                    try await KeepTalkingTransferActuator.handleIncomingEnvelope(removal)(kt)
                    #expect(try await KeepTalkingWorkspaceActuator.contextWorkspaces()(kt).isEmpty)
                    #expect(try await KeepTalkingWorkspaceActuator.handleIncomingWorkspaceCatalog(catalog)(kt) == false)
                    #expect(try await KeepTalkingWorkspaceActuator.contextWorkspaces()(kt).isEmpty)
                }

                await KeepTalkingWorkspaceActuator.broadcastWorkspaceStages()(kt)
                #expect(sent(alice.room, KeepTalkingWorkspaceCatalogPayload.self).count == 4)
            }
        }
    }
}
