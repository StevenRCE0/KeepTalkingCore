import Foundation
import Testing

@testable import KeepTalkingSDK

struct MappingTests {
    @Test("alias upsert keeps one live alias and clears cleanly")
    func aliasRoundTrip() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let node = KeepTalkingNode(id: UUID())
        try await node.save(on: localStore.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: UUID(),
                node: UUID()
            ),
            identity: KeepTalkingIdentity(node: UUID(), localStore: localStore),
            transport: .unavailable
        )
        let target = KeepTalkingMappingTarget.node(try #require(node.id))

        try await KeepTalkingNodesActuator.setAlias(
            "  Home Node  ",
            for: target
        )(client.localStore.database)
        #expect(
            try await KeepTalkingNodesActuator.alias(for: target)(client.localStore.database)
                == "Home Node"
        )

        try await KeepTalkingNodesActuator.setAlias("Alpha", for: target)(client.localStore.database)
        #expect(
            try await KeepTalkingNodesActuator.alias(for: target)(client.localStore.database)
                == "Alpha"
        )

        let allMappings = try await KeepTalkingNodesActuator.mappings(
            for: target,
            includeDeleted: true
        )(client.localStore.database)
        #expect(
            allMappings.filter {
                $0.kind == .alias && $0.deletedAt == nil
            }.count == 1
        )

        try await KeepTalkingNodesActuator.setAlias(nil, for: target)(client.localStore.database)
        #expect(try await KeepTalkingNodesActuator.alias(for: target)(client.localStore.database) == nil)
    }

    @Test("tag add and remove deduplicates on normalized value")
    func tagRoundTrip() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let context = KeepTalkingContext(id: UUID())
        try await context.save(on: localStore.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: UUID(),
                node: UUID()
            ),
            identity: KeepTalkingIdentity(node: UUID(), localStore: localStore),
            transport: .unavailable
        )
        let target = KeepTalkingMappingTarget.context(try #require(context.id))

        try await KeepTalkingNodesActuator.addTag(
            " Tenant ",
            namespace: "tenant",
            to: target
        )(client.localStore.database)
        try await KeepTalkingNodesActuator.addTag(
            "tenant",
            namespace: "tenant",
            to: target
        )(client.localStore.database)

        let tags = try await KeepTalkingNodesActuator.tags(
            for: target,
            namespace: "tenant"
        )(client.localStore.database)
        #expect(tags.count == 1)
        #expect(tags.first?.value == "Tenant")

        try await KeepTalkingNodesActuator.removeTag(
            "TENANT",
            namespace: "tenant",
            from: target
        )(client.localStore.database)
        #expect(
            try await KeepTalkingNodesActuator.tags(
                for: target,
                namespace: "tenant"
            )(client.localStore.database).isEmpty
        )
    }

    @Test("tag color is generated once and reused across targets")
    func tagColorReuse() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let context = KeepTalkingContext(id: UUID())
        let node = KeepTalkingNode(id: UUID())
        try await context.save(on: localStore.database)
        try await node.save(on: localStore.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: UUID(),
                node: UUID()
            ),
            identity: KeepTalkingIdentity(node: UUID(), localStore: localStore),
            transport: .unavailable
        )

        let contextTarget = KeepTalkingMappingTarget.context(
            try #require(context.id)
        )
        let nodeTarget = KeepTalkingMappingTarget.node(try #require(node.id))

        try await KeepTalkingNodesActuator.addTag(
            "shared",
            to: contextTarget
        )(client.localStore.database)
        try await KeepTalkingNodesActuator.addTag(
            "shared",
            to: nodeTarget
        )(client.localStore.database)

        let contextAppearance = try #require(
            try await KeepTalkingNodesActuator.tags(
                for: contextTarget
            )(client.localStore.database).first?.appearance
        )
        let nodeAppearance = try #require(
            try await KeepTalkingNodesActuator.tags(
                for: nodeTarget
            )(client.localStore.database).first?.appearance
        )

        #expect(contextAppearance == nodeAppearance)
        let color = try #require(contextAppearance.color(for: .apple))
        #expect(color.hasPrefix("#"))
        #expect(color.count == 7)
    }

    @Test("tag appearance repaints every row and survives removing the tag")
    func tagAppearanceRepaintsAndSurvives() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let context = KeepTalkingContext(id: UUID())
        try await context.save(on: localStore.database)
        let node = KeepTalkingNode(id: UUID())
        try await node.save(on: localStore.database)
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: UUID(), node: UUID()),
            identity: KeepTalkingIdentity(node: UUID(), localStore: localStore),
            transport: .unavailable
        )
        let contextTarget = KeepTalkingMappingTarget.context(try #require(context.id))
        let nodeTarget = KeepTalkingMappingTarget.node(try #require(node.id))
        let appearance = KeepTalkingMappingAppearance(
            color: [.init("#112233")],
            icon: [.init(.emoji(value: "🏷️"))]
        )

        try await KeepTalkingNodesActuator.addTag(
            "shared",
            to: contextTarget
        )(client.localStore.database)
        try await KeepTalkingNodesActuator.addTag(
            "shared",
            to: nodeTarget
        )(client.localStore.database)
        try await KeepTalkingNodesActuator.setTagAppearance(
            appearance,
            forTag: "SHARED"
        )(client.localStore.database)
        #expect(
            try await KeepTalkingNodesActuator.tags(
                for: contextTarget
            )(client.localStore.database).first?.appearance == appearance
        )
        #expect(
            try await KeepTalkingNodesActuator.tags(
                for: nodeTarget
            )(client.localStore.database).first?.appearance == appearance
        )

        try await KeepTalkingNodesActuator.removeTag(
            "shared",
            from: contextTarget
        )(client.localStore.database)
        try await KeepTalkingNodesActuator.removeTag(
            "shared",
            from: nodeTarget
        )(client.localStore.database)
        try await KeepTalkingNodesActuator.addTag(
            "shared",
            to: contextTarget
        )(client.localStore.database)
        #expect(
            try await KeepTalkingNodesActuator.tags(
                for: contextTarget
            )(client.localStore.database).first?.appearance == appearance
        )

        await localStore.shutdown()
    }

    @Test("actions use the existing mapping tag model")
    func actionTagRoundTrip() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let owner = KeepTalkingNode(id: UUID())
        try await owner.save(on: localStore.database)
        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(
                    name: "test",
                    indexDescription: "Test action",
                    action: .accessCalendar
                )
            ),
            node: owner
        )(localStore.database)

        let target = KeepTalkingMappingTarget.action(try action.requireID())
        try await KeepTalkingNodesActuator.addTag(
            "Utilities",
            to: target
        )(localStore.database)

        let tag = try #require(
            try await KeepTalkingNodesActuator.tags(
                for: target
            )(localStore.database).first
        )
        #expect(tag.target == target)
    }

    @Test("scoped alias partitions from global and revives per scope")
    func scopedAliasRoundTrip() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let node = KeepTalkingNode(id: UUID())
        let context = KeepTalkingContext(id: UUID())
        let otherContext = KeepTalkingContext(id: UUID())
        try await node.save(on: localStore.database)
        try await context.save(on: localStore.database)
        try await otherContext.save(on: localStore.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: UUID(),
                node: UUID()
            ),
            identity: KeepTalkingIdentity(node: UUID(), localStore: localStore),
            transport: .unavailable
        )
        let target = KeepTalkingMappingTarget.node(try #require(node.id))
        let scopeID = try #require(context.id)
        let otherScopeID = try #require(otherContext.id)

        try await KeepTalkingNodesActuator.setAlias("Global", for: target)(client.localStore.database)
        try await KeepTalkingNodesActuator.setAlias(
            " Reviewer ",
            for: target,
            scopeContextID: scopeID
        )(client.localStore.database)

        // Scoped write leaves the global alias untouched, and reads are
        // exact-scope at the controller level (fallback lives in the lookup).
        #expect(
            try await KeepTalkingNodesActuator.alias(for: target)(client.localStore.database)
                == "Global"
        )
        #expect(
            try await KeepTalkingNodesActuator.alias(
                for: target,
                scopeContextID: scopeID
            )(client.localStore.database) == "Reviewer"
        )
        #expect(
            try await KeepTalkingNodesActuator.alias(
                for: target,
                scopeContextID: otherScopeID
            )(client.localStore.database) == nil
        )

        // Upsert stays within its scope: one live row per (target, scope).
        try await KeepTalkingNodesActuator.setAlias(
            "Editor",
            for: target,
            scopeContextID: scopeID
        )(client.localStore.database)
        #expect(
            try await KeepTalkingNodesActuator.alias(
                for: target,
                scopeContextID: scopeID
            )(client.localStore.database) == "Editor"
        )
        let scopedRows = try await KeepTalkingNodesActuator.mappings(
            for: target,
            scopeContextID: scopeID,
            includeDeleted: true
        )(client.localStore.database)
        #expect(
            scopedRows.filter { $0.kind == .alias && $0.deletedAt == nil }.count == 1
        )

        // Clearing the scoped alias soft-deletes only that scope's row.
        try await KeepTalkingNodesActuator.setAlias(
            nil,
            for: target,
            scopeContextID: scopeID
        )(client.localStore.database)
        #expect(
            try await KeepTalkingNodesActuator.alias(
                for: target,
                scopeContextID: scopeID
            )(client.localStore.database) == nil
        )
        #expect(
            try await KeepTalkingNodesActuator.alias(for: target)(client.localStore.database)
                == "Global"
        )

        // Re-set revives the soft-deleted scoped row instead of adding a second.
        try await KeepTalkingNodesActuator.setAlias(
            "Reviewer",
            for: target,
            scopeContextID: scopeID
        )(client.localStore.database)
        let revived = try await KeepTalkingNodesActuator.mappings(
            for: target,
            scopeContextID: scopeID,
            includeDeleted: true
        )(client.localStore.database)
        #expect(revived.filter { $0.kind == .alias }.count == 1)
    }

    @Test("deleting a context cascades its scoped aliases and spares global ones")
    func scopedAliasCascade() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let node = KeepTalkingNode(id: UUID())
        let context = KeepTalkingContext(id: UUID())
        try await node.save(on: localStore.database)
        try await context.save(on: localStore.database)

        let target = KeepTalkingMappingTarget.node(try #require(node.id))
        let scopeID = try #require(context.id)

        try await KeepTalkingNodesActuator.setAlias(
            "Global",
            for: target
        )(localStore.database)
        try await KeepTalkingNodesActuator.setAlias(
            "Reviewer",
            for: target,
            scopeContextID: scopeID
        )(localStore.database)

        try await context.delete(on: localStore.database)

        let survivors = try await KeepTalkingMapping.query(on: localStore.database).all()
        #expect(survivors.count == 1)
        #expect(survivors.first?.value == "Global")
        #expect(
            try await KeepTalkingNodesActuator.alias(
                for: target,
                scopeContextID: scopeID
            )(localStore.database) == nil
        )
    }
}

@Test("static mapping helpers behave like instance wrappers")
func staticMappingHelpersWork() async throws {
    let localStore = try await KeepTalkingInMemoryStore.make()
    let node = KeepTalkingNode(id: UUID())
    try await node.save(on: localStore.database)

    let target = KeepTalkingMappingTarget.node(try #require(node.id))

    try await KeepTalkingNodesActuator.setAlias(
        "  Home Node  ",
        for: target
    )(localStore.database)

    #expect(
        try await KeepTalkingNodesActuator.alias(
            for: target
        )(localStore.database) == "Home Node"
    )

    try await KeepTalkingNodesActuator.addTag(
        " Tenant ",
        namespace: "tenant",
        to: target
    )(localStore.database)

    let tags = try await KeepTalkingNodesActuator.tags(
        for: target,
        namespace: "tenant"
    )(localStore.database)
    #expect(tags.count == 1)
    #expect(tags.first?.value == "Tenant")
}
