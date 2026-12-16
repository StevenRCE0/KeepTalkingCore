import AIProxy
import Foundation
import MCP
import Testing

@testable import KeepTalkingSDK

struct RemoteActionCallTests {
    @Test("scoped continuation authorization finds a grant on any applicable relation")
    func scopedContinuationAuthorizationUsesAllApplicableRelations() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let owner = KeepTalkingNode(id: UUID())
        let caller = KeepTalkingNode(id: UUID())
        let context = KeepTalkingContext(id: UUID())

        try await owner.save(on: store.database)
        try await caller.save(on: store.database)
        try await context.save(on: store.database)

        let first = try KeepTalkingNodeRelation(
            from: owner,
            to: caller,
            relationship: .trusted
        )
        let second = try KeepTalkingNodeRelation(
            from: owner,
            to: caller,
            relationship: .trusted
        )
        try await first.save(on: store.database)
        try await second.save(on: store.database)

        let ownerID = try #require(owner.id)
        let callerID = try #require(caller.id)
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: try #require(context.id),
                node: ownerID
            ),
            identity: KeepTalkingIdentity(node: ownerID, localStore: store),
            transport: .unavailable
        )
        let preferredRelation = try await KeepTalkingActionsActuator.preferredTrustedRelation(
            from: ownerID,
            to: callerID
        )(store.database)
        let preferred = try #require(preferredRelation)
        let granted = try #require(
            [first, second].first { $0.id != preferred.id }
        )

        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(
                    name: "calendar",
                    indexDescription: "Read a calendar",
                    action: .accessCalendar
                )
            ),
            node: owner
        )(store.database)
        let approval = try KeepTalkingNodeRelationActionRelation(
            relation: granted,
            action: action,
            approvingContext: .contexts([context]),
            permission: .verbs([.named("read")])
        )
        try await approval.save(on: store.database)

        try await withKeepTalkingClient(client) { kt in
            let permission = try await KeepTalkingActionsActuator.allowedActionScope(
                node: caller,
                action: action,
                context: context
            )(kt.database)
            let isGranted = try await KeepTalkingActionsActuator.isActionGrantedToNode(
                node: caller,
                action: action,
                context: context,
                selfNode: owner
            )(store.database)

            #expect(permission == .verbs([.named("read")]))
            #expect(isGranted)
        }
    }

    @Test("incoming node status stores grants on an existing trusted local-to-remote relation")
    func incomingNodeStatusStoresGrantOnExistingTrustedLocalToRemoteRelation()
        async throws
    {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let localNodeID = UUID(uuidString: "AAAAAAA1-0000-0000-0000-000000000001")!
        let remoteNodeID = UUID(uuidString: "BBBBBBB2-0000-0000-0000-000000000002")!
        let contextID = UUID(uuidString: "CCCCCCC3-0000-0000-0000-000000000003")!
        let actionID = UUID(uuidString: "DDDDDDD4-0000-0000-0000-000000000004")!

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: contextID,
                node: localNodeID
            ),
            identity: KeepTalkingIdentity(node: localNodeID, localStore: localStore),
            transport: .unavailable
        )

        let localNode = KeepTalkingNode(id: localNodeID)
        let remoteNode = KeepTalkingNode(id: remoteNodeID)
        try await localNode.save(on: localStore.database)
        try await remoteNode.save(on: localStore.database)

        let context = KeepTalkingContext(id: contextID)
        try await context.save(on: localStore.database)
        let relation = try KeepTalkingNodeRelation(
            from: localNode,
            to: remoteNode,
            relationship: .trusted
        )
        try await relation.save(on: localStore.database)

        let reverseRelation = try KeepTalkingNodeRelation(
            from: remoteNode,
            to: localNode,
            relationship: .trusted
        )
        try await reverseRelation.save(on: localStore.database)

        let status = KeepTalkingNodeStatus(
            node: KeepTalkingNode(id: remoteNodeID),
            contextID: try #require(context.id),
            nodeRelations: [
                KeepTalkingNodeRelationStatus(
                    toNodeID: localNodeID,
                    relationship: .trusted,
                    actions: [
                        KeepTalkingAdvertisedAction(
                            actionID: actionID,
                            ownerNodeID: remoteNodeID,
                            descriptor: KeepTalkingActionDescriptor(
                                subject: nil,
                                action: KeepTalkingActionWithDescription(
                                    description: "Open a URL"
                                ),
                                object: nil
                            ),
                            payloadSummary: .primitive(
                                name: "open-with-url",
                                indexDescription: "Open a URL",
                                action: .openWithURL
                            ),
                            remoteAuthorisable: false,
                            blockingAuthorisation: false,
                            availability: .notApplicable
                        )
                    ]
                )
            ]
        )

        try await withKeepTalkingClient(client) { kt in
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(status)(kt)

            let mergedRelation = try await KeepTalkingNodeRelation.query(
                on: localStore.database
            )
            .filter(\.$from.$id, .equal, localNodeID)
            .filter(\.$to.$id, .equal, remoteNodeID)
            .first()
            let action = try await KeepTalkingAction.find(actionID, on: localStore.database)
            let isGranted = try await KeepTalkingActionsActuator.isActionGrantedToNode(
                node: localNode,
                action: try #require(action),
                context: context,
                selfNode: localNode
            )(localStore.database)

            #expect(mergedRelation?.id == relation.id)
            #expect(isGranted)
        }
    }

    @Test("remote action refreshes from broadcasts and returns after local removal")
    func remoteActionRefreshesAndReturnsAfterRemoval() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let local = KeepTalkingNode(id: UUID())
        let remote = KeepTalkingNode(id: UUID())
        let actionID = UUID()
        try await local.save(on: store.database)
        try await remote.save(on: store.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: UUID(),
                node: try #require(local.id)
            ),
            identity: KeepTalkingIdentity(node: try #require(local.id), localStore: store),
            transport: .unavailable
        )
        let advertised:
            (_ name: String, _ description: String, _ kind: KeepTalkingPrimitiveActionKind) ->
                KeepTalkingAdvertisedAction = { name, description, kind in
                    KeepTalkingAdvertisedAction(
                        actionID: actionID,
                        ownerNodeID: remote.id,
                        descriptor: name == "updated-action"
                            ? nil
                            : KeepTalkingActionDescriptor(
                                action: KeepTalkingActionWithDescription(
                                    description: "Descriptor: \(description)"
                                )
                            ),
                        payloadSummary: .primitive(
                            name: name,
                            indexDescription: description,
                            action: kind
                        ),
                        remoteAuthorisable: name == "updated-action",
                        blockingAuthorisation: name == "updated-action",
                        availability: name == "updated-action" ? .disabled : .notApplicable
                    )
                }

        try await withKeepTalkingClient(client) { kt in
            try await KeepTalkingActionsActuator.mergeNodeActions([
                advertised("original-action", "Original description", .openWithURL)
            ])(kt)
            try await KeepTalkingActionsActuator.mergeNodeActions([
                advertised("updated-action", "Updated description", .accessCalendar)
            ])(kt)

            let updatedAction = try #require(
                try await KeepTalkingAction.find(actionID, on: store.database)
            )
            guard case .primitive(let updatedBundle) = updatedAction.payload else {
                Issue.record("Expected an updated remote primitive")
                return
            }
            #expect(updatedBundle.name == "updated-action")
            #expect(updatedBundle.indexDescription == "Updated description")
            #expect(updatedBundle.action == .accessCalendar)
            #expect(updatedAction.descriptor?.action?.description == "Updated description")
            #expect(updatedAction.remoteAuthorisable == true)
            #expect(updatedAction.blockingAuthorisation == true)
            #expect(updatedAction.disabled == true)

            try await KeepTalkingActionsActuator.forgetRemoteAction(actionID: actionID)(kt)
            #expect(try await KeepTalkingAction.find(actionID, on: store.database) == nil)

            try await KeepTalkingActionsActuator.mergeNodeActions([
                advertised("updated-action", "Updated description", .accessCalendar)
            ])(kt)
            let restoredAction = try #require(
                try await KeepTalkingAction.find(actionID, on: store.database)
            )
            guard case .primitive(let restoredBundle) = restoredAction.payload else {
                Issue.record("Expected the remote primitive to return")
                return
            }
            #expect(restoredBundle.name == "updated-action")
            #expect(restoredBundle.indexDescription == "Updated description")
        }
    }

    @Test("incoming owner grant is recorded in its advertised context, scoped to it")
    func incomingNodeStatusRecordsOwnerGrantInAdvertisedContext() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let localNodeID = UUID(uuidString: "AAAAAAA1-9999-9999-9999-999999999999")!
        let remoteNodeID = UUID(uuidString: "BBBBBBB2-8888-8888-8888-888888888888")!
        let grantedContextID = UUID(uuidString: "CCCCCCC3-7777-7777-7777-777777777777")!
        let trustedContextID = UUID(uuidString: "DDDDDDD4-6666-6666-6666-666666666666")!
        let actionID = UUID(uuidString: "EEEEEEE5-5555-5555-5555-555555555555")!

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: grantedContextID,
                node: localNodeID
            ),
            identity: KeepTalkingIdentity(node: localNodeID, localStore: localStore),
            transport: .unavailable
        )

        let localNode = KeepTalkingNode(id: localNodeID)
        let remoteNode = KeepTalkingNode(id: remoteNodeID)
        let grantedContext = KeepTalkingContext(id: grantedContextID)
        let trustedContext = KeepTalkingContext(id: trustedContextID)

        try await localNode.save(on: localStore.database)
        try await remoteNode.save(on: localStore.database)
        try await grantedContext.save(on: localStore.database)
        try await trustedContext.save(on: localStore.database)

        let trustedRelation = try KeepTalkingNodeRelation(
            from: localNode,
            to: remoteNode,
            relationship: .trusted
        )
        try await trustedRelation.save(on: localStore.database)

        let status = KeepTalkingNodeStatus(
            node: KeepTalkingNode(id: remoteNodeID),
            contextID: try #require(grantedContext.id),
            nodeRelations: [
                KeepTalkingNodeRelationStatus(
                    toNodeID: localNodeID,
                    relationship: .trusted,
                    actions: [
                        KeepTalkingAdvertisedAction(
                            actionID: actionID,
                            ownerNodeID: remoteNodeID,
                            descriptor: KeepTalkingActionDescriptor(
                                subject: nil,
                                action: KeepTalkingActionWithDescription(
                                    description: "Open a URL"
                                ),
                                object: nil
                            ),
                            payloadSummary: .primitive(
                                name: "open-with-url",
                                indexDescription: "Open a URL",
                                action: .openWithURL
                            ),
                            remoteAuthorisable: false,
                            blockingAuthorisation: false,
                            availability: .notApplicable
                        )
                    ]
                )
            ]
        )

        try await withKeepTalkingClient(client) { kt in
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(status)(kt)

            let action = try await KeepTalkingAction.find(actionID, on: localStore.database)
            let actionLink = try await KeepTalkingNodeRelationActionRelation.query(
                on: localStore.database
            )
            .filter(\.$relation.$id, .equal, try #require(trustedRelation.id))
            .filter(\.$action.$id, .equal, actionID)
            .first()
            let requiredAction = try #require(action)
            // The owner (remote) advertised the grant in `grantedContext`, so the
            // receiver records it there and honours it...
            let grantedInAdvertisedContext = try await KeepTalkingActionsActuator.isActionGrantedToNode(
                node: localNode,
                action: requiredAction,
                context: grantedContext,
                selfNode: localNode
            )(localStore.database)
            // ...but it's SCOPED to that context: an unrelated context the local node
            // happens to trust the remote in does not inherit the grant. The receiver
            // materializes the incoming (remote→local) trust in the grant's own
            // context and deliberately does not re-gate on the local node's outgoing
            // trust scope (see mergeIncomingActionAuthorisations).
            let grantedInUnrelatedContext = try await KeepTalkingActionsActuator.isActionGrantedToNode(
                node: localNode,
                action: requiredAction,
                context: trustedContext,
                selfNode: localNode
            )(localStore.database)

            // The grant lands on the incoming relation, never on the local→remote outgoing one.
            #expect(actionLink == nil)
            #expect(grantedInAdvertisedContext)
            #expect(!grantedInUnrelatedContext)
        }
    }

    @Test("grant action permission supports actions hosted on owned nodes")
    func grantActionPermissionSupportsOwnedHostNodes() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let ownerNodeID = UUID(uuidString: "AAAA1111-0000-0000-0000-000000000001")!
        let ownedHostNodeID = UUID(uuidString: "BBBB2222-0000-0000-0000-000000000002")!
        let targetNodeID = UUID(uuidString: "CCCC3333-0000-0000-0000-000000000003")!
        let contextID = UUID(uuidString: "DDDD4444-0000-0000-0000-000000000004")!

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: contextID,
                node: ownerNodeID
            ),
            identity: KeepTalkingIdentity(node: ownerNodeID, localStore: localStore),
            transport: .unavailable
        )

        let ownerNode = KeepTalkingNode(id: ownerNodeID)
        let ownedHostNode = KeepTalkingNode(id: ownedHostNodeID)
        let targetNode = KeepTalkingNode(id: targetNodeID)
        let context = KeepTalkingContext(id: contextID)

        try await ownerNode.save(on: localStore.database)
        try await ownedHostNode.save(on: localStore.database)
        try await targetNode.save(on: localStore.database)
        try await context.save(on: localStore.database)

        let ownershipRelation = try KeepTalkingNodeRelation(
            from: ownerNode,
            to: ownedHostNode,
            relationship: .owner
        )
        try await ownershipRelation.save(on: localStore.database)

        let targetRelation = try KeepTalkingNodeRelation(
            from: ownedHostNode,
            to: targetNode,
            relationship: .trusted
        )
        try await targetRelation.save(on: localStore.database)

        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(
                    name: "open-with-url",
                    indexDescription: "Open a URL",
                    action: .openWithURL
                )
            ),
            node: ownedHostNode
        )(localStore.database)

        try await withKeepTalkingClient(client) { kt in
            try await KeepTalkingActionsActuator.grantActionPermission(
                actionID: try #require(action.id),
                toNodeID: targetNodeID,
                scope: .context(context)
            )(kt)

            let approval =
                try await KeepTalkingNodeRelationActionRelation
                .query(on: localStore.database)
                .filter(\.$relation.$id, .equal, try #require(targetRelation.id))
                .filter(\.$action.$id, .equal, try #require(action.id))
                .first()

            #expect(approval != nil)
            #expect(approval?.applicable(in: context) == true)
        }
    }

    @Test("incoming node status stores grants on the advertised action owner relation")
    func incomingNodeStatusStoresGrantOnAdvertisedActionOwnerRelation()
        async throws
    {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let localNodeID = UUID(uuidString: "AAAAAAA1-1111-1111-1111-111111111111")!
        let remoteNodeID = UUID(uuidString: "BBBBBBB2-2222-2222-2222-222222222222")!
        let ownedHostNodeID = remoteNodeID
        let contextID = UUID(uuidString: "DDDDDDD4-4444-4444-4444-444444444444")!
        let actionID = UUID(uuidString: "EEEEEEE5-5555-5555-5555-555555555555")!

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: contextID,
                node: localNodeID
            ),
            identity: KeepTalkingIdentity(node: localNodeID, localStore: localStore),
            transport: .unavailable
        )

        let localNode = KeepTalkingNode(id: localNodeID)
        let remoteNode = KeepTalkingNode(id: remoteNodeID)
        let context = KeepTalkingContext(id: contextID)

        try await localNode.save(on: localStore.database)
        try await remoteNode.save(on: localStore.database)
        try await context.save(on: localStore.database)

        let trustedRemoteRelation = try KeepTalkingNodeRelation(
            from: localNode,
            to: remoteNode,
            relationship: .trusted
        )
        try await trustedRemoteRelation.save(on: localStore.database)

        let reverseRelation = try KeepTalkingNodeRelation(
            from: remoteNode,
            to: localNode,
            relationship: .trusted
        )
        try await reverseRelation.save(on: localStore.database)

        let status = KeepTalkingNodeStatus(
            node: KeepTalkingNode(id: remoteNodeID),
            contextID: try #require(context.id),
            nodeRelations: [
                KeepTalkingNodeRelationStatus(
                    toNodeID: localNodeID,
                    relationship: .trusted,
                    actions: [
                        KeepTalkingAdvertisedAction(
                            actionID: actionID,
                            ownerNodeID: ownedHostNodeID,
                            descriptor: KeepTalkingActionDescriptor(
                                subject: nil,
                                action: KeepTalkingActionWithDescription(
                                    description: "Open a URL"
                                ),
                                object: nil
                            ),
                            payloadSummary: .primitive(
                                name: "open-with-url",
                                indexDescription: "Open a URL",
                                action: .openWithURL
                            ),
                            remoteAuthorisable: false,
                            blockingAuthorisation: false,
                            availability: .notApplicable
                        )
                    ]
                )
            ]
        )

        try await withKeepTalkingClient(client) { kt in
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(status)(kt)

            let action = try await KeepTalkingAction.find(actionID, on: localStore.database)
            let mergedLink = try await KeepTalkingNodeRelationActionRelation.query(
                on: localStore.database
            )
            .filter(\.$relation.$id, .equal, try #require(reverseRelation.id))
            .filter(\.$action.$id, .equal, actionID)
            .first()
            let isGranted = try await KeepTalkingActionsActuator.isActionGrantedToNode(
                node: localNode,
                action: try #require(action),
                context: context,
                selfNode: localNode
            )(localStore.database)

            #expect(mergedLink != nil)
            #expect(isGranted)
        }
    }

    @Test("incoming node status replaces grants only in its context")
    func incomingNodeStatusReplacesContextGrantSnapshot() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let local = KeepTalkingNode(id: UUID())
        let remote = KeepTalkingNode(id: UUID())
        let firstContext = KeepTalkingContext(id: UUID())
        let secondContext = KeepTalkingContext(id: UUID())
        let actionID = UUID()

        try await local.save(on: store.database)
        try await remote.save(on: store.database)
        try await firstContext.save(on: store.database)
        try await secondContext.save(on: store.database)

        let relation = try KeepTalkingNodeRelation(
            from: remote,
            to: local,
            relationship: .trusted
        )
        try await relation.save(on: store.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: try #require(firstContext.id),
                node: try #require(local.id)
            ),
            identity: KeepTalkingIdentity(node: try #require(local.id), localStore: store),
            transport: .unavailable
        )
        let advertised: (KeepTalkingActionScope) -> KeepTalkingAdvertisedAction = {
            scope in
            KeepTalkingAdvertisedAction(
                actionID: actionID,
                ownerNodeID: remote.id,
                descriptor: nil,
                payloadSummary: .primitive(
                    name: "calendar",
                    indexDescription: "Use a calendar",
                    action: .accessCalendar
                ),
                remoteAuthorisable: false,
                blockingAuthorisation: false,
                grantScope: scope,
                availability: .notApplicable,
                createdAt: Date()
            )
        }
        let status:
            (KeepTalkingContext, [KeepTalkingAdvertisedAction]) throws ->
                KeepTalkingNodeStatus = { context, actions in
                    KeepTalkingNodeStatus(
                        node: remote,
                        contextID: try context.requireID(),
                        nodeRelations: actions.isEmpty
                            ? []
                            : [
                                KeepTalkingNodeRelationStatus(
                                    toNodeID: try local.requireID(),
                                    relationship: .trusted,
                                    actions: actions
                                )
                            ]
                    )
                }

        try await withKeepTalkingClient(client) { kt in
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(
                try status(firstContext, [advertised(.verbs([.named("read")]))])
            )(kt)
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(
                try status(firstContext, [advertised(.verbs([.named("write")]))])
            )(kt)

            var links = try await KeepTalkingNodeRelationActionRelation.query(
                on: store.database
            )
            .filter(\.$relation.$id, .equal, try #require(relation.id))
            .filter(\.$action.$id, .equal, actionID)
            .all()
            #expect(links.count == 1)
            #expect(links.first?.permission == .verbs([.named("write")]))

            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(
                try status(secondContext, [advertised(.verbs([.named("read")]))])
            )(kt)
            try await KeepTalkingNodesActuator.mergeDiscoveredNodeStatus(
                try status(firstContext, [])
            )(kt)

            links = try await KeepTalkingNodeRelationActionRelation.query(
                on: store.database
            )
            .filter(\.$relation.$id, .equal, try #require(relation.id))
            .filter(\.$action.$id, .equal, actionID)
            .all()
            #expect(links.count == 1)
            #expect(links.first?.applicable(in: firstContext) == false)
            #expect(links.first?.applicable(in: secondContext) == true)
            #expect(links.first?.permission == .verbs([.named("read")]))
            #expect(try await KeepTalkingAction.find(actionID, on: store.database) != nil)
        }
    }

    @Test("node status advertises the effective grant scope")
    func nodeStatusAdvertisesGrantScope() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let owner = KeepTalkingNode(id: UUID())
        let recipient = KeepTalkingNode(id: UUID())
        let context = KeepTalkingContext(id: UUID())
        try await owner.save(on: store.database)
        try await recipient.save(on: store.database)
        try await context.save(on: store.database)

        let relation = try KeepTalkingNodeRelation(
            from: owner,
            to: recipient,
            relationship: .trusted
        )
        try await relation.save(on: store.database)
        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(
                    name: "calendar",
                    indexDescription: "Use a calendar",
                    action: .accessCalendar
                )
            ),
            node: owner
        )(store.database)
        let grant = try KeepTalkingNodeRelationActionRelation(
            relation: relation,
            action: action,
            approvingContext: .contexts([context]),
            permission: .verbs([.named("read")])
        )
        try await grant.save(on: store.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: try #require(context.id),
                node: try #require(owner.id)
            ),
            identity: KeepTalkingIdentity(node: try #require(owner.id), localStore: store),
            transport: .unavailable
        )
        try await withKeepTalkingClient(client) { kt in
            let status = try await KeepTalkingNodesActuator.currentNodeStatus(
                context: context,
                recipientNodeID: recipient.id
            )(kt)

            #expect(status.nodeRelations.first?.actions.first?.grantScope == .verbs([.named("read")]))
        }
    }

    @Test("action authorization is scoped to the relation target node")
    func actionAuthorizationIsScopedToRelationTargetNode() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let ownerNode = KeepTalkingNode(
            id: UUID(uuidString: "11111111-0000-0000-0000-000000000001")!
        )
        let grantedNode = KeepTalkingNode(
            id: UUID(uuidString: "22222222-0000-0000-0000-000000000002")!
        )
        let otherNode = KeepTalkingNode(
            id: UUID(uuidString: "33333333-0000-0000-0000-000000000003")!
        )
        let context = KeepTalkingContext(
            id: UUID(uuidString: "44444444-0000-0000-0000-000000000004")!
        )

        try await ownerNode.save(on: localStore.database)
        try await grantedNode.save(on: localStore.database)
        try await otherNode.save(on: localStore.database)
        try await context.save(on: localStore.database)

        let grantedRelation = try KeepTalkingNodeRelation(
            from: ownerNode,
            to: grantedNode,
            relationship: .trusted
        )
        try await grantedRelation.save(on: localStore.database)

        let otherRelation = try KeepTalkingNodeRelation(
            from: ownerNode,
            to: otherNode,
            relationship: .trusted
        )
        try await otherRelation.save(on: localStore.database)

        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(
                    name: "open-with-url",
                    indexDescription: "Open a URL",
                    action: .openWithURL
                )
            ),
            node: ownerNode
        )(localStore.database)

        let approval = try KeepTalkingNodeRelationActionRelation(
            relation: grantedRelation,
            action: action,
            approvingContext: .contexts([context])
        )
        try await approval.save(on: localStore.database)

        let grantedAuthorized =
            try await KeepTalkingActionsActuator.isActionGrantedToNode(
                node: grantedNode,
                action: action,
                context: context,
                selfNode: ownerNode
            )(localStore.database)
        let otherAuthorized =
            try await KeepTalkingActionsActuator.isActionGrantedToNode(
                node: otherNode,
                action: action,
                context: context,
                selfNode: ownerNode
            )(localStore.database)

        #expect(grantedAuthorized)
        #expect(!otherAuthorized)
    }

    @Test("action authorization prefers a trusted relation over a stale seen relation")
    func actionAuthorizationPrefersTrustedRelationOverPendingRelation()
        async throws
    {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let ownerNode = KeepTalkingNode(
            id: UUID(uuidString: "55555555-0000-0000-0000-000000000001")!
        )
        let targetNode = KeepTalkingNode(
            id: UUID(uuidString: "66666666-0000-0000-0000-000000000002")!
        )
        let context = KeepTalkingContext(
            id: UUID(uuidString: "77777777-0000-0000-0000-000000000003")!
        )

        try await ownerNode.save(on: localStore.database)
        try await targetNode.save(on: localStore.database)
        try await context.save(on: localStore.database)

        let pendingRelation = try KeepTalkingNodeRelation(
            from: ownerNode,
            to: targetNode,
            relationship: .seen
        )
        try await pendingRelation.save(on: localStore.database)

        let trustedRelation = try KeepTalkingNodeRelation(
            from: ownerNode,
            to: targetNode,
            relationship: .trusted
        )
        try await trustedRelation.save(on: localStore.database)

        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(
                    name: "open-with-url",
                    indexDescription: "Open a URL",
                    action: .openWithURL
                )
            ),
            node: ownerNode
        )(localStore.database)

        let approval = try KeepTalkingNodeRelationActionRelation(
            relation: trustedRelation,
            action: action,
            approvingContext: .contexts([context])
        )
        try await approval.save(on: localStore.database)

        let isAuthorized = try await KeepTalkingActionsActuator.isActionGrantedToNode(
            node: targetNode,
            action: action,
            context: context,
            selfNode: ownerNode
        )(localStore.database)

        #expect(isAuthorized)
    }

    @Test("grant action permission prefers a trusted relation over a stale seen relation")
    func grantActionPermissionPrefersTrustedRelationOverPendingRelation()
        async throws
    {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let ownerNodeID = UUID(uuidString: "88888888-0000-0000-0000-000000000001")!
        let targetNodeID = UUID(uuidString: "99999999-0000-0000-0000-000000000002")!
        let contextID = UUID(uuidString: "AAAAAAA0-0000-0000-0000-000000000003")!

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: contextID,
                node: ownerNodeID
            ),
            identity: KeepTalkingIdentity(node: ownerNodeID, localStore: localStore),
            transport: .unavailable
        )

        let ownerNode = KeepTalkingNode(id: ownerNodeID)
        let targetNode = KeepTalkingNode(id: targetNodeID)
        let context = KeepTalkingContext(id: contextID)

        try await ownerNode.save(on: localStore.database)
        try await targetNode.save(on: localStore.database)
        try await context.save(on: localStore.database)

        let pendingRelation = try KeepTalkingNodeRelation(
            from: ownerNode,
            to: targetNode,
            relationship: .seen
        )
        try await pendingRelation.save(on: localStore.database)

        let trustedRelation = try KeepTalkingNodeRelation(
            from: ownerNode,
            to: targetNode,
            relationship: .trusted
        )
        try await trustedRelation.save(on: localStore.database)

        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(
                    name: "open-with-url",
                    indexDescription: "Open a URL",
                    action: .openWithURL
                )
            ),
            node: ownerNode
        )(localStore.database)

        try await withKeepTalkingClient(client) { kt in
            try await KeepTalkingActionsActuator.grantActionPermission(
                actionID: try #require(action.id),
                toNodeID: targetNodeID,
                scope: .context(context)
            )(kt)

            let trustedApproval =
                try await KeepTalkingNodeRelationActionRelation
                .query(on: localStore.database)
                .filter(\.$relation.$id, .equal, try #require(trustedRelation.id))
                .filter(\.$action.$id, .equal, try #require(action.id))
                .first()
            let pendingApproval =
                try await KeepTalkingNodeRelationActionRelation
                .query(on: localStore.database)
                .filter(\.$relation.$id, .equal, try #require(pendingRelation.id))
                .filter(\.$action.$id, .equal, try #require(action.id))
                .first()

            #expect(trustedApproval != nil)
            #expect(pendingApproval == nil)
        }
    }

    @Test("grant action permission lets a trusted node be granted one context")
    func grantActionPermissionAcceptsContextScopedTrustForContextGrants()
        async throws
    {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let ownerNodeID = UUID(uuidString: "BBBBBBB0-0000-0000-0000-000000000001")!
        let targetNodeID = UUID(uuidString: "BBBBBBB0-0000-0000-0000-000000000002")!
        let contextID = UUID(uuidString: "BBBBBBB0-0000-0000-0000-000000000003")!

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: contextID,
                node: ownerNodeID
            ),
            identity: KeepTalkingIdentity(node: ownerNodeID, localStore: localStore),
            transport: .unavailable
        )

        let ownerNode = KeepTalkingNode(id: ownerNodeID)
        let targetNode = KeepTalkingNode(id: targetNodeID)
        let context = KeepTalkingContext(id: contextID)

        try await ownerNode.save(on: localStore.database)
        try await targetNode.save(on: localStore.database)
        try await context.save(on: localStore.database)

        let trustedRelation = try KeepTalkingNodeRelation(
            from: ownerNode,
            to: targetNode,
            relationship: .trusted
        )
        try await trustedRelation.save(on: localStore.database)

        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(
                    name: "open-with-url",
                    indexDescription: "Open a URL",
                    action: .openWithURL
                )
            ),
            node: ownerNode
        )(localStore.database)

        try await withKeepTalkingClient(client) { kt in
            try await KeepTalkingActionsActuator.grantActionPermission(
                actionID: try #require(action.id),
                toNodeID: targetNodeID,
                scope: .context(context)
            )(kt)

            let approval =
                try await KeepTalkingNodeRelationActionRelation
                .query(on: localStore.database)
                .filter(\.$relation.$id, .equal, try #require(trustedRelation.id))
                .filter(\.$action.$id, .equal, try #require(action.id))
                .first()

            #expect(approval != nil)
            #expect(approval?.applicable(in: context) == true)
        }
    }

    @Test("a staged action grant for a seen node activates once trusted")
    func stagedActionGrantOnPendingRelationActivatesOnceTrusted() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let ownerNode = KeepTalkingNode(id: UUID())
        let targetNode = KeepTalkingNode(id: UUID())
        let context = KeepTalkingContext(id: UUID())

        try await ownerNode.save(on: store.database)
        try await targetNode.save(on: store.database)
        try await context.save(on: store.database)

        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(
                    name: "open-with-url",
                    indexDescription: "Open a URL",
                    action: .openWithURL
                )
            ),
            node: ownerNode
        )(store.database)

        let contextID = try #require(context.id)
        let actionID = try #require(action.id)
        let ownerNodeID = try #require(ownerNode.id)
        let targetNodeID = try #require(targetNode.id)

        try await KeepTalkingActionsActuator.stageActionPermission(
            contextID: contextID,
            actionID: actionID,
            toNodeID: targetNodeID,
            node: ownerNode
        )(store.database)

        let relation = try #require(
            try await KeepTalkingNodeRelation.query(on: store.database)
                .filter(\.$from.$id, .equal, ownerNodeID)
                .filter(\.$to.$id, .equal, targetNodeID)
                .first()
        )
        #expect(relation.relationship == .seen)
        #expect(
            try await KeepTalkingNodesActuator.peerIntents(in: contextID)(store.database).map(\.nodeID)
                == [targetNodeID]
        )

        let relationID = try #require(relation.id)
        let approval = try #require(
            try await KeepTalkingNodeRelationActionRelation.query(on: store.database)
                .filter(\.$relation.$id, .equal, relationID)
                .filter(\.$action.$id, .equal, actionID)
                .first()
        )
        #expect(approval.applicable(in: context))

        let authorizedBeforeTrust = try await KeepTalkingActionsActuator.isActionGrantedToNode(
            node: targetNode,
            action: action,
            context: context,
            selfNode: ownerNode
        )(store.database)
        #expect(!authorizedBeforeTrust)

        relation.relationship = .trusted
        try await relation.save(on: store.database)

        let authorizedAfterTrust = try await KeepTalkingActionsActuator.isActionGrantedToNode(
            node: targetNode,
            action: action,
            context: context,
            selfNode: ownerNode
        )(store.database)
        #expect(authorizedAfterTrust)
    }

    @Test("early remote action result is cached until the caller waits for it")
    func earlyRemoteActionResultIsCached() async throws {
        let requestID = UUID(uuidString: "10000000-0000-0000-0000-000000000000")!
        let contextID = UUID(uuidString: "20000000-0000-0000-0000-000000000000")!
        let callerNodeID = UUID(uuidString: "30000000-0000-0000-0000-000000000000")!
        let targetNodeID = UUID(uuidString: "40000000-0000-0000-0000-000000000000")!
        let actionID = UUID(uuidString: "50000000-0000-0000-0000-000000000000")!
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: contextID,
                node: callerNodeID
            ),
            identity: KeepTalkingIdentity(node: callerNodeID, localStore: try await KeepTalkingInMemoryStore.make()),
            transport: .unavailable
        )
        let result = KeepTalkingActionCallResult(
            requestID: requestID,
            contextID: contextID,
            callerNodeID: callerNodeID,
            targetNodeID: targetNodeID,
            actionID: actionID,
            content: [.text(text: "ok", annotations: nil, _meta: nil)]
        )

        try await withKeepTalkingClient(client) { kt in
            #expect(!KeepTalkingActionsActuator.resolvePendingActionCall(result)(kt))

            // The result was cached by resolvePendingActionCall above, so this
            // returns immediately via the cache short-circuit — the patient wait /
            // target liveness path is never entered.
            let received = try await KeepTalkingActionsActuator.waitForActionCallResult(
                requestID: requestID,
                targetNodeID: targetNodeID
            )(kt)

            #expect(received.requestID == requestID)
            #expect(
                received.content
                    == [.text(text: "ok", annotations: nil, _meta: nil)]
            )
        }
    }

    @Test("early action-call acknowledgement is cached until the caller waits for it")
    func earlyActionCallAcknowledgementIsCached() async throws {
        let requestID = UUID(uuidString: "60000000-0000-0000-0000-000000000000")!
        let contextID = UUID(uuidString: "70000000-0000-0000-0000-000000000000")!
        let callerNodeID = UUID(uuidString: "80000000-0000-0000-0000-000000000000")!
        let targetNodeID = UUID(uuidString: "90000000-0000-0000-0000-000000000000")!
        let actionID = UUID(uuidString: "A0000000-0000-0000-0000-000000000000")!
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: contextID,
                node: callerNodeID
            ),
            identity: KeepTalkingIdentity(node: callerNodeID, localStore: try await KeepTalkingInMemoryStore.make()),
            transport: .unavailable
        )
        let acknowledgement = KeepTalkingRequestAck(
            requestID: requestID,
            contextID: contextID,
            callerNodeID: callerNodeID,
            targetNodeID: targetNodeID,
            kind: .actionCall,
            state: .received,
            actionID: actionID,
            message: "Received by target node."
        )

        try await withKeepTalkingClient(client) { kt in
            #expect(!KeepTalkingActionsActuator.resolvePendingActionCallAcknowledgement(acknowledgement)(kt))

            let received = try await KeepTalkingActionsActuator.waitForActionCallAcknowledgement(
                requestID: requestID,
                timeoutSeconds: 0.1
            )(kt)

            #expect(received?.requestID == requestID)
            #expect(received?.state == .received)
            #expect(received?.actionID == actionID)
        }
    }

    @Test("incoming remote action call for a context this node does not have is refused without a row")
    func incomingRemoteActionCallRefusesMissingContext() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let selfNodeID = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
        let callerNodeID = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!
        let contextID = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000003")!
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: contextID,
                node: selfNodeID
            ),
            identity: KeepTalkingIdentity(
                node: selfNodeID,
                localStore: localStore,
                keychain: KeepTalkingInMemoryKeychainStore(),
                primitiveRegistry: KeepTalkingPrimitiveRegistry(
                    toolParameters: { _ in ["type": AIProxyJSONValue.string("object")] },
                    callAction: { _, _, _, _ in KeepTalkingPrimitiveActionResponse(text: "opened") }
                )
            ),
            transport: .unavailable
        )
        let activityRecorder = ActionCallActivityRecorder()
        client.actionCallActivities.observe { activityRecorder.record($0) }

        let selfNode = KeepTalkingNode(id: selfNodeID)
        let callerNode = KeepTalkingNode(id: callerNodeID)
        try await selfNode.save(on: localStore.database)
        try await callerNode.save(on: localStore.database)

        let relation = try KeepTalkingNodeRelation(
            from: selfNode,
            to: callerNode,
            relationship: .trusted
        )
        try await relation.save(on: localStore.database)

        let bundle = KeepTalkingPrimitiveBundle(
            name: "open-with-url",
            indexDescription: "Open a URL",
            action: .openWithURL
        )
        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(bundle),
            node: selfNode
        )(localStore.database)

        let approval = try KeepTalkingNodeRelationActionRelation(
            relation: relation,
            action: action,
            approvingContext: .contexts([KeepTalkingContext(id: contextID)])
        )
        try await approval.save(on: localStore.database)

        let request = KeepTalkingActionCallRequest(
            contextID: contextID,
            callerNodeID: callerNodeID,
            targetNodeID: selfNodeID,
            call: KeepTalkingActionCall(
                action: try #require(action.id),
                arguments: [
                    "url": .string("https://example.com")
                ],
                metadata: .init()
            )
        )

        try await withKeepTalkingClient(client) { kt in
            await #expect(throws: KeepTalkingClientError.self) {
                try await KeepTalkingActionsActuator.handleIncomingActionCallRequest(request)(kt)
            }

            let storedContext = try await KeepTalkingContext.query(
                on: localStore.database
            )
            .filter(\.$id, .equal, contextID)
            .first()

            #expect(storedContext == nil)
            #expect(activityRecorder.snapshot().isEmpty)
        }
    }
}
