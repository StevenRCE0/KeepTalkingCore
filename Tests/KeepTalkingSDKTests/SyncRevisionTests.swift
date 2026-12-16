import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

/// A conversation's sync summary is read from its rows once, then reused
/// until something it depends on changes.
struct SyncRevisionTests {
    @Test("An unchanged conversation is scanned once; every kind of change scans it again")
    func reuse() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let db = store.database
        let node = UUID()
        let contextID = UUID()
        let context = KeepTalkingContext(id: contextID)
        try await context.create(on: db)
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: node),
            identity: KeepTalkingIdentity(node: node, localStore: store),
            transport: .unavailable
        )
        func scans(after change: () async throws -> Void) async throws -> Int {
            try await change()
            let before = client.syncSummaries.scanCount
            for _ in 0..<2 {
                _ = try await KeepTalkingSyncActuator.contextSyncSummary(for: contextID)(client)
            }
            return client.syncSummaries.scanCount - before
        }
        func message(at date: Date) -> KeepTalkingContextMessage {
            KeepTalkingContextMessage(
                id: UUID(), context: context, sender: .node(node: node), content: "hi", timestamp: date)
        }
        let first = message(at: Date())

        #expect(try await scans {} == 1)
        #expect(try await scans {} == 0)
        #expect(try await scans { try await first.create(on: db) } == 1)
        #expect(try await scans {} == 0)
        #expect(try await scans { try await message(at: Date()).create(on: db) } == 1)
        #expect(try await scans { try await message(at: .distantPast).create(on: db) } == 1)
        #expect(
            try await scans {
                first.content = "edited"
                try await first.update(on: db)
            } == 1)
        #expect(
            try await scans {
                try await KeepTalkingContextMessage.query(on: db).filter(\.$id == first.requireID()).delete()
            } == 1)
        #expect(
            try await scans {
                try await KeepTalkingContext.query(on: db).filter(\.$id == contextID)
                    .set(\.$updatedAt, to: Date()).update()
            } == 0)
    }
}
