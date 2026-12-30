import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct BlobClaimTests {
    typealias Appearance = KeepTalkingMappingAppearance

    @Test("an attachment claims its blob on save and the claim goes with the row")
    func attachmentClaims() async throws {
        try await withStore { database, blobStore in
            let (context, node) = try await makeContext(on: database)
            let blobID = try await KeepTalkingTransferActuator.storeBlob(
                Data("photo".utf8), mimeType: "image/png", blobStore: blobStore)(database)
            let message = KeepTalkingContextMessage(
                context: context, sender: .node(node: node), content: "here", timestamp: Date())
            try await message.save(on: database)
            let attachment = KeepTalkingContextAttachment(
                context: context, parentMessageID: try message.requireID(), sender: .node(node: node), blobID: blobID,
                filename: "photo.png", mimeType: "image/png", byteCount: 5, metadata: .init())
            try await attachment.save(on: database)

            #expect(try await claims(for: blobID, on: database) == 1)
            #expect(try await KeepTalkingTransferActuator.pruneAllStrayBlobs(blobStore: blobStore)(database).isEmpty)

            try await message.delete(on: database)
            #expect(try await claims(for: blobID, on: database) == 0)
            #expect(
                try await KeepTalkingTransferActuator.pruneStrayBlobs(among: [blobID], blobStore: blobStore)(database)
                    == [
                        blobID
                    ])
            #expect(try await blobRecordIDs(on: database).isEmpty)
        }
    }

    @Test("a blob two owners hold survives losing one of them")
    func sharedBlobSurvives() async throws {
        try await withStore { database, blobStore in
            let (context, node) = try await makeContext(on: database)
            let blobID = try await KeepTalkingTransferActuator.storeBlob(
                Data("shared".utf8), mimeType: "image/png", blobStore: blobStore)(database)
            let attachment = KeepTalkingContextAttachment(
                context: context, sender: .node(node: node), blobID: blobID,
                filename: "shared.png", mimeType: "image/png", byteCount: 6, metadata: .init())
            try await attachment.save(on: database)
            let checkpoint = KeepTalkingWorkspaceStageRow(
                contextID: try context.requireID(),
                stage: .init(schema: "excalidraw-scene", holder: node, blobID: blobID, mimeType: "application/json"))
            try await checkpoint.save(on: database)
            #expect(try await claims(for: blobID, on: database) == 2)

            try await attachment.delete(on: database)
            #expect(try await claims(for: blobID, on: database) == 1)
            #expect(
                try await KeepTalkingTransferActuator.pruneStrayBlobs(among: [blobID], blobStore: blobStore)(database)
                    .isEmpty
            )

            let next = try await KeepTalkingTransferActuator.storeBlob(
                Data("next".utf8), mimeType: "application/json", blobStore: blobStore)(database)
            checkpoint.blobID = next
            try await checkpoint.save(on: database)
            #expect(try await claims(for: blobID, on: database) == 0)
            #expect(try await claims(for: next, on: database) == 1)
            #expect(
                try await KeepTalkingTransferActuator.pruneAllStrayBlobs(blobStore: blobStore)(database) == [blobID])
        }
    }

    @Test("a stray file stays on disk while another identity uses it, or when that can't be told")
    func filesHeldElsewhereStay() async throws {
        try await withStore { other, _ in
            try await withStore { database, blobStore in
                let mine = Data("mine".utf8)
                let shared = Data("shared".utf8)
                func store(_ data: Data) async throws -> (blobID: String, url: URL) {
                    let blobID = try await KeepTalkingTransferActuator.storeBlob(
                        data, mimeType: "text/plain", blobStore: blobStore)(database)
                    return (blobID, try blobStore.fileURL(for: blobID))
                }
                func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
                _ = try await KeepTalkingTransferActuator.storeBlob(
                    shared, mimeType: "text/plain", blobStore: blobStore)(other)
                let sharing = KeepTalkingBlobStore(baseURL: blobStore.baseURL) {
                    try await KeepTalkingBlobReferenceIndex.storedBlobIDs(on: other)
                }

                let (own, held) = (try await store(mine), try await store(shared))
                #expect(
                    Set(try await KeepTalkingTransferActuator.pruneAllStrayBlobs(blobStore: sharing)(database))
                        == [own.blobID, held.blobID])
                #expect(try await blobRecordIDs(on: database).isEmpty)
                #expect(!exists(own.url))
                #expect(exists(held.url))

                let unknown = try await store(mine)
                let unreadable = KeepTalkingBlobStore(baseURL: blobStore.baseURL) { throw CancellationError() }
                try await KeepTalkingTransferActuator.pruneStrayBlobs(
                    among: [unknown.blobID], blobStore: unreadable)(database)
                #expect(try await blobRecordIDs(on: database).isEmpty)
                #expect(exists(unknown.url))
            }
        }
    }

    @Test("a mapping's claims follow its avatar, and a context delete reports what it held")
    func mappingClaimsFollowAvatar() async throws {
        try await withStore { database, blobStore in
            let (context, node) = try await makeContext(on: database)
            let contextID = try context.requireID()
            let first = try await KeepTalkingTransferActuator.storeBlob(
                Data("first".utf8), mimeType: "image/png", blobStore: blobStore)(database)
            let second = try await KeepTalkingTransferActuator.storeBlob(
                Data("second".utf8), mimeType: "image/png", blobStore: blobStore)(database)
            try await KeepTalkingNodesActuator.setAppearance(
                Appearance(avatar: .init(blobID: first)), for: .node(node), scopeContextID: contextID)(database)
            #expect(try await claims(for: first, on: database) == 1)
            #expect(
                try await KeepTalkingTransferActuator.blobIDsReferenced(byContextID: contextID)(database) == [first])

            try await KeepTalkingNodesActuator.setAppearance(
                Appearance(avatar: .init(blobID: second)), for: .node(node), scopeContextID: contextID)(database)
            #expect(try await claims(for: first, on: database) == 0)
            #expect(try await claims(for: second, on: database) == 1)

            try await context.delete(on: database)
            #expect(try await claims(for: second, on: database) == 0)
        }
    }

    @Test("the backfill rebuilds claims from the owner rows")
    func backfillRebuildsClaims() async throws {
        try await withStore { database, blobStore in
            let (context, node) = try await makeContext(on: database)
            let blobID = try await KeepTalkingTransferActuator.storeBlob(
                Data("old".utf8), mimeType: "image/png", blobStore: blobStore)(database)
            try await KeepTalkingContextAttachment(
                context: context, sender: .node(node: node), blobID: blobID,
                filename: "old.png", mimeType: "image/png", byteCount: 3, metadata: .init()
            ).save(on: database)
            try await KeepTalkingNodesActuator.setAppearance(
                Appearance(avatar: .init(blobID: blobID)), for: .node(node))(database)
            try await KeepTalkingBlobClaim.query(on: database).delete()
            #expect(try await claims(for: blobID, on: database) == 0)

            try await KeepTalkingBlobClaim.backfill(on: database)
            #expect(try await claims(for: blobID, on: database) == 2)
            try await KeepTalkingBlobClaim.backfill(on: database)
            #expect(try await claims(for: blobID, on: database) == 2)
        }
    }

    // MARK: - Helpers

    private func claims(for blobID: String, on database: any Database) async throws -> Int {
        try await KeepTalkingBlobClaim.query(on: database).filter(\.$blobID == blobID).count()
    }

    private func blobRecordIDs(on database: any Database) async throws -> Set<String> {
        Set(try await KeepTalkingBlobRecord.query(on: database).all(\.$id).compactMap { $0 })
    }

    private func makeContext(on database: any Database) async throws -> (KeepTalkingContext, UUID) {
        let node = KeepTalkingNode(id: UUID())
        try await node.save(on: database)
        let context = KeepTalkingContext(id: UUID())
        try await context.save(on: database)
        return (context, try node.requireID())
    }

    private func withStore(_ body: (any Database, KeepTalkingBlobStore) async throws -> Void) async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let baseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlobClaimTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }
        do {
            try await body(localStore.database, KeepTalkingBlobStore(baseURL: baseURL))
        } catch {
            throw error
        }
    }
}
