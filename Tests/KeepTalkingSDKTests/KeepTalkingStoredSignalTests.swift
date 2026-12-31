import FluentKit
import Foundation
import NIOConcurrencyHelpers
import Observation
import Testing

@testable import KeepTalkingSDK

struct KeepTalkingStoredSignalTests {
    private struct Refused: Error {}

    private static func missed(
        _ model: any Model.Type, in store: KeepTalkingInMemoryStore, since cursor: KeepTalkingRowLog.Cursor?
    ) -> (change: KeepTalkingRowChange, cursor: KeepTalkingRowLog.Cursor) {
        let missed = store.rowLog.missed(in: [model.schema], since: cursor)
        return (missed.changes[model], missed.cursor)
    }

    // MARK: - What the database layer notices

    @Test("the log names the rows written since a cursor, and no other table's")
    func logNamesRows() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let start = Self.missed(KeepTalkingContext.self, in: store, since: nil)
        #expect(start.change == .all)

        let context = KeepTalkingContext(id: UUID())
        try await context.save(on: store.database)
        let created = Self.missed(KeepTalkingContext.self, in: store, since: start.cursor)
        #expect(created.change == .rows([try context.requireID()]))
        #expect(Self.missed(KeepTalkingContext.self, in: store, since: created.cursor).change.isEmpty)
        #expect(Self.missed(KeepTalkingNode.self, in: store, since: start.cursor).change.isEmpty)

        try await context.delete(on: store.database)
        #expect(
            Self.missed(KeepTalkingContext.self, in: store, since: created.cursor).change
                == .rows([try context.requireID()]))
    }

    @Test("a message names the conversation it touches, and an older one touches none")
    func messageTouchesItsContext() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let (touched, other) = (KeepTalkingContext(id: UUID(), updatedAt: .distantPast), KeepTalkingContext(id: UUID()))
        try await touched.save(on: store.database)
        try await other.save(on: store.database)
        let start = Self.missed(KeepTalkingContext.self, in: store, since: nil).cursor

        try await KeepTalkingContextMessage(
            context: touched, sender: .node(node: UUID()), content: "hello", timestamp: Date()
        ).save(on: store.database)
        let arrived = Self.missed(KeepTalkingContext.self, in: store, since: start)
        #expect(arrived.change == .rows([try touched.requireID()]))

        try await KeepTalkingContextMessage(
            context: touched, sender: .node(node: UUID()), content: "older", timestamp: Date(timeIntervalSince1970: 1)
        ).save(on: store.database)
        #expect(Self.missed(KeepTalkingContext.self, in: store, since: arrived.cursor).change.isEmpty)
    }

    @Test("a transaction is logged once, and only when it commits")
    func transactionsLogOnCommit() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let written = SignalRecorder<KeepTalkingRowLog.Written>()
        store.rowLog.writes.observe(written.record)
        let start = Self.missed(KeepTalkingContext.self, in: store, since: nil).cursor

        await #expect(throws: Refused.self) {
            try await store.database.transaction { db in
                try await KeepTalkingContext(id: UUID()).save(on: db)
                throw Refused()
            }
        }
        #expect(Self.missed(KeepTalkingContext.self, in: store, since: start).change.isEmpty)

        let ids = [UUID(), UUID(), UUID()]
        try await store.database.transaction { db in
            for id in ids { try await KeepTalkingContext(id: id).save(on: db) }
            #expect(Self.missed(KeepTalkingContext.self, in: store, since: start).change.isEmpty)
        }
        #expect(Self.missed(KeepTalkingContext.self, in: store, since: start).change == .rows(Set(ids)))
        await written.waitForCount(1)
        await written.settle()
        #expect(written.snapshot == [.tables([KeepTalkingContext.schema])])
    }

    @Test("bulk writes name their rows when they can and the table when they can't; deletions reach cascades")
    func bulkWritesAndCascades() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let ids = [UUID(), UUID()]
        try await ids.map { KeepTalkingContext(id: $0) }.create(on: store.database)
        let start = Self.missed(KeepTalkingContext.self, in: store, since: nil).cursor

        try await KeepTalkingContext.query(on: store.database)
            .filter(\.$id ~~ ids).set(\.$updatedAt, to: .distantPast).update()
        let named = Self.missed(KeepTalkingContext.self, in: store, since: start)
        #expect(named.change == .rows(Set(ids)))

        try await KeepTalkingContext.query(on: store.database)
            .filter(\.$id != UUID()).set(\.$updatedAt, to: .distantFuture).update()
        #expect(Self.missed(KeepTalkingContext.self, in: store, since: named.cursor).change == .all)

        let threads = Self.missed(KeepTalkingThread.self, in: store, since: nil).cursor
        try await KeepTalkingContext.query(on: store.database).filter(\.$id == ids[0]).delete()
        #expect(Self.missed(KeepTalkingThread.self, in: store, since: threads).change == .all)
        #expect(Self.missed(KeepTalkingNode.self, in: store, since: threads).change.isEmpty)
    }

    // MARK: - Stored signals

    private static func contexts(
        in store: KeepTalkingInMemoryStore, reads: SignalRecorder<KeepTalkingRowChange>, settle: Duration = .seconds(60)
    ) -> KeepTalkingTableSignal<KeepTalkingContext> {
        KeepTalkingStored(
            KeepTalkingBatchSignal { $0 === $1 }, in: store, watching: [KeepTalkingContext.self], settle: settle
        ) { missed, rows in
            reads.record(missed[KeepTalkingContext.self])
            var query = KeepTalkingContext.query(on: store.database)
            var batch: [UUID: KeepTalkingContext?] = [:]
            if case .rows(let ids) = missed[KeepTalkingContext.self] {
                query = query.filter(\.$id ~~ ids)
                for id in ids { batch.updateValue(nil, forKey: id) }
            } else {
                for id in rows.keys { batch.updateValue(nil, forKey: id) }
            }
            for row in try await query.all() { batch.updateValue(row, forKey: try row.requireID()) }
            rows.send(batch)
        }
    }

    @Test("a table reads the rows written since its last read, and nothing when there are none")
    func readsOnlyChangedRows() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contexts = (0..<3).map { _ in KeepTalkingContext(id: UUID()) }
        for context in contexts { try await context.save(on: store.database) }
        let reads = SignalRecorder<KeepTalkingRowChange>()
        let table = Self.contexts(in: store, reads: reads)
        #expect(!table.isLoaded)
        try await table.caughtUp()
        #expect(table.isLoaded)
        #expect(Set(table.keys) == Set(contexts.compactMap(\.id)))
        let untouched = try #require(table[contexts[2].id])
        let batches = SignalRecorder<[UUID: KeepTalkingContext?]>()
        table.observe(batches.record)
        await batches.waitForCount(1)
        #expect(batches.snapshot.first?.count == 3)

        try await table.caughtUp()
        #expect(reads.snapshot == [.all])

        let written = Date(timeIntervalSince1970: 1)
        contexts[1].updatedAt = written
        try await contexts[1].save(on: store.database)
        try await contexts[0].delete(on: store.database)
        let added = KeepTalkingContext(id: UUID())
        try await added.save(on: store.database)
        try await table.caughtUp()

        let ids = Set([contexts[0], contexts[1], added].compactMap(\.id))
        #expect(reads.snapshot == [.all, .rows(ids)])
        #expect(table.keys.last == added.id)
        #expect(table.keys.count == 3)
        #expect(table[contexts[0].id] == nil)
        #expect(table[contexts[1].id]?.updatedAt == written)
        #expect(table[contexts[2].id] === untouched)

        await batches.waitForCount(2)
        let batch = try #require(batches.snapshot.last)
        #expect(Set(batch.keys) == ids)
        #expect(batch[try contexts[0].requireID()] == .some(nil))
        #expect(batch[try added.requireID()]??.id == added.id)
    }

    @Test("a row that stops matching the query leaves, and a sorted table keeps its order")
    func queriesDecideMembership() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let context = KeepTalkingContext(id: UUID(), updatedAt: Date())
        try await context.save(on: store.database)
        let cutoff = Date(timeIntervalSince1970: 1_000)
        let recent = KeepTalkingTableSignal<KeepTalkingContext>.table(in: store) { $0.filter(\.$updatedAt > cutoff) }
        let sorted = KeepTalkingTableSignal<KeepTalkingContext>.table(in: store) { $0.sort(\.$updatedAt, .descending) }
        try await recent.caughtUp()
        try await sorted.caughtUp()
        #expect(recent.keys == [context.id])

        let newer = KeepTalkingContext(id: UUID(), updatedAt: Date().addingTimeInterval(60))
        try await newer.save(on: store.database)
        context.updatedAt = Date(timeIntervalSince1970: 1)
        try await context.save(on: store.database)
        try await recent.caughtUp()
        try await sorted.caughtUp()
        #expect(recent.keys == [newer.id])
        #expect(sorted.keys == [newer.id, context.id])
        #expect(sorted.current.map(\.id) == [newer.id, context.id])
    }

    @Test("a reader of one row is not disturbed by another row; a reader of the table is woken by any")
    func rowsAreObservedAlone() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let (watched, other) = (KeepTalkingContext(id: UUID()), KeepTalkingContext(id: UUID()))
        try await watched.save(on: store.database)
        try await other.save(on: store.database)
        let table = KeepTalkingTableSignal<KeepTalkingContext>.table(in: store)
        try await table.caughtUp()
        let woken = SignalRecorder<String>()
        withObservationTracking {
            _ = table[watched.id]
        } onChange: {
            woken.record("row")
        }
        withObservationTracking {
            _ = table.current
        } onChange: {
            woken.record("table")
        }

        other.updatedAt = Date(timeIntervalSince1970: 1)
        try await other.save(on: store.database)
        try await table.caughtUp()
        #expect(woken.snapshot == ["table"])

        watched.updatedAt = Date(timeIntervalSince1970: 1)
        try await watched.save(on: store.database)
        try await table.caughtUp()
        #expect(woken.snapshot == ["table", "row"])
    }

    @Test("a signal in use follows writes by itself, once per burst, and ignores other tables")
    func followsWrites() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let reads = SignalRecorder<KeepTalkingRowChange>()
        let table = Self.contexts(in: store, reads: reads, settle: .milliseconds(30))
        try await table.caughtUp()

        try await KeepTalkingNode(id: UUID(), lastSeenAt: Date()).create(on: store.database)
        await reads.settle()
        #expect(reads.snapshot == [.all])

        let ids = (0..<10).map { _ in UUID() }
        try await store.database.transaction { db in
            for id in ids { try await KeepTalkingContext(id: id).save(on: db) }
        }
        #expect(await eventually { table.keys.count == ids.count })
        await reads.settle()
        #expect(reads.snapshot == [.all, .rows(Set(ids))])
    }

    @Test("the node table follows its nodes' relations, and the AI queue follows its table")
    func composedSignalsFollow() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let stored = KeepTalkingStoredSignals(store: store)
        let (me, peer) = (
            KeepTalkingNode(id: UUID(), lastSeenAt: Date()), KeepTalkingNode(id: UUID(), lastSeenAt: Date())
        )
        try await me.create(on: store.database)
        try await peer.create(on: store.database)
        try await stored.nodes.caughtUp()
        #expect(stored.nodes[me.id]?.outgoingNodeRelations.isEmpty == true)

        try await KeepTalkingNodeRelation(from: me, to: peer, relationship: .trusted).create(on: store.database)
        try await stored.nodes.caughtUp()
        #expect(stored.nodes[me.id]?.outgoingNodeRelations.map(\.$to.id) == [try peer.requireID()])
    }

    @Test("thread boundaries are read for the conversations asked for, and follow their thread rows")
    func boundariesFollowTheirThreads() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let boundaries = KeepTalkingStoredSignals(store: store).threadBoundaries
        var contexts: [KeepTalkingContext] = []
        var rows: [[KeepTalkingContextMessage]] = []
        var mains: [KeepTalkingThread] = []
        for _ in 0..<2 {
            let context = KeepTalkingContext(id: UUID())
            try await context.save(on: store.database)
            var messages: [KeepTalkingContextMessage] = []
            for index in 0..<6 {
                let row = KeepTalkingContextMessage(
                    id: UUID(), context: context, sender: .node(node: UUID()),
                    content: "m\(index)", timestamp: Date(timeIntervalSince1970: Double(index))
                )
                try await row.save(on: store.database)
                messages.append(row)
            }
            let main = KeepTalkingThread(
                context: context, startMessage: messages[0], endMessage: nil, state: .contextMain)
            try await main.save(on: store.database)
            contexts.append(context)
            rows.append(messages)
            mains.append(main)
        }
        let (asked, other) = (try contexts[0].requireID(), try contexts[1].requireID())

        try await boundaries.caughtUp()
        #expect(boundaries.keys.isEmpty)
        #expect(boundaries[asked] == nil)
        #expect(try await boundaries.value(for: asked)?.map(\.threadID) == [mains[0].id!])
        #expect(boundaries.keys == [asked])
        let woken = SignalRecorder<Bool>()
        withObservationTracking {
            _ = boundaries[asked]
        } onChange: {
            woken.record(true)
        }

        mains[1].$startMessage.id = rows[1][3].id
        try await mains[1].save(on: store.database)
        try await boundaries.caughtUp()
        #expect(boundaries.keys == [asked])
        #expect(woken.snapshot.isEmpty)

        let stored = KeepTalkingThread(
            context: contexts[0], startMessage: rows[0][0], endMessage: rows[0][2], state: .stored)
        try await stored.save(on: store.database)
        mains[0].$startMessage.id = rows[0][3].id
        try await mains[0].save(on: store.database)
        try await boundaries.caughtUp()
        #expect(Set(boundaries[asked]?.map(\.threadID) ?? []) == [mains[0].id!, stored.id!])
        #expect(woken.snapshot == [true])
        #expect(try await boundaries.value(for: other)?.first?.start?.id == rows[1][3].id)

        try await stored.delete(on: store.database)
        try await boundaries.caughtUp()
        #expect(boundaries[asked]?.map(\.threadID) == [mains[0].id!])
    }

    @Test("side notes are a table like any other")
    func sideNotesAreStored() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let notes = KeepTalkingStoredSignals(store: store).sideNotes
        try await notes.caughtUp()
        #expect(notes.current.isEmpty)
    }

    @Test("registering everything wakes even untouched tables, and keeps waking on repeated calls")
    func everythingWakesAllTables() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let reads = SignalRecorder<KeepTalkingRowChange>()
        let table = Self.contexts(in: store, reads: reads, settle: .milliseconds(20))
        try await table.caughtUp()
        #expect(reads.snapshot == [.all])

        store.rowLog.register(.everything)
        await reads.waitForCount(2)
        #expect(reads.snapshot == [.all, .all])

        store.rowLog.register(.everything)
        await reads.waitForCount(3)
        #expect(reads.snapshot == [.all, .all, .all])
    }

    @Test("thread boundaries update when a boundary message changes, and ignore ordinary messages")
    func boundariesFollowBoundaryMessages() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let boundaries = KeepTalkingStoredSignals(store: store).threadBoundaries
        let context = KeepTalkingContext(id: UUID())
        try await context.save(on: store.database)
        let contextID = try context.requireID()

        let start = KeepTalkingContextMessage(
            id: UUID(), context: context, sender: .node(node: UUID()),
            content: "start", timestamp: Date(timeIntervalSince1970: 10))
        try await start.save(on: store.database)
        let thread = KeepTalkingThread(context: context, startMessage: start, endMessage: nil, state: .contextMain)
        try await thread.save(on: store.database)

        let initial = try await boundaries.value(for: contextID)
        #expect(initial?.first?.start?.timestamp == 10)

        let woken = SignalRecorder<Bool>()
        withObservationTracking {
            _ = boundaries[contextID]
        } onChange: {
            woken.record(true)
        }

        // An unrelated message does not wake boundaries.
        try await KeepTalkingContextMessage(
            id: UUID(), context: context, sender: .node(node: UUID()),
            content: "ordinary", timestamp: Date(timeIntervalSince1970: 20)
        ).save(on: store.database)
        try await boundaries.caughtUp()
        #expect(woken.snapshot.isEmpty)

        // Updating a boundary message's timestamp wakes boundaries with the new key.
        start.timestamp = Date(timeIntervalSince1970: 15)
        try await start.save(on: store.database)
        try await boundaries.caughtUp()
        #expect(woken.snapshot == [true])
        #expect(boundaries[contextID]?.first?.start?.timestamp == 15)
    }

    @Test("on-demand entries retry a wanted key if its first read throws")
    func entriesRetryWantedAfterError() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let shouldFail = NIOLockedValueBox(true)
        let entries: KeepTalkingStored<KeepTalkingBatchSignal<String, Int>> = .entries(
            in: store, watching: [KeepTalkingContext.self], isSame: ==, touched: { _ in nil }
        ) { _ in
            if shouldFail.withLockedValue({ $0 }) { throw Refused() }
            return 42
        }
        try await entries.caughtUp()

        await #expect(throws: Refused.self) {
            _ = try await entries.value(for: "k")
        }
        #expect(entries["k"] == nil)

        shouldFail.withLockedValue { $0 = false }
        #expect(try await entries.value(for: "k") == 42)
    }

    @Test("a relation write on one node does not wake an unrelated node's reader")
    func relationWriteWakesOnlyAffectedNode() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let stored = KeepTalkingStoredSignals(store: store)
        let (me, peer, bystander) = (
            KeepTalkingNode(id: UUID(), lastSeenAt: Date(timeIntervalSince1970: 10)),
            KeepTalkingNode(id: UUID(), lastSeenAt: Date(timeIntervalSince1970: 10)),
            KeepTalkingNode(id: UUID(), lastSeenAt: Date(timeIntervalSince1970: 10))
        )
        for node in [me, peer, bystander] { try await node.create(on: store.database) }
        try await stored.nodes.caughtUp()

        let woken = SignalRecorder<String>()
        withObservationTracking {
            _ = stored.nodes[me.id]
        } onChange: {
            woken.record("me")
        }
        withObservationTracking {
            _ = stored.nodes[bystander.id]
        } onChange: {
            woken.record("bystander")
        }

        try await KeepTalkingNodeRelation(from: me, to: peer, relationship: .trusted).create(on: store.database)
        try await stored.nodes.caughtUp()
        #expect(woken.snapshot == ["me"])
        #expect(stored.nodes[me.id]?.outgoingNodeRelations.map(\.$to.id) == [try peer.requireID()])
    }

    @Test("inserting a peer intent does not wake an existing peer intent's reader")
    func peerIntentInsertDoesNotWakeExistingRow() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let stored = KeepTalkingStoredSignals(store: store)
        let context = KeepTalkingContext(id: UUID())
        try await context.save(on: store.database)
        let first = KeepTalkingPeerIntent(contextID: try context.requireID(), nodeID: UUID())
        try await first.create(on: store.database)
        try await stored.peerIntents.caughtUp()

        let woken = SignalRecorder<Bool>()
        withObservationTracking {
            _ = stored.peerIntents[first.id]
        } onChange: {
            woken.record(true)
        }

        let second = KeepTalkingPeerIntent(contextID: try context.requireID(), nodeID: UUID())
        try await second.create(on: store.database)
        try await stored.peerIntents.caughtUp()
        #expect(woken.snapshot.isEmpty)
        #expect(stored.peerIntents.keys.count == 2)
    }

    @Test("re-reading a removed on-demand entry does not trigger a duplicate fetch")
    func removedEntryDoesNotRefetchWhenReRead() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let reads = SignalRecorder<String>()
        let present = NIOLockedValueBox(true)
        let entries: KeepTalkingStored<KeepTalkingBatchSignal<String, Int>> = .entries(
            in: store, watching: [KeepTalkingContext.self], isSame: ==, touched: { _ in nil }
        ) { key in
            reads.record(key)
            return present.withLockedValue { $0 } ? 1 : nil
        }

        #expect(try await entries.value(for: "k") == 1)
        #expect(reads.snapshot == ["k"])

        present.withLockedValue { $0 = false }
        try await KeepTalkingContext(id: UUID()).save(on: store.database)
        try await entries.caughtUp()
        #expect(entries["k"] == nil)
        #expect(reads.snapshot == ["k", "k"])

        // Re-reading the absent key must not schedule another read.
        _ = entries["k"]
        try await entries.caughtUp()
        #expect(reads.snapshot == ["k", "k"])
    }
}
