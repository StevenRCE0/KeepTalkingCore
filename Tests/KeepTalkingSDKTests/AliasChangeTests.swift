import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct AliasChangeTests {
    private let mac = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    private let phone = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
    private let fox = KeepTalkingMappingAppearance(icon: [.init(.emoji(value: "🦊"))])

    private static func person(in store: KeepTalkingInMemoryStore) async throws -> UUID {
        let id = UUID()
        try await KeepTalkingNode.findOrCreate(id, on: store.database)
        return id
    }

    private static func thread(in store: KeepTalkingInMemoryStore) async throws -> UUID {
        let context = KeepTalkingContext(id: UUID())
        try await context.create(on: store.database)
        let thread = KeepTalkingThread(context: context, startMessage: nil, endMessage: nil, state: .contextMain)
        try await thread.create(on: store.database)
        return try thread.requireID()
    }

    private static func change(
        _ field: KeepTalkingAliasChange.Field, for target: KeepTalkingMappingTarget, by node: UUID,
        in store: KeepTalkingInMemoryStore
    ) async throws -> KeepTalkingDirectTransactionDTO? {
        try await KeepTalkingNodesActuator.changeAlias(KeepTalkingAliasChange(field, for: target), by: node)(
            store.database)
    }

    @Test("saving what is already there tells the other devices nothing, so it can't undo their edits")
    func unchangedIsNotShared() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let carol = try await Self.person(in: store)
        #expect(try await Self.change(.name(" Carol "), for: .node(carol), by: mac, in: store) != nil)
        #expect(try await Self.change(.name("Carol"), for: .node(carol), by: mac, in: store) == nil)
        #expect(try await Self.change(.appearance(nil), for: .node(carol), by: mac, in: store) == nil)
        #expect(try await Self.change(.name(""), for: .node(carol), by: mac, in: store) != nil)
        #expect(try await KeepTalkingNodesActuator.alias(for: .node(carol))(store.database) == nil)
    }

    @Test("a thread's name stays here, and an action's goes with its host's state instead")
    func threadsAndActionsStayLocal() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let thread = try await Self.thread(in: store)
        #expect(KeepTalkingAliasChange(.name("Search"), for: .action(UUID())).transaction == nil)
        #expect(try await Self.change(.name("Hotels"), for: .thread(thread), by: mac, in: store) == nil)
        #expect(try await KeepTalkingNodesActuator.alias(for: .thread(thread))(store.database) == "Hotels")
        #expect(try await KeepTalkingDirectTransactionActuator.directTransactions()(store.database).isEmpty)
    }

    @Test("existing aliases are seeded once, without tags or threads, and any edit beats a seed")
    func seedsExisting() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let carol = try await Self.person(in: store)
        try await KeepTalkingNodesActuator.setAlias("Carol", for: .node(carol))(store.database)
        try await KeepTalkingNodesActuator.setAppearance(fox, for: .node(carol))(store.database)
        try await KeepTalkingNodesActuator.setAlias("Hotels", for: .thread(try await Self.thread(in: store)))(
            store.database)
        try await KeepTalkingNodesActuator.addTag("family", to: .node(carol))(store.database)

        #expect(try await KeepTalkingNodesActuator.seedAliases(by: phone)(store.database) == 2)
        #expect(try await KeepTalkingNodesActuator.seedAliases(by: phone)(store.database) == 0)
        let seeds = try await KeepTalkingDirectTransactionActuator.directTransactions()(store.database)
        #expect(seeds.map(\.versionCounter) == [0, 0])

        let other = try await KeepTalkingInMemoryStore.make()
        try await KeepTalkingNode.findOrCreate(carol, on: other.database)
        _ = try await Self.change(.name("Caz"), for: .node(carol), by: mac, in: other)
        let adopted = try await KeepTalkingDirectTransactionActuator.mergeDirectTransactions(seeds)(other.database)
        #expect(adopted.map(\.body) == [.alias(KeepTalkingAliasChange(.appearance(fox), for: .node(carol)))])
    }

    @Test("accepting a suggestion here settles the same suggestion on the other device")
    func acceptingSettlesElsewhere() async throws {
        let here = try await KeepTalkingInMemoryStore.make()
        let there = try await KeepTalkingInMemoryStore.make()
        let carol = UUID()
        let suggested = KeepTalkingSharedAlias(contextID: nil, name: "Carol", appearance: fox, revision: 1)
        for store in [here, there] {
            try await KeepTalkingNode.findOrCreate(carol, on: store.database)
            try await KeepTalkingNodesActuator.applySharedAlias(suggested, from: carol)(store.database)
        }

        let shared = try await KeepTalkingNodesActuator.acceptAliasSuggestion(
            for: .node(carol), scopeContextID: nil, by: mac)(here.database)
        #expect(shared.count == 2)
        for transaction in try await KeepTalkingDirectTransactionActuator.mergeDirectTransactions(shared)(
            there.database)
        {
            #expect(
                try await KeepTalkingDirectTransactionActuator.applyDirectTransaction(transaction, to: phone)(
                    there.database))
        }

        #expect(try await KeepTalkingNodesActuator.alias(for: .node(carol))(there.database) == "Carol")
        #expect(try await KeepTalkingNodesActuator.pendingAliasSuggestions(scopeContextID: nil)(there.database).isEmpty)
    }
}
