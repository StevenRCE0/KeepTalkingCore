import FluentKit
import Foundation
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import SQLKit
import SQLiteKit
import Testing

@testable import KeepTalkingSDK

/// Drives the gate through the real wrapper over a database whose queries
/// finish only when the test says so.
@Suite(.serialized)
struct DatabaseGateTests {
    @Test("each lane runs at most its width, and a waiter is granted on release")
    func laneWidths() async throws {
        let harness = try Harness(connections: 4)
        defer { harness.tearDown() }
        // interactive 4, utility 2, background 1, non-interactive ≤ 3.
        let utility = (0..<3).map { _ in harness.read(lane: .utility) }
        await harness.waitUntil { harness.pending == 2 && harness.gate.snapshot().waiting == 1 }
        #expect(harness.gate.snapshot() == .init(utility: 2, waiting: 1))

        harness.finishOne()
        await harness.waitUntil { harness.gate.snapshot().waiting == 0 }
        #expect(harness.gate.snapshot() == .init(utility: 2))

        try await harness.finish(utility)
        #expect(harness.gate.snapshot() == .init())
    }

    @Test("utility and background together never take the last connection")
    func interactiveSlotIsReserved() async throws {
        let harness = try Harness(connections: 2)
        defer { harness.tearDown() }
        // interactive 2, utility 1, background 1, non-interactive ≤ 1.
        let utility = harness.read(lane: .utility)
        await harness.waitUntil { harness.pending == 1 }
        let background = harness.read(lane: .background)
        await harness.waitUntil { harness.gate.snapshot().waiting == 1 }
        #expect(harness.gate.snapshot() == .init(utility: 1, waiting: 1))

        let interactive = harness.read(lane: .interactive)
        await harness.waitUntil { harness.pending == 2 }
        #expect(harness.gate.snapshot().interactive == 1)
        #expect(harness.gate.snapshot().utility == 1)

        try await harness.finish([utility, background, interactive])
    }

    @Test("waiters on one lane are granted in arrival order")
    func fifoWithinLane() async throws {
        let harness = try Harness(connections: 1)
        defer { harness.tearDown() }
        let order = SignalRecorder<Int>()
        let first = harness.read(lane: .interactive)
        await harness.waitUntil { harness.pending == 1 }
        var rest: [EventLoopFuture<Void>] = []
        for index in 1...3 {
            rest.append(harness.read(lane: .interactive).map { order.record(index) })
            await harness.waitUntil { harness.gate.snapshot().waiting == index }
        }

        try await harness.finish([first] + rest)
        #expect(order.snapshot == [1, 2, 3])
    }

    @Test("a more urgent waiter is granted before an earlier, less urgent one")
    func urgencyBeatsArrival() async throws {
        let harness = try Harness(connections: 1)
        defer { harness.tearDown() }
        let order = SignalRecorder<String>()
        let first = harness.read(lane: .interactive)
        await harness.waitUntil { harness.pending == 1 }
        let background = harness.read(lane: .background).map { order.record("background") }
        await harness.waitUntil { harness.gate.snapshot().waiting == 1 }
        let interactive = harness.read(lane: .interactive).map { order.record("interactive") }
        await harness.waitUntil { harness.gate.snapshot().waiting == 2 }

        try await harness.finish([first, background, interactive])
        #expect(order.snapshot == ["interactive", "background"])
    }

    @Test("only one writer runs at a time, and readers pass a blocked writer")
    func singleWriter() async throws {
        let harness = try Harness(connections: 4)
        defer { harness.tearDown() }
        let write1 = harness.write(lane: .interactive)
        await harness.waitUntil { harness.pending == 1 }
        let write2 = harness.write(lane: .interactive)
        await harness.waitUntil { harness.gate.snapshot().waiting == 1 }
        let read = harness.read(lane: .interactive)
        await harness.waitUntil { harness.pending == 2 }
        // The read was not queued behind the waiting writer.
        #expect(harness.gate.snapshot() == .init(interactive: 2, waiting: 1, writerHeld: true))

        try await harness.finish([write1, write2, read])
    }

    @Test("queries inside a transaction run on its permit")
    func transactionIsReentrant() async throws {
        let harness = try Harness(connections: 1)
        defer { harness.tearDown() }
        let database = harness.database
        // Width 1: an inner query that queued behind the block would deadlock.
        let result = try await database.transaction { _ -> EventLoopFuture<Int> in
            #expect(harness.gate.hasPermit(forWrite: true))
            let inner = database.execute(query: harness.readQuery, onOutput: { _ in })
            harness.finishAll()
            return inner.map { 7 }
        }.get()
        #expect(result == 7)
        #expect(harness.gate.snapshot() == .init())
    }

    @Test("a transaction block the driver runs later still holds its permit")
    func deferredTransactionIsReentrant() async throws {
        let harness = try Harness(connections: 1, defersBlocks: true)
        defer { harness.tearDown() }
        let database = harness.database
        // As SQLite runs it: the block is called from an event-loop callback,
        // and, as FluentKit's async `transaction` does, it starts a task.
        let result = try await database.transaction { db -> EventLoopFuture<Int> in
            db.eventLoop.makeFutureWithTask {
                // Width 1: an inner query that queued behind the block would
                // deadlock, so a missing mark fails here instead.
                guard harness.gate.hasPermit(forWrite: true) else { return -1 }
                let inner: EventLoopFuture<Void> = database.execute(query: harness.readQuery, onOutput: { _ in })
                harness.finishAll()
                try await inner.get()
                return 7
            }
        }.get()
        #expect(result == 7)
        #expect(harness.gate.snapshot() == .init())
    }

    @Test("the lane follows the task's priority unless set explicitly")
    func laneFromPriority() async throws {
        // Observed without awaiting the task, which would escalate it.
        let seen = SignalRecorder<KeepTalkingDatabaseLane>()
        Task.detached(priority: .background) { seen.record(KeepTalkingDatabaseLane.current) }
        await seen.waitForCount(1)
        #expect(seen.snapshot == [.background])
        let urgent = await Task.detached(priority: .userInitiated) { KeepTalkingDatabaseLane.current }.value
        #expect(urgent == .interactive)
        let explicit = await Task.detached(priority: .userInitiated) {
            await withDatabaseLane(.background) { KeepTalkingDatabaseLane.current }
        }.value
        #expect(explicit == .background)
        let child = await Task.detached(priority: .userInitiated) {
            await withDatabaseLane(.utility) {
                await withTaskGroup(of: KeepTalkingDatabaseLane.self) { group in
                    group.addTask { KeepTalkingDatabaseLane.current }
                    return await group.next()!
                }
            }
        }.value
        #expect(child == .utility)
    }

    @Test("activity counts granted operations only, without a blip at handoff")
    func activityCountsGrantedOnly() async throws {
        let harness = try Harness(connections: 1)
        defer { harness.tearDown() }

        let first = harness.read(lane: .interactive)
        await harness.waitUntil { harness.pending == 1 }
        let second = harness.read(lane: .interactive)
        await harness.waitUntil { harness.gate.snapshot().waiting == 1 }
        #expect(harness.activity.isBusy)

        harness.finishOne()
        await harness.waitUntil { harness.gate.snapshot().waiting == 0 }
        try await first.get()
        #expect(harness.activity.isBusy)
        #expect(harness.events.snapshot.isEmpty)

        try await harness.finish([second])
        await harness.events.waitForCount(1)
        #expect(harness.events.snapshot == [.idle])
        #expect(!harness.activity.isBusy)
    }

    @Test("while paused, what runs finishes and nothing else reaches the database")
    func pauseHoldsNewOperations() async throws {
        let harness = try Harness(connections: 4)
        defer { harness.tearDown() }
        let running = harness.write(lane: .interactive)
        await harness.waitUntil { harness.pending == 1 }
        let queued = harness.write(lane: .interactive)
        await harness.waitUntil { harness.gate.snapshot().waiting == 1 }

        #expect(!harness.activity.pause())
        let late = harness.read(lane: .interactive)
        await harness.waitUntil { harness.gate.snapshot().waiting == 2 }
        #expect(harness.pending == 1)
        #expect(harness.events.snapshot == [.waiting])

        harness.finishOne()
        try await running.get()
        await harness.events.waitForCount(3)
        #expect(harness.events.snapshot == [.waiting, .idle, .waiting])
        #expect(harness.activity.pause())
        #expect(harness.pending == 0)
        #expect(harness.gate.snapshot() == .init(waiting: 2))

        harness.activity.resume()
        await harness.waitUntil { harness.pending == 2 }
        #expect(harness.gate.snapshot() == .init(interactive: 2, writerHeld: true))
        try await harness.finish([queued, late])
    }

    @Test("a transaction that runs when the pause comes finishes all its queries")
    func pauseLetsTransactionFinish() async throws {
        let harness = try Harness(connections: 1, defersBlocks: true)
        defer { harness.tearDown() }
        let database = harness.database
        let result = try await database.transaction { db -> EventLoopFuture<Int> in
            db.eventLoop.makeFutureWithTask {
                #expect(!harness.activity.pause())
                let inner: EventLoopFuture<Void> = database.execute(query: harness.writeQuery, onOutput: { _ in })
                guard harness.pending == 1 else { return -1 }
                harness.finishAll()
                try await inner.get()
                return 7
            }
        }.get()
        #expect(result == 7)
        await harness.events.waitForCount(1)
        #expect(harness.activity.pause())
    }

    @Test("a pause that must not interrupt is refused while something runs")
    func pauseIfIdle() async throws {
        let harness = try Harness(connections: 2)
        defer { harness.tearDown() }
        let running = harness.read(lane: .interactive)
        await harness.waitUntil { harness.pending == 1 }
        #expect(!harness.activity.pauseIfIdle())
        let other = harness.read(lane: .interactive)
        await harness.waitUntil { harness.pending == 2 }

        try await harness.finish([running, other])
        await harness.events.waitForCount(1)
        #expect(harness.activity.pauseIfIdle())
        let late = harness.read(lane: .interactive)
        await harness.events.waitForCount(2)
        #expect(harness.pending == 0)
        harness.activity.resume()
        try await harness.finish([late])
    }

    @Test("a mixed burst on a real store all completes")
    func stressOnStore() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let database = store.database
        try await KeepTalkingContext(id: UUID()).save(on: database)
        let lanes = KeepTalkingDatabaseLane.allCases

        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<500 {
                let lane = lanes[index % lanes.count]
                group.addTask {
                    try await withDatabaseLane(lane) {
                        if index % 5 == 0 {
                            try await KeepTalkingContext(id: UUID()).save(on: database)
                        } else {
                            _ = try await KeepTalkingContext.query(on: database).count()
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        #expect(try await KeepTalkingContext.query(on: database).count() == 101)
    }

    @Test("withDatabase hands its body the database and runs it on the lane")
    func withDatabaseHandsDatabaseAndLane() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()

        let laneSeen = try await withDatabase(store.database, lane: .background) { database in
            try await KeepTalkingContext(id: contextID).save(on: database)
            #expect(try await KeepTalkingContext.find(contextID, on: database) != nil)
            return KeepTalkingDatabaseLane.current
        }
        #expect(laneSeen == .background)
    }

    @Test("held read permit does not bypass write serialization or another gate")
    func heldPermitIsScopedPerGateAndWriteLevel() throws {
        let harness = try Harness(connections: 2)
        defer { harness.tearDown() }
        let otherGate = DatabaseGate(connections: 2)

        harness.gate.withHeldPermit(isWrite: false) {
            #expect(harness.gate.hasPermit(forWrite: false))
            #expect(!harness.gate.hasPermit(forWrite: true))
            #expect(!otherGate.hasPermit(forWrite: false))

            // Even with a read permit held, a nested write must still queue behind an active writer.
            let activeWrite = harness.write(lane: .interactive)
            harness.spinUntil { harness.pending == 1 }
            #expect(harness.pending == 1)

            let nestedWrite = harness.write(lane: .interactive)
            #expect(harness.pending == 1)

            harness.finishOne()
            _ = try? activeWrite.wait()
            harness.spinUntil { harness.pending == 1 }
            harness.finishOne()
            _ = try? nestedWrite.wait()
        }

        harness.gate.withHeldPermit(isWrite: true) {
            #expect(harness.gate.hasPermit(forWrite: true))
            #expect(!otherGate.hasPermit(forWrite: false))
        }
    }

    @Test("withTransaction hands its body the transaction and rolls back on throw")
    func withTransactionHandsTransaction() async throws {
        struct IntentionalRollback: Error {}

        let store = try await KeepTalkingInMemoryStore.make()
        let rolledBackID = UUID()
        let committedID = UUID()

        await #expect(throws: IntentionalRollback.self) {
            try await store.withTransaction { transaction in
                try await KeepTalkingContext(id: rolledBackID).save(on: transaction)
                throw IntentionalRollback()
            }
        }
        #expect(try await KeepTalkingContext.find(rolledBackID, on: store.database) == nil)

        try await KeepTalkingSDK.withTransaction(on: store.database, lane: .utility) { transaction in
            try await KeepTalkingContext(id: committedID).save(on: transaction)
        }
        #expect(try await KeepTalkingContext.find(committedID, on: store.database) != nil)
    }
}

// MARK: - Harness

/// A wrapper over `ManualDatabase`: every query returns a promise the test
/// completes with `finishOne` / `finishAll`.
private final class Harness: @unchecked Sendable {
    let group: MultiThreadedEventLoopGroup
    let manual: ManualDatabase
    let activity = KeepTalkingDatabaseActivity()
    let events = SignalRecorder<KeepTalkingDatabaseActivity.Event>()
    let gate: DatabaseGate
    let database: ActivityReportingDatabase

    /// `DatabaseQuery`'s initializer is internal to FluentKit; a builder's
    /// query is the public way to one.
    var readQuery: DatabaseQuery {
        KeepTalkingContext.query(on: database).query
    }
    var writeQuery: DatabaseQuery {
        var query = readQuery
        query.action = .create
        return query
    }

    /// - Parameter defersBlocks: run transaction and connection blocks from a
    ///   later event-loop tick, as the SQLite driver does, rather than inline.
    init(connections: Int, defersBlocks: Bool = false) throws {
        group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        manual = ManualDatabase(eventLoop: group.next(), defersBlocks: defersBlocks)
        activity.observe(events.record)
        gate = DatabaseGate(connections: connections, activity: activity)
        database = ActivityReportingDatabase(base: manual, gate: gate)
    }

    func tearDown() {
        manual.failAll()
        try? group.syncShutdownGracefully()
    }

    var pending: Int { manual.pending }

    func read(lane: KeepTalkingDatabaseLane) -> EventLoopFuture<Void> {
        KeepTalkingDatabaseLane.$explicit.withValue(lane) {
            database.execute(query: readQuery, onOutput: { _ in })
        }
    }

    func write(lane: KeepTalkingDatabaseLane) -> EventLoopFuture<Void> {
        KeepTalkingDatabaseLane.$explicit.withValue(lane) {
            database.execute(query: writeQuery, onOutput: { _ in })
        }
    }

    func finishOne() { manual.finishOne() }
    func finishAll() { manual.finishAll() }

    /// Finishes operations as they reach the database, until all of `futures` are done.
    /// A granted one gets there a moment later, so finishing just once can miss it.
    func finish(_ futures: [EventLoopFuture<Void>]) async throws {
        let done = NIOLockedValueBox(0)
        for future in futures { future.whenComplete { _ in done.withLockedValue { $0 += 1 } } }
        await waitUntil {
            self.finishAll()
            return done.withLockedValue { $0 } == futures.count
        }
        try #require(done.withLockedValue { $0 } == futures.count)
        for future in futures { try await future.get() }
    }

    func spinUntil(_ condition: () -> Bool) {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition(), ContinuousClock.now < deadline {
            usleep(1_000)
        }
    }

    func waitUntil(_ condition: @escaping () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

private struct ManualConfiguration: DatabaseConfiguration {
    var middleware: [any AnyModelMiddleware] = []
    func makeDriver(for databases: Databases) -> any DatabaseDriver { fatalError("unused") }
}

/// Every operation is a promise; nothing completes until told to.
private final class ManualDatabase: Database, SQLDatabase, @unchecked Sendable {
    let eventLoop: any EventLoop
    let context: DatabaseContext
    let inTransaction = false
    /// Run blocks from a later event-loop tick, as SQLite does after `BEGIN`.
    let defersBlocks: Bool
    private let promises = NIOLockedValueBox<[EventLoopPromise<Void>]>([])

    init(eventLoop: any EventLoop, defersBlocks: Bool = false) {
        self.eventLoop = eventLoop
        self.defersBlocks = defersBlocks
        self.context = DatabaseContext(
            configuration: ManualConfiguration(),
            logger: Logger(label: "manual"),
            eventLoop: eventLoop
        )
    }

    var pending: Int { promises.withLockedValue { $0.count } }

    func finishOne() {
        let promise = promises.withLockedValue { $0.isEmpty ? nil : $0.removeFirst() }
        promise?.succeed(())
    }

    func finishAll() {
        let all = promises.withLockedValue { promises in
            defer { promises.removeAll() }
            return promises
        }
        for promise in all { promise.succeed(()) }
    }

    func failAll() {
        let all = promises.withLockedValue { promises in
            defer { promises.removeAll() }
            return promises
        }
        struct TornDown: Error {}
        for promise in all { promise.fail(TornDown()) }
    }

    private func pendingFuture() -> EventLoopFuture<Void> {
        let promise = eventLoop.makePromise(of: Void.self)
        promises.withLockedValue { $0.append(promise) }
        return promise.futureResult
    }

    // Database
    func execute(query: DatabaseQuery, onOutput: @escaping @Sendable (any DatabaseOutput) -> Void) -> EventLoopFuture<
        Void
    > {
        pendingFuture()
    }
    func execute(schema: DatabaseSchema) -> EventLoopFuture<Void> { pendingFuture() }
    func execute(enum: DatabaseEnum) -> EventLoopFuture<Void> { pendingFuture() }
    func transaction<T>(_ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>) -> EventLoopFuture<T> {
        run(closure)
    }
    func withConnection<T>(_ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>) -> EventLoopFuture<T> {
        run(closure)
    }
    private func run<T>(_ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>) -> EventLoopFuture<T> {
        guard defersBlocks else { return closure(self) }
        let promise = eventLoop.makePromise(of: T.self)
        eventLoop.execute {
            let isolated = promise.assumeIsolated()
            closure(self).assumeIsolated().whenComplete { result in
                isolated.completeWith(result)
            }
        }

        return promise.futureResult
    }

    // SQLDatabase
    var dialect: any SQLDialect { SQLiteDialect() }
    var version: (any SQLDatabaseReportedVersion)? { nil }
    var queryLogLevel: Logger.Level? { nil }
    func execute(sql query: any SQLExpression, _ onRow: @escaping @Sendable (any SQLRow) -> Void) -> EventLoopFuture<
        Void
    > {
        pendingFuture()
    }
}
