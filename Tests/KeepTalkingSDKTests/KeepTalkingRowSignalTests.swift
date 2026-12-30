import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct KeepTalkingRowSignalTests {
    private struct Refused: Error {}

    @Test("a reader is told only the rows written since it last looked")
    func reportsRowsSinceCursor() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let start = store.rowChanges.changes(in: [KeepTalkingContext.self], since: nil)
        #expect(start.change == .all)

        let context = KeepTalkingContext(id: UUID())
        try await context.save(on: store.database)
        let created = store.rowChanges.changes(in: [KeepTalkingContext.self], since: start.cursor)
        #expect(created.change == .rows([try context.requireID()]))
        #expect(store.rowChanges.changes(in: [KeepTalkingContext.self], since: created.cursor).change.isEmpty)
        #expect(store.rowChanges.changes(in: [KeepTalkingNode.self], since: start.cursor).change.isEmpty)

        context.updatedAt = Date(timeIntervalSince1970: 1)
        try await context.save(on: store.database)
        let updated = store.rowChanges.changes(in: [KeepTalkingContext.self], since: created.cursor)
        #expect(updated.change == .rows([try context.requireID()]))

        try await context.delete(on: store.database)
        let deleted = store.rowChanges.changes(in: [KeepTalkingContext.self], since: updated.cursor)
        #expect(deleted.change == .rows([try context.requireID()]))
    }

    @Test("a message names the conversation it touches and no other")
    func messageTouchesItsContext() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let (touched, other) = (KeepTalkingContext(id: UUID(), updatedAt: .distantPast), KeepTalkingContext(id: UUID()))
        try await touched.save(on: store.database)
        try await other.save(on: store.database)
        let start = store.rowChanges.changes(in: [KeepTalkingContext.self], since: nil).cursor

        try await KeepTalkingContextMessage(
            context: touched, sender: .node(node: UUID()), content: "hello", timestamp: Date()
        ).save(on: store.database)

        let change = store.rowChanges.changes(in: [KeepTalkingContext.self], since: start).change
        #expect(change == .rows([try touched.requireID()]))
        #expect(store.rowChanges.changes(in: [KeepTalkingNode.self], since: start).change.isEmpty)

        let arrived = store.rowChanges.changes(in: [KeepTalkingContext.self], since: start).cursor
        try await KeepTalkingContextMessage(
            context: touched, sender: .node(node: UUID()), content: "older", timestamp: Date(timeIntervalSince1970: 1)
        ).save(on: store.database)
        #expect(store.rowChanges.changes(in: [KeepTalkingContext.self], since: arrived).change.isEmpty)
    }

    @Test("a transaction is sent once, and only when it commits")
    func transactionsSendOnCommit() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let sent = SignalRecorder<KeepTalkingRowChanges>()
        store.rowChanges.observe(sent.record)
        let start = store.rowChanges.changes(in: [KeepTalkingContext.self], since: nil).cursor

        await #expect(throws: Refused.self) {
            try await store.database.transaction { db in
                try await KeepTalkingContext(id: UUID()).save(on: db)
                throw Refused()
            }
        }
        #expect(store.rowChanges.changes(in: [KeepTalkingContext.self], since: start).change.isEmpty)

        let ids = [UUID(), UUID(), UUID()]
        try await store.database.transaction { db in
            for id in ids { try await KeepTalkingContext(id: id).save(on: db) }
            #expect(store.rowChanges.changes(in: [KeepTalkingContext.self], since: start).change.isEmpty)
        }
        #expect(store.rowChanges.changes(in: [KeepTalkingContext.self], since: start).change == .rows(Set(ids)))
        await sent.waitForCount(1)
        await sent.settle()
        #expect(sent.snapshot.count == 1)
        #expect(sent.snapshot.first?[KeepTalkingContext.self] == .rows(Set(ids)))
    }

    @Test("bulk writes name their rows when they can, and the table when they can't")
    func bulkWrites() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let ids = [UUID(), UUID()]
        try await ids.map { KeepTalkingContext(id: $0) }.create(on: store.database)
        let start = store.rowChanges.changes(in: [KeepTalkingContext.self], since: nil).cursor

        try await KeepTalkingContext.query(on: store.database)
            .filter(\.$id ~~ ids).set(\.$updatedAt, to: .distantPast).update()
        let named = store.rowChanges.changes(in: [KeepTalkingContext.self], since: start)
        #expect(named.change == .rows(Set(ids)))

        try await KeepTalkingContext.query(on: store.database)
            .filter(\.$id != UUID()).set(\.$updatedAt, to: .distantFuture).update()
        #expect(store.rowChanges.changes(in: [KeepTalkingContext.self], since: named.cursor).change == .all)
    }

    @Test("deleting a row reaches the tables it cascades into")
    func cascades() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let context = KeepTalkingContext(id: UUID())
        try await context.save(on: store.database)
        let start = store.rowChanges.changes(in: [KeepTalkingThread.self], since: nil).cursor

        try await context.delete(on: store.database)

        #expect(store.rowChanges.changes(in: [KeepTalkingThread.self], since: start).change == .all)
        #expect(store.rowChanges.changes(in: [KeepTalkingMapping.self], since: start).change == .all)
        #expect(store.rowChanges.changes(in: [KeepTalkingNode.self], since: start).change.isEmpty)
    }

    @Test("past its row limit a table is reported whole, and a cursor from another store is never trusted")
    func fallsBackToAll() async throws {
        let signal = KeepTalkingRowSignal(rowLimit: 2)
        let start = signal.changes(in: [KeepTalkingContext.self], since: nil).cursor
        for _ in 0..<3 {
            var changes = KeepTalkingRowChanges()
            changes.insert(.rows([UUID()]), in: KeepTalkingContext.schema)
            signal.record(changes)
        }
        #expect(signal.changes(in: [KeepTalkingContext.self], since: start).change == .all)
        #expect(KeepTalkingRowSignal().changes(in: [KeepTalkingContext.self], since: start).change == .all)
    }
}
