import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

struct ContextTrustRetirementTests {
    private enum OldRelationship: Codable, Sendable {
        case pending
        case owner
        case trusted([KeepTalkingContext])
        case trustedInAllContext

        func allows(_ context: KeepTalkingContext) -> Bool {
            switch self {
                case .pending: false
                case .owner, .trustedInAllContext: true
                case .trusted(let contexts): contexts.contains(context)
            }
        }
    }

    private final class OldRelation: Model, @unchecked Sendable {
        static let schema = KeepTalkingNodeRelation.schema

        @ID(key: .id) var id: UUID?
        @Field(key: "from") var fromID: UUID
        @Field(key: "to") var toID: UUID
        @Field(key: "relationship") var relationship: OldRelationship

        init() {}

        init(from fromID: UUID, to toID: UUID, _ relationship: OldRelationship) {
            id = UUID()
            self.fromID = fromID
            self.toID = toID
            self.relationship = relationship
        }
    }

    private struct Fixture {
        let store: KeepTalkingInMemoryStore
        let host = KeepTalkingNode(id: UUID())
        let contexts = (0..<3).map { _ in KeepTalkingContext(id: UUID()) }

        init() async throws {
            store = try await KeepTalkingInMemoryStore.make()
            try await host.save(on: store.database)
            for context in contexts { try await context.save(on: store.database) }
        }

        func action(_ name: String) async throws -> KeepTalkingAction {
            try await KeepTalkingActionsActuator.registerAction(
                payload: .primitive(.init(name: name, indexDescription: name, action: .openWithURL)),
                node: host
            )(store.database)
        }

        func access(_ node: KeepTalkingNode, _ action: KeepTalkingAction) async throws -> [Bool] {
            var access: [Bool] = []
            for context in contexts {
                access.append(
                    try await KeepTalkingActionsActuator.allowedActionScope(
                        node: node,
                        action: action,
                        context: context
                    )(store.database) != nil
                )
            }
            return access
        }
    }

    @Test("retiring context trust leaves every action and tag grant usable in exactly the same contexts")
    func migrationPreservesAccess() async throws {
        let fixture = try await Fixture()
        let database = fixture.store.database
        let contexts = fixture.contexts
        let relationships: [OldRelationship] = [
            .pending, .owner, .trustedInAllContext, .trusted([]), .trusted([contexts[0]]),
            .trusted([contexts[0], contexts[1]]),
        ]
        let approvals: [KeepTalkingNodeRelationApprovingContext] = [
            .all, .contexts([contexts[0]]), .contexts([contexts[1], contexts[2]]), .contexts([contexts[2]]),
        ]
        let hostID = try fixture.host.requireID()
        var direct: [(KeepTalkingAction, KeepTalkingNodeRelationApprovingContext)] = []
        var tagged: [(KeepTalkingAction, KeepTalkingMapping, KeepTalkingNodeRelationApprovingContext)] = []
        for (index, approving) in approvals.enumerated() {
            direct.append((try await fixture.action("direct-\(index)"), approving))
            let action = try await fixture.action("tagged-\(index)")
            let tag = KeepTalkingMapping(target: .action(try action.requireID()), kind: .tag, value: "tag-\(index)")
            try await tag.save(on: database)
            tagged.append((action, tag, approving))
        }

        var expected: [(KeepTalkingNode, KeepTalkingAction, [Bool], KeepTalkingRelationship)] = []
        for relationship in relationships {
            let guest = KeepTalkingNode(id: UUID())
            try await guest.save(on: database)
            let relation = OldRelation(from: hostID, to: try guest.requireID(), relationship)
            try await relation.save(on: database)
            try await KeepTalkingPeerIntent(
                contextID: try contexts[2].requireID(),
                nodeID: try guest.requireID()
            ).create(on: database)
            let kind: KeepTalkingRelationship =
                switch relationship {
                    case .pending: .seen
                    case .owner: .owner
                    case .trusted, .trustedInAllContext: .trusted
                }
            for (action, approving) in direct {
                let grant = KeepTalkingNodeRelationActionRelation()
                grant.id = UUID()
                grant.$relation.id = try relation.requireID()
                grant.$action.id = try action.requireID()
                grant.approvingContext = approving
                try await grant.save(on: database)
                let access = contexts.map { relationship.allows($0) && approving.applicable(in: $0) }
                expected.append((guest, action, access, kind))
            }
            for (action, tag, approving) in tagged {
                let grant = KeepTalkingNodeRelationAliasRelation()
                grant.id = UUID()
                grant.$relation.id = try relation.requireID()
                grant.$alias.id = try tag.requireID()
                grant.approvingContext = approving
                try await grant.save(on: database)
                let access = contexts.map { relationship.allows($0) && approving.applicable(in: $0) }
                expected.append((guest, action, access, kind))
            }
        }

        try await RetireContextTrustMigration().prepare(on: database)

        for (guest, action, access, kind) in expected {
            let stored = try await KeepTalkingNodeRelation.strongest(
                from: hostID,
                to: try guest.requireID(),
                on: database
            )
            #expect(stored?.relationship == kind)
            #expect(try await fixture.access(guest, action) == access)
        }
        #expect(expected.contains { $0.2.contains(true) } && expected.contains { $0.2.contains(false) })
        let waiting = Set(try await KeepTalkingPeerIntent.query(on: database).all().map(\.nodeID))
        #expect(waiting == Set(expected.filter { $0.3 == .seen }.compactMap(\.0.id)))
        await fixture.store.shutdown()
    }

    @Test("a grant staged for a seen node starts working in its context once the node is trusted")
    func stagedGrantWaitsForTrust() async throws {
        let fixture = try await Fixture()
        let guest = KeepTalkingNode(id: UUID())
        try await guest.save(on: fixture.store.database)
        let action = try await fixture.action("staged")
        try await KeepTalkingActionsActuator.stageActionPermission(
            contextID: try fixture.contexts[1].requireID(),
            actionID: try action.requireID(),
            toNodeID: try guest.requireID(),
            node: fixture.host
        )(fixture.store.database)
        #expect(try await fixture.access(guest, action) == [false, false, false])

        let relation = try #require(
            await KeepTalkingNodeRelation.strongest(
                from: try fixture.host.requireID(),
                to: try guest.requireID(),
                on: fixture.store.database
            )
        )
        #expect(relation.relationship == .seen)
        relation.relationship = .trusted
        try await relation.save(on: fixture.store.database)
        #expect(try await fixture.access(guest, action) == [false, true, false])
        await fixture.store.shutdown()
    }

    @Test("removing a node from one context keeps its grants in the others")
    func excludingOneContext() async throws {
        let fixture = try await Fixture()
        let database = fixture.store.database
        let guest = KeepTalkingNode(id: UUID())
        try await guest.save(on: database)
        try await KeepTalkingNodeRelation(from: fixture.host, to: guest, relationship: .trusted).save(on: database)
        let everywhere = try await fixture.action("everywhere")
        let listed = try await fixture.action("listed")
        let only = try await fixture.action("only")
        let guestID = try guest.requireID()
        for (action, scopes) in [
            (everywhere, [KeepTalkingActionPermissionScope.all]),
            (listed, [.context(fixture.contexts[0]), .context(fixture.contexts[1])]),
            (only, [.context(fixture.contexts[0])]),
        ] {
            for scope in scopes {
                try await KeepTalkingActionsActuator.grantActionPermission(
                    actionID: try action.requireID(),
                    toNodeID: guestID,
                    scope: scope,
                    node: fixture.host
                )(database)
            }
        }

        let changed = try await KeepTalkingActionsActuator.excludeContext(
            try fixture.contexts[0].requireID(),
            fromGrantsTo: guestID,
            hostNodeID: try fixture.host.requireID()
        )(database)

        #expect(changed == 3)
        #expect(try await fixture.access(guest, everywhere) == [false, true, true])
        #expect(try await fixture.access(guest, listed) == [false, true, false])
        #expect(try await fixture.access(guest, only) == [false, false, false])
        await fixture.store.shutdown()
    }

    @Test("a peer learns whether a grant covers every context or only the one the status came from")
    func statusCarriesReach() async throws {
        let host = try await Fixture()
        let guest = KeepTalkingNode(id: UUID())
        let guestID = try guest.requireID()
        try await guest.save(on: host.store.database)
        try await KeepTalkingNodeRelation(from: host.host, to: guest, relationship: .trusted)
            .save(on: host.store.database)
        let everywhere = try await host.action("everywhere")
        let listed = try await host.action("listed")
        for (action, scope) in [
            (everywhere, KeepTalkingActionPermissionScope.all), (listed, .context(host.contexts[0])),
        ] {
            try await KeepTalkingActionsActuator.grantActionPermission(
                actionID: try action.requireID(),
                toNodeID: guestID,
                scope: scope,
                node: host.host
            )(host.store.database)
        }
        let contextID = try host.contexts[0].requireID()
        let hostClient = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: try host.host.requireID()),
            identity: KeepTalkingIdentity(node: try host.host.requireID(), localStore: host.store),
            transport: .unavailable
        )
        let received = try await KeepTalkingInMemoryStore.make()
        try await KeepTalkingNode(id: guestID).save(on: received.database)
        try await KeepTalkingContext(id: contextID).save(on: received.database)
        let guestClient = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: guestID),
            identity: KeepTalkingIdentity(node: guestID, localStore: received),
            transport: .unavailable
        )

        func deliver() async throws {
            let status = try await withKeepTalkingClient(hostClient) { kt in
                try await KeepTalkingNodesActuator.currentNodeStatus(
                    context: host.contexts[0],
                    recipientNodeID: guestID
                )(kt)
            }
            try await withKeepTalkingClient(guestClient) { kt in
                try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(status)(kt)
            }
        }
        func reaches(_ action: KeepTalkingAction) async throws -> [Bool] {
            let grants = try await KeepTalkingNodeRelationActionRelation.query(on: received.database)
                .filter(\.$action.$id == (try action.requireID()))
                .all()
            return grants.map { $0.applicable(in: nil) }
        }

        try await deliver()
        #expect(try await reaches(everywhere) == [true])
        #expect(try await reaches(listed) == [false])

        try await KeepTalkingActionsActuator.excludeContext(
            try host.contexts[2].requireID(),
            fromGrantsTo: guestID,
            hostNodeID: try host.host.requireID()
        )(host.store.database)
        try await deliver()
        #expect(try await reaches(everywhere) == [false])
        await host.store.shutdown()
        await received.shutdown()
    }
}
