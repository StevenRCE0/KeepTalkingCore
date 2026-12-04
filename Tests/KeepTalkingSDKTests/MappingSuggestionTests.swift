import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct MappingSuggestionTests {
    typealias Appearance = KeepTalkingMappingAppearance

    // MARK: - Receiving

    @Test("a shared alias becomes a pending suggestion, kept apart from the user's alias")
    func storesPendingSuggestion() async throws {
        try await withStore { database, _ in
            let peer = try await makeNode(on: database)
            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(name: "Alice", revision: 10), from: peer)(database)

            let resolution = try await lookup(on: database).resolve(.node(peer))
            #expect(resolution.alias == nil)
            #expect(resolution.suggestion?.name == "Alice")
            #expect(resolution.primary() == peer.friendlyName)

            let pending = try await KeepTalkingNodesActuator.pendingAliasSuggestions(scopeContextID: nil)(database)
            #expect(pending.map(\.target) == [.node(peer)])
        }
    }

    @Test("older revisions and unchanged content are ignored; an empty alias clears")
    func revisionsAndClearing() async throws {
        try await withStore { database, _ in
            let peer = try await makeNode(on: database)
            #expect(
                try await KeepTalkingNodesActuator.applySharedAlias(
                    shared(name: "Alice", revision: 10), from: peer)(database))
            #expect(
                !(try await KeepTalkingNodesActuator.applySharedAlias(
                    shared(name: "Old", revision: 5), from: peer)(database)))

            try await KeepTalkingNodesActuator.ignoreAliasSuggestion(for: .node(peer), scopeContextID: nil)(database)
            // A re-send with a newer revision but the same content stays reviewed.
            #expect(
                !(try await KeepTalkingNodesActuator.applySharedAlias(
                    shared(name: "Alice", revision: 20), from: peer)(database)))
            #expect(try await KeepTalkingNodesActuator.pendingAliasSuggestions(scopeContextID: nil)(database).isEmpty)

            #expect(
                try await KeepTalkingNodesActuator.applySharedAlias(shared(name: nil, revision: 30), from: peer)(
                    database))
            #expect(try await aliasRows(for: peer, on: database).isEmpty)
        }
    }

    @Test("a scoped suggestion overlays the global one in its context only")
    func scopedOverGlobal() async throws {
        try await withStore { database, _ in
            let peer = try await makeNode(on: database)
            let context = try await makeContext(on: database)
            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(name: "Alice", appearance: Appearance(color: [.init("#111111")]), revision: 1),
                from: peer)(database)
            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(context: context, name: "Ally", revision: 1), from: peer)(database)

            let lookup = try await lookup(on: database)
            let inContext = lookup.suggestion(for: .node(peer), in: context)
            #expect(inContext?.name == "Ally")
            #expect(inContext?.appearance?.color(for: .apple) == "#111111")
            #expect(lookup.suggestion(for: .node(peer))?.name == "Alice")
            #expect(lookup.scoped(to: context).resolve(.node(peer)).suggestion?.name == "Ally")
        }
    }

    @Test("a suggestion that matches the user's own alias arrives reviewed")
    func matchingOwnAliasArrivesReviewed() async throws {
        try await withStore { database, _ in
            let peer = try await makeNode(on: database)
            try await KeepTalkingNodesActuator.setAlias("Alice", for: .node(peer))(database)
            try await KeepTalkingNodesActuator.applySharedAlias(shared(name: "alice", revision: 1), from: peer)(
                database)
            #expect(try await KeepTalkingNodesActuator.pendingAliasSuggestions(scopeContextID: nil)(database).isEmpty)
        }
    }

    // MARK: - Reviewing

    @Test("accepting adopts the suggestion in its own scope; a later change is pending again")
    func acceptAdopts() async throws {
        try await withStore { database, _ in
            let peer = try await makeNode(on: database)
            let context = try await makeContext(on: database)
            let appearance = Appearance(icon: [.init(.emoji(value: "🦊"))])
            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(context: context, name: "Alice", appearance: appearance, revision: 1),
                from: peer)(database)

            // Shared in a context, adopted in that context only.
            try await KeepTalkingNodesActuator.acceptAliasSuggestion(for: .node(peer), scopeContextID: context)(
                database)
            #expect(
                try await KeepTalkingNodesActuator.alias(for: .node(peer), scopeContextID: context)(database) == "Alice"
            )
            #expect(
                try await KeepTalkingNodesActuator.appearance(for: .node(peer), scopeContextID: context)(database)
                    == appearance)
            #expect(try await KeepTalkingNodesActuator.alias(for: .node(peer))(database) == nil)
            #expect(
                try await KeepTalkingNodesActuator.pendingAliasSuggestions(scopeContextID: context)(database).isEmpty)

            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(context: context, name: "Alicia", revision: 2), from: peer)(database)
            #expect(
                try await KeepTalkingNodesActuator.pendingAliasSuggestions(scopeContextID: context)(database).count == 1
            )
        }
    }

    @Test("accepting a global suggestion keeps it on the same row, reviewed")
    func acceptGlobalOnSameRow() async throws {
        try await withStore { database, _ in
            let peer = try await makeNode(on: database)
            try await KeepTalkingNodesActuator.applySharedAlias(shared(name: "Alice", revision: 1), from: peer)(
                database)
            try await KeepTalkingNodesActuator.acceptAliasSuggestion(for: .node(peer), scopeContextID: nil)(database)

            let rows = try await aliasRows(for: peer, on: database)
            #expect(rows.count == 1)
            #expect(rows.first?.value == "Alice")
            #expect(rows.first?.suggestion?.isPending == false)
        }
    }

    @Test("accept all and ignore all cover every pending suggestion in the scope")
    func acceptAllAndIgnoreAll() async throws {
        try await withStore { database, _ in
            let context = try await makeContext(on: database)
            let alice = try await makeNode(on: database)
            let bob = try await makeNode(on: database)
            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(context: context, name: "Alice", revision: 1), from: alice)(database)
            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(context: context, name: "Bob", revision: 1), from: bob)(database)

            try await KeepTalkingNodesActuator.ignoreAllAliasSuggestions(scopeContextID: context)(database)
            #expect(
                try await KeepTalkingNodesActuator.pendingAliasSuggestions(scopeContextID: context)(database).isEmpty)
            // Ignoring doesn't hide what they call themselves.
            #expect(try await lookup(on: database).suggestion(for: .node(alice), in: context)?.name == "Alice")

            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(context: context, name: "Alicia", revision: 2), from: alice)(database)
            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(context: context, name: "Bobby", revision: 2), from: bob)(database)
            try await KeepTalkingNodesActuator.acceptAllAliasSuggestions(scopeContextID: context)(database)
            #expect(
                try await KeepTalkingNodesActuator.alias(for: .node(alice), scopeContextID: context)(database)
                    == "Alicia")
            #expect(
                try await KeepTalkingNodesActuator.alias(for: .node(bob), scopeContextID: context)(database) == "Bobby")
        }
    }

    @Test("the user's own devices are named as they name themselves")
    func ownDevicesAdoptedOnArrival() async throws {
        try await withStore { database, _ in
            let me = KeepTalkingNode(id: UUID())
            try await me.save(on: database)
            let phone = KeepTalkingNode(id: UUID())
            try await phone.save(on: database)
            try await KeepTalkingNodeRelation(from: me, to: phone, relationship: .owner).save(on: database)
            let phoneID = try #require(phone.id)

            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(name: "Steven's iPhone", revision: 1), from: phoneID)(database)
            #expect(try await KeepTalkingNodesActuator.alias(for: .node(phoneID))(database) == "Steven's iPhone")
            #expect(try await KeepTalkingNodesActuator.pendingAliasSuggestions(scopeContextID: nil)(database).isEmpty)
        }
    }

    @Test("revoking trust drops the global suggestion and keeps the scoped one")
    func dropGlobalOnUntrust() async throws {
        try await withStore { database, _ in
            let peer = try await makeNode(on: database)
            let context = try await makeContext(on: database)
            try await KeepTalkingNodesActuator.applySharedAlias(shared(name: "Ada", revision: 1), from: peer)(database)
            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(context: context, name: "Nick", revision: 1), from: peer)(database)

            try await KeepTalkingNodesActuator.dropGlobalAliasSuggestion(from: peer)(database)
            let lookup = try await lookup(on: database)
            #expect(lookup.suggestion(for: .node(peer)) == nil)
            #expect(lookup.suggestion(for: .node(peer), in: context)?.name == "Nick")
        }
    }

    // MARK: - Row lifetime

    @Test("removing the user's name keeps a row that still holds a suggestion")
    func nameRemovalKeepsSuggestion() async throws {
        try await withStore { database, _ in
            let peer = try await makeNode(on: database)
            try await KeepTalkingNodesActuator.setAlias("Mum", for: .node(peer))(database)
            try await KeepTalkingNodesActuator.applySharedAlias(shared(name: "Jane", revision: 1), from: peer)(database)
            try await KeepTalkingNodesActuator.setAlias(nil, for: .node(peer))(database)

            let rows = try await aliasRows(for: peer, on: database)
            #expect(rows.count == 1)
            #expect(rows.first?.value == "")
            #expect(rows.first?.suggestion?.alias.name == "Jane")
        }
    }

    // MARK: - Sharing the local alias

    @Test("sharing decisions are recorded per context and alias layer")
    func sharingDecisions() async throws {
        try await withStore { database, _ in
            let me = try await makeNode(on: database)
            let context = try await makeContext(on: database)

            // No alias yet: nothing to share, nothing to decide.
            var sharing = try await KeepTalkingNodesActuator.aliasSharing(in: context, localNodeID: me)(database)
            #expect(!sharing.hasGlobal && !sharing.hasScoped && !sharing.isDecided)
            await #expect(throws: KeepTalkingMappingError.self) {
                try await KeepTalkingNodesActuator.setAliasShared(true, .global, in: context, localNodeID: me)(database)
            }

            // An alias, undecided: shared by default.
            try await KeepTalkingNodesActuator.setAlias("Ada", for: .node(me))(database)
            sharing = try await KeepTalkingNodesActuator.aliasSharing(in: context, localNodeID: me)(database)
            #expect(sharing.hasGlobal && sharing.sharesGlobal && !sharing.isDecided)

            // Scoped only: a nickname here, the global name turned off here.
            try await KeepTalkingNodesActuator.setAlias("Nick", for: .node(me), scopeContextID: context)(database)
            try await KeepTalkingNodesActuator.setAliasShared(true, .scoped, in: context, localNodeID: me)(database)
            try await KeepTalkingNodesActuator.setAliasShared(false, .global, in: context, localNodeID: me)(database)
            sharing = try await KeepTalkingNodesActuator.aliasSharing(in: context, localNodeID: me)(database)
            #expect(sharing.isDecided)
            #expect(sharing.sharesScoped && !sharing.sharesGlobal)
            #expect(sharing.global == false && sharing.scoped == true)

            // Changing a decision updates the one row.
            try await KeepTalkingNodesActuator.setAliasShared(true, .global, in: context, localNodeID: me)(database)
            #expect(try await KeepTalkingContextWiseAliasRelation.query(on: database).count() == 2)
            #expect(
                try await KeepTalkingNodesActuator.aliasSharing(in: context, localNodeID: me)(database).sharesGlobal)
        }
    }

    @Test("deleting a context takes its sharing decisions with it")
    func sharingDecisionsCascade() async throws {
        try await withStore { database, _ in
            let me = try await makeNode(on: database)
            let context = try await makeContext(on: database)
            try await KeepTalkingNodesActuator.setAlias("Ada", for: .node(me))(database)
            try await KeepTalkingNodesActuator.setAliasShared(false, .global, in: context, localNodeID: me)(database)

            try await KeepTalkingContext.find(context, on: database)?.delete(on: database)
            #expect(try await KeepTalkingContextWiseAliasRelation.query(on: database).count() == 0)
            // The alias itself stays.
            #expect(try await KeepTalkingNodesActuator.alias(for: .node(me))(database) == "Ada")
        }
    }

    // MARK: - Blobs

    @Test("a suggested avatar survives a sweep, and a replaced one is pruned")
    func suggestedAvatarBlobs() async throws {
        try await withStore { database, blobStore in
            let peer = try await makeNode(on: database)
            let first = try await KeepTalkingTransferActuator.storeBlob(
                Data("first".utf8), mimeType: "image/png", blobStore: blobStore)(database)
            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(appearance: Appearance(avatar: .init(blobID: first)), revision: 1),
                from: peer, blobStore: blobStore)(database)
            #expect(try await KeepTalkingTransferActuator.pruneAllStrayBlobs(blobStore: blobStore)(database).isEmpty)

            let second = try await KeepTalkingTransferActuator.storeBlob(
                Data("second".utf8), mimeType: "image/png", blobStore: blobStore)(database)
            try await KeepTalkingNodesActuator.applySharedAlias(
                shared(appearance: Appearance(avatar: .init(blobID: second)), revision: 2),
                from: peer, blobStore: blobStore)(database)
            #expect(try await blobRecordIDs(on: database) == [second])
        }
    }

    // MARK: - Helpers

    private func shared(
        context: UUID? = nil,
        name: String? = nil,
        appearance: Appearance? = nil,
        revision: UInt64
    ) -> KeepTalkingSharedAlias {
        KeepTalkingSharedAlias(contextID: context, name: name, appearance: appearance, revision: revision)
    }

    /// Keeps the store alive for the whole body and shuts it down after — a
    /// store released with its connection open trips SQLite's deinit check.
    private func withStore(
        _ body: (any Database, KeepTalkingBlobStore) async throws -> Void
    ) async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let baseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("MappingSuggestionTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }
        do {
            try await body(localStore.database, KeepTalkingBlobStore(baseURL: baseURL))
        } catch {
            await localStore.shutdown()
            throw error
        }
        await localStore.shutdown()
    }

    private func makeNode(on database: any Database) async throws -> UUID {
        let node = KeepTalkingNode(id: UUID())
        try await node.save(on: database)
        return try #require(node.id)
    }

    private func makeContext(on database: any Database) async throws -> UUID {
        let context = KeepTalkingContext(id: UUID())
        try await context.save(on: database)
        return try #require(context.id)
    }

    private func lookup(on database: any Database) async throws -> KeepTalkingAliasLookup {
        KeepTalkingNodesActuator.aliasLookup(mappings: try await KeepTalkingMapping.query(on: database).all())
    }

    private func aliasRows(for node: UUID, on database: any Database) async throws -> [KeepTalkingMapping] {
        try await KeepTalkingMapping.query(on: database)
            .filter(\.$node.$id == node)
            .filter(\.$kind, .equal, .alias)
            .filter(\.$deletedAt == nil)
            .all()
    }

    private func blobRecordIDs(on database: any Database) async throws -> Set<String> {
        Set(try await KeepTalkingBlobRecord.query(on: database).all(\.$id).compactMap { $0 })
    }
}
