import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct StorageUsageTests {
    private let me = UUID()
    private let peer = UUID()

    @Test("usage lists only files that one conversation alone holds, largest first")
    func usageByConversation() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let database = store.database
        let (first, second) = (try await makeContext(on: database), try await makeContext(on: database))

        let small = try await attach("small", from: .node(node: peer), in: first, store: store)
        let large = try await attach("the larger file", from: .node(node: me), in: first, store: store)
        let shared = try await attach("shared", from: .node(node: peer), in: first, store: store)
        _ = try await attach("shared", from: .node(node: peer), in: second, store: store)
        let avatar = try await attach("avatar", from: .node(node: peer), in: second, store: store)
        try await KeepTalkingNodesActuator.setAppearance(
            KeepTalkingMappingAppearance(avatar: .init(blobID: avatar)), for: .node(peer))(database)

        let usage = try await KeepTalkingTransferActuator.storageUsage(selfNodeID: me)(database)
        let files = try #require(usage.filesByContextID[try first.requireID()])
        #expect(files.map(\.blobID) == [large, small])
        #expect(files.map(\.isOwn) == [true, false])
        #expect(!files.contains { $0.blobID == shared })
        #expect(usage.filesByContextID[try second.requireID()] == nil)
        #expect(usage.imageBytes == ["small", "the larger file", "shared", "avatar"].map(\.utf8.count).reduce(0, +))
        #expect(usage.otherFileBytes == 0)
    }

    @Test("removal keeps own and unattributed agent files unless they are asked for")
    func removalKeepsOwnFiles() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let database = store.database
        let context = try await makeContext(on: database)
        let contextID = try context.requireID()
        let received = try await attach("received", from: .node(node: peer), in: context, store: store)
        let own = try await attach("own", from: .node(node: me), in: context, store: store)
        let agent = try await attach("agent", from: .autonomous(name: "ai"), in: context, store: store)

        let removed = try await KeepTalkingTransferActuator.markFilesRemoved(
            in: contextID, includingOwn: false, selfNodeID: me)(database)
        #expect(removed.map(\.blobID) == [received])
        #expect(removed.first?.relativePath != nil)
        let record = try #require(try await KeepTalkingBlobRecord.find(received, on: database))
        #expect(record.availability == .removed)
        #expect(record.relativePath == nil)
        #expect(record.receivedBytes == 0)

        let rest = try await KeepTalkingTransferActuator.markFilesRemoved(
            in: contextID, includingOwn: true, selfNodeID: me)(database)
        #expect(Set(rest.map(\.blobID)) == [own, agent])
    }

    @Test("sync leaves a removed file alone, and an explicit request asks for it and stores it again")
    func removedFileComesBackOnlyOnRequest() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let database = store.database
        let context = try await makeContext(on: database)
        let contextID = try context.requireID()
        let blobID = try await attach("photo", from: .node(node: peer), in: context, store: store)
        let room = FakeMultiplexer()
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: me),
            identity: KeepTalkingIdentity(node: me, localStore: store)
        )
        try await client.activate(on: room)
        defer { client.deactivate() }
        func requests() -> Int {
            (room.current?.envelopes ?? []).compactMap { $0 as? KeepTalkingBlobTransferEnvelope }
                .filter {
                    guard case .wanted(let items) = $0.step else { return false }
                    return items.contains(.attachment(blobID: blobID))
                }
                .count
        }

        let removed = try await KeepTalkingTransferActuator.markFilesRemoved(
            in: contextID, includingOwn: false, selfNodeID: me)(database)
        try client.blobStore.remove(blobID: blobID, relativePath: try #require(removed.first).relativePath)
        try await withKeepTalkingClient(client) { kt in
            try await KeepTalkingTransferActuator.requestRecentMissingAttachmentBlobs(
                in: contextID, since: .distantPast)(kt)
            #expect(requests() == 0)

            try await KeepTalkingTransferActuator.requestRemovedFile(blobID: blobID)(kt)
            #expect(requests() == 1)

            _ = try await KeepTalkingTransferActuator.storeBlob(Data("photo".utf8), mimeType: "image/png")(kt)
        }
        #expect(try await KeepTalkingBlobRecord.find(blobID, on: database)?.availability == .ready)
    }

    private func makeContext(on database: any Database) async throws -> KeepTalkingContext {
        for node in [me, peer] where try await KeepTalkingNode.find(node, on: database) == nil {
            try await KeepTalkingNode(id: node).save(on: database)
        }
        let context = KeepTalkingContext(id: UUID())
        try await context.save(on: database)
        return context
    }

    private func attach(
        _ content: String,
        from sender: KeepTalkingContextMessage.Sender,
        in context: KeepTalkingContext,
        store: KeepTalkingInMemoryStore
    ) async throws -> String {
        let blobID = try await KeepTalkingTransferActuator.storeBlob(
            Data(content.utf8), mimeType: "image/png", blobStore: .makeDefault(for: store))(store.database)
        try await KeepTalkingContextAttachment(
            context: context, sender: sender, blobID: blobID, filename: "\(content).png",
            mimeType: "image/png", byteCount: content.utf8.count, metadata: .init()
        ).save(on: store.database)
        return blobID
    }
}
