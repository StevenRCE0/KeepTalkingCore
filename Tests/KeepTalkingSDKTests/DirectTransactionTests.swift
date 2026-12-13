import FluentKit
import Foundation
import SQLKit
import Testing

@testable import KeepTalkingSDK

struct DirectTransactionTests {
    private let mac = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    private let phone = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

    @Test("the hybrid counter passes every counter seen and never falls behind the wall clock")
    func hybridCounterOrdering() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let wall = KeepTalkingRegisterVersion.hybridCounter(at: now)

        #expect(KeepTalkingRegisterVersion.hybridCounter(after: nil, at: now) == wall)
        #expect(KeepTalkingRegisterVersion.hybridCounter(after: wall - 5, at: now) == wall)
        #expect(KeepTalkingRegisterVersion.hybridCounter(after: wall + 7, at: now) == wall + 8)
        #expect(
            KeepTalkingRegisterVersion.hybridCounter(at: now.addingTimeInterval(0.001)) > wall
        )
    }

    @Test("a second write to a subject replaces its row with a newer version")
    func writeSupersedesInPlace() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        let first = try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
            .contextName(contextID: contextID, name: "Plans"),
            by: mac
        )(store.database)
        let second = try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
            .contextName(contextID: contextID, name: "Trip"),
            by: mac
        )(store.database)

        #expect(second.version > first.version)
        let rows = try await KeepTalkingDirectTransactionActuator.directTransactions()(store.database)
        #expect(rows == [second])
        let unapplied =
            try await KeepTalkingDirectTransactionActuator
            .unappliedDirectTransactions()(store.database)
        #expect(unapplied.isEmpty)
        await store.shutdown()
    }

    @Test("merge adopts only strictly newer versions, leaves them unapplied, and is idempotent")
    func mergeTakesNewerOnly() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        let local = try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
            .contextName(contextID: contextID, name: "Plans"),
            by: mac
        )(store.database)

        let older = KeepTalkingDirectTransactionDTO(
            body: .contextName(contextID: contextID, name: "Old"),
            versionCounter: local.versionCounter - 1,
            versionWriter: phone
        )
        let newer = KeepTalkingDirectTransactionDTO(
            body: .contextName(contextID: contextID, name: "Trip"),
            versionCounter: local.versionCounter,
            versionWriter: phone
        )
        let membership = KeepTalkingDirectTransactionDTO(
            body: .contextMembership(contextID: contextID, member: true),
            versionCounter: 1,
            versionWriter: phone
        )

        let rejected =
            try await KeepTalkingDirectTransactionActuator
            .mergeDirectTransactions([older])(store.database)
        #expect(rejected.isEmpty)

        let adopted =
            try await KeepTalkingDirectTransactionActuator
            .mergeDirectTransactions([newer, membership])(store.database)
        #expect(Set(adopted.map(\.subject)) == [newer.subject, membership.subject])

        let again =
            try await KeepTalkingDirectTransactionActuator
            .mergeDirectTransactions([newer, membership, older])(store.database)
        #expect(again.isEmpty)

        let rows = try await KeepTalkingDirectTransactionActuator.directTransactions()(store.database)
        #expect(rows == [membership, newer])
        let unapplied =
            try await KeepTalkingDirectTransactionActuator
            .unappliedDirectTransactions()(store.database)
        #expect(unapplied == [membership, newer])
        await store.shutdown()
    }

    @Test("one batch carrying a subject twice keeps the newer row")
    func mergeBatchKeepsNewest() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        let low = KeepTalkingDirectTransactionDTO(
            body: .contextMembership(contextID: contextID, member: true),
            versionCounter: 5,
            versionWriter: phone
        )
        let high = KeepTalkingDirectTransactionDTO(
            body: .contextMembership(contextID: contextID, member: false),
            versionCounter: 5,
            versionWriter: UUID(uuidString: "FFFFFFFF-0000-0000-0000-000000000000")!
        )

        let adopted =
            try await KeepTalkingDirectTransactionActuator
            .mergeDirectTransactions([high, low])(store.database)
        #expect(adopted == [high])
        let rows = try await KeepTalkingDirectTransactionActuator.directTransactions()(store.database)
        #expect(rows == [high])
        await store.shutdown()
    }

    @Test("marking applied only lands on the version that was applied")
    func markAppliedMatchesVersion() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        let first = KeepTalkingDirectTransactionDTO(
            body: .contextMembership(contextID: contextID, member: true),
            versionCounter: 10,
            versionWriter: phone
        )
        let second = KeepTalkingDirectTransactionDTO(
            body: .contextMembership(contextID: contextID, member: false),
            versionCounter: 11,
            versionWriter: phone
        )
        try await KeepTalkingDirectTransactionActuator.mergeDirectTransactions([first])(store.database)
        try await KeepTalkingDirectTransactionActuator.mergeDirectTransactions([second])(store.database)

        try await KeepTalkingDirectTransactionActuator.markDirectTransactionApplied(first)(store.database)
        var unapplied =
            try await KeepTalkingDirectTransactionActuator
            .unappliedDirectTransactions()(store.database)
        #expect(unapplied == [second])

        try await KeepTalkingDirectTransactionActuator.markDirectTransactionApplied(second)(store.database)
        unapplied =
            try await KeepTalkingDirectTransactionActuator
            .unappliedDirectTransactions()(store.database)
        #expect(unapplied.isEmpty)
        await store.shutdown()
    }

    @Test("an edit made after receiving a row from a fast clock still wins")
    func localEditAfterMergeWins() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        let ahead = KeepTalkingDirectTransactionDTO(
            body: .contextName(contextID: contextID, name: "From the future"),
            versionCounter: KeepTalkingRegisterVersion.hybridCounter(
                at: .now.addingTimeInterval(3_600)
            ),
            versionWriter: phone
        )
        try await KeepTalkingDirectTransactionActuator.mergeDirectTransactions([ahead])(store.database)

        let edit = try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
            .contextName(contextID: contextID, name: "Mine"),
            by: mac
        )(store.database)
        #expect(edit.version > ahead.version)
        await store.shutdown()
    }

    @Test("creating, renaming and leaving a conversation each make the change and record its row")
    func membershipOperationsRecordRows() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        let created = try await KeepTalkingContextActuator.recordContextCreation(
            contextID: contextID,
            named: "  Plans ",
            by: mac
        )(store.database)
        #expect(
            created.map(\.body) == [
                .contextMembership(contextID: contextID, member: true),
                .contextName(contextID: contextID, name: "Plans"),
            ])
        #expect(try await KeepTalkingNodesActuator.alias(for: .context(contextID))(store.database) == "Plans")

        let renamed = try await KeepTalkingContextActuator.recordContextRename(
            contextID,
            to: "",
            by: mac
        )(store.database)
        #expect(renamed.body == .contextName(contextID: contextID, name: nil))
        #expect(try await KeepTalkingNodesActuator.alias(for: .context(contextID))(store.database) == nil)

        let left = try await KeepTalkingContextActuator.recordContextLeave(contextID, by: mac)(store.database)
        #expect(left.body == .contextMembership(contextID: contextID, member: false))
        #expect(try await KeepTalkingContext.find(contextID, on: store.database) == nil)
        let unapplied =
            try await KeepTalkingDirectTransactionActuator
            .unappliedDirectTransactions()(store.database)
        #expect(unapplied.isEmpty)
        await store.shutdown()
    }

    @Test("an owned join lands only while membership is true, named by the synced row")
    func ownedJoinFollowsMembership() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let contextID = UUID()
        let join = KeepTalkingOwnedContextJoin(
            contextID: contextID,
            groupSecret: Data(repeating: 1, count: 32),
            name: "From the bundle",
            updatedAt: Date(timeIntervalSince1970: 1_780_000_000)
        )
        #expect(try await !KeepTalkingContextActuator.applyContextJoin(join)(store.database))

        try await KeepTalkingDirectTransactionActuator.mergeDirectTransactions([
            KeepTalkingDirectTransactionDTO(
                body: .contextMembership(contextID: contextID, member: true),
                versionCounter: 1,
                versionWriter: phone
            ),
            KeepTalkingDirectTransactionDTO(
                body: .contextName(contextID: contextID, name: "Synced"),
                versionCounter: 2,
                versionWriter: phone
            ),
        ])(store.database)
        #expect(try await KeepTalkingContextActuator.applyContextJoin(join)(store.database))
        #expect(try await !KeepTalkingContextActuator.applyContextJoin(join)(store.database))
        #expect(try await KeepTalkingNodesActuator.alias(for: .context(contextID))(store.database) == "Synced")
        let context = try await KeepTalkingContext.find(contextID, on: store.database)
        #expect(context?.updatedAt == join.updatedAt)
        var unapplied =
            try await KeepTalkingDirectTransactionActuator
            .unappliedDirectTransactions()(store.database)
        #expect(unapplied.isEmpty)

        try await KeepTalkingDirectTransactionActuator.mergeDirectTransactions([
            KeepTalkingDirectTransactionDTO(
                body: .contextMembership(contextID: contextID, member: false),
                versionCounter: 3,
                versionWriter: phone
            )
        ])(store.database)
        try await KeepTalkingContextActuator.applyContextLeave(contextID)(store.database)
        #expect(try await KeepTalkingContext.find(contextID, on: store.database) == nil)
        #expect(try await !KeepTalkingContextActuator.applyContextJoin(join)(store.database))
        #expect(try await KeepTalkingContext.find(contextID, on: store.database) == nil)
        unapplied =
            try await KeepTalkingDirectTransactionActuator
            .unappliedDirectTransactions()(store.database)
        #expect(unapplied.isEmpty)
        await store.shutdown()
    }

    private func line(in contextID: UUID) -> KeepTalkingVoiceTranscriptLine {
        KeepTalkingVoiceTranscriptLine(
            sessionID: UUID(),
            contextID: contextID,
            author: mac,
            text: "hello",
            sender: .node(node: mac),
            sequence: 0
        )
    }

    private func transcriptContexts(_ store: KeepTalkingInMemoryStore) async throws -> Set<UUID> {
        Set(try await KeepTalkingVoiceTranscriptLine.query(on: store.database).all().map(\.contextID))
    }

    @Test("leaving and applying a leave take the conversation's transcript lines with it")
    func leaveTakesTranscriptLines() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let mine = UUID()
        let theirs = UUID()
        let kept = UUID()
        for contextID in [mine, theirs, kept] {
            try await KeepTalkingContextActuator.recordContextCreation(contextID: contextID, by: mac)(store.database)
            try await line(in: contextID).create(on: store.database)
        }

        try await KeepTalkingContextActuator.recordContextLeave(mine, by: mac)(store.database)
        try await KeepTalkingContextActuator.applyContextLeave(theirs)(store.database)
        #expect(try await transcriptContexts(store) == [kept])
        await store.shutdown()
    }

    @Test("transcript lines of conversations deleted earlier are swept, the rest stay")
    func orphanTranscriptLinesAreSwept() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let kept = UUID()
        try await KeepTalkingContextActuator.recordContextCreation(contextID: kept, by: mac)(store.database)
        try await line(in: kept).create(on: store.database)
        try await line(in: UUID()).create(on: store.database)

        try await DeleteOrphanTranscriptLinesMigration().prepare(on: store.database)
        #expect(try await transcriptContexts(store) == [kept])
        await store.shutdown()
    }

    @Test("retiring the interim table carries each old leave into a leave row, unless the conversation is held again")
    func retiringInterimCarriesLeaves() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let sql = try #require(store.database as? any SQLDatabase)
        try await store.database.schema("kt_left_contexts")
            .id()
            .field("context_id", .uuid, .required)
            .field("left_at", .datetime, .required)
            .create()
        let gone = UUID()
        let back = UUID()
        let leftAt = Date(timeIntervalSince1970: 1_780_000_000)
        for contextID in [gone, back] {
            try await sql.raw(
                "INSERT INTO kt_left_contexts (id, context_id, left_at) VALUES (\(bind: UUID()), \(bind: contextID), \(bind: leftAt))"
            ).run()
        }
        try await KeepTalkingContextActuator.createContext(contextID: back)(store.database)

        try await RetireDirectPeerInterimMigration().prepare(on: store.database)

        let rows = try await KeepTalkingDirectTransactionActuator.directTransactions()(store.database)
        #expect(rows.map(\.body) == [.contextMembership(contextID: gone, member: false)])
        #expect(rows.first?.versionCounter == KeepTalkingRegisterVersion.hybridCounter(at: leftAt))
        let unapplied =
            try await KeepTalkingDirectTransactionActuator
            .unappliedDirectTransactions()(store.database)
        #expect(unapplied.isEmpty)
        let table = try await sql.raw(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'kt_left_contexts'"
        ).first()
        #expect(table == nil)
        await store.shutdown()
    }
}
