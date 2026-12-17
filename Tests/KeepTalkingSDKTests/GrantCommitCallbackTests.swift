import Foundation
import Testing

@testable import KeepTalkingSDK

/// Lock-based so the signal handler records synchronously, in order.
final class GrantCommitRecorder: @unchecked Sendable {
    private let recorder = SignalRecorder<[KeepTalkingGrantCommit]>()

    func record(_ batch: [KeepTalkingGrantCommit]) {
        recorder.record(batch)
    }

    func snapshot() -> [[KeepTalkingGrantCommit]] {
        recorder.snapshot
    }

    var flattened: [KeepTalkingGrantCommit] {
        recorder.snapshot.flatMap { $0 }
    }

    /// Delivery is asynchronous: wait for the batches a test expects.
    func waitForBatches(_ count: Int) async {
        await recorder.waitForCount(count)
    }

    func settle() async {
        await recorder.settle()
    }
}

/// `grantCommits` is the telemetry seam for every grant mutation an
/// instance client performs. These tests pin what a consumer can rely on:
/// one commit per changed peer, the lane the caller passed, nothing on a
/// throw, and silence from scope-only updates.
struct GrantCommitCallbackTests {
    private struct Fixture {
        let store: KeepTalkingInMemoryStore
        let owner: KeepTalkingNode
        let recipient: KeepTalkingNode
        let context: KeepTalkingContext
        let action: KeepTalkingAction
        let client: KeepTalkingClient
        let recorder: GrantCommitRecorder

        var ownerID: UUID { owner.id! }
        var recipientID: UUID { recipient.id! }
        var contextID: UUID { context.id! }
        var actionID: UUID { action.id! }
    }

    private func makeFixture() async throws -> Fixture {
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
                .init(
                    name: "commit-test",
                    indexDescription: "Commit test",
                    action: .openWithURL
                )),
            node: owner
        )(store.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: try context.requireID(),
                node: try owner.requireID()
            ),
            identity: KeepTalkingIdentity(node: try owner.requireID(), localStore: store),
            transport: .unavailable
        )
        let recorder = GrantCommitRecorder()
        client.identity.grantCommits.observe { recorder.record($0) }

        return Fixture(
            store: store,
            owner: owner,
            recipient: recipient,
            context: context,
            action: action,
            client: client,
            recorder: recorder
        )
    }

    @Test("a transaction reports one commit per entry, grants and revokes alike, with the lane")
    func transactionReportsEveryEntry() async throws {
        let fixture = try await makeFixture()

        var grant = KeepTalkingGrantTransaction()
        grant.grant(in: fixture.contextID, actionID: fixture.actionID, to: fixture.recipientID)
        try await withKeepTalkingClient(fixture.client) { kt in
            try await KeepTalkingActionsActuator.grantActionPermission(
                transaction: grant,
                lane: .workbench
            )(kt)

            var revoke = KeepTalkingGrantTransaction()
            revoke.revoke(in: fixture.contextID, actionID: fixture.actionID, from: fixture.recipientID)
            try await KeepTalkingActionsActuator.grantActionPermission(
                transaction: revoke,
                lane: .workbench
            )(kt)

            await fixture.recorder.waitForBatches(2)
            let commits = fixture.recorder.flattened
            #expect(
                commits == [
                    .init(
                        contextID: fixture.contextID,
                        toNodeID: fixture.recipientID,
                        change: .actionGranted(scope: nil),
                        lane: .workbench
                    ),
                    .init(
                        contextID: fixture.contextID,
                        toNodeID: fixture.recipientID,
                        change: .actionRevoked,
                        lane: .workbench
                    ),
                ]
            )
            #expect(fixture.recorder.snapshot().count == 2)
        }
    }

    @Test("the lane defaults to .other when a caller does not say")
    func laneDefaultsToOther() async throws {
        let fixture = try await makeFixture()

        try await withKeepTalkingClient(fixture.client) { kt in
            try await KeepTalkingActionsActuator.grantActionPermission(
                actionID: fixture.actionID,
                toNodeID: fixture.recipientID,
                scope: .all,
                grantScope: .verbs([])
            )(kt)

            await fixture.recorder.waitForBatches(1)
            let commits = fixture.recorder.flattened
            #expect(commits.count == 1)
            #expect(commits.first?.lane == .other)
            #expect(commits.first?.contextID == nil)
            #expect(commits.first?.change == .actionGranted(scope: .verbs([])))
        }
    }

    @Test("a row-level revert names the grantee it took access from")
    func rowRevertNamesGrantee() async throws {
        let fixture = try await makeFixture()

        var grant = KeepTalkingGrantTransaction()
        grant.grant(in: fixture.contextID, actionID: fixture.actionID, to: fixture.recipientID)
        try await withKeepTalkingClient(fixture.client) { kt in
            try await KeepTalkingActionsActuator.grantActionPermission(
                transaction: grant,
                lane: .chat
            )(kt)

            let row = try #require(
                try await KeepTalkingNodeRelationActionRelation.query(on: fixture.store.database)
                    .first()
            )
            try await KeepTalkingActionsActuator.revokeActionPermissionGrant(
                grantID: try row.requireID(),
                lane: .chat
            )(kt)

            await fixture.recorder.waitForBatches(2)
            let commits = fixture.recorder.flattened
            #expect(commits.count == 2)
            #expect(
                commits.last
                    == .init(
                        contextID: fixture.contextID,
                        toNodeID: fixture.recipientID,
                        change: .actionRevoked,
                        lane: .chat
                    )
            )
        }
    }

    @Test("a tag grant reports how many self-hosted actions it reaches")
    func aliasGrantReportsReach() async throws {
        let fixture = try await makeFixture()
        let secondAction = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                .init(
                    name: "commit-test-2",
                    indexDescription: "Commit test 2",
                    action: .openWithURL
                )),
            node: fixture.owner
        )(fixture.store.database)
        let firstTag = KeepTalkingMapping(
            target: .action(fixture.actionID),
            kind: .tag,
            value: "Utilities"
        )
        let secondTag = KeepTalkingMapping(
            target: .action(try secondAction.requireID()),
            kind: .tag,
            value: "Utilities"
        )
        try await firstTag.save(on: fixture.store.database)
        try await secondTag.save(on: fixture.store.database)

        try await withKeepTalkingClient(fixture.client) { kt in
            try await KeepTalkingNodesActuator.grantAliasPermission(
                aliasID: try firstTag.requireID(),
                toNodeID: fixture.recipientID,
                scope: .context(fixture.context),
                lane: .workbench
            )(kt)
            try await KeepTalkingNodesActuator.revokeAliasPermission(
                aliasID: try firstTag.requireID(),
                fromNodeID: fixture.recipientID,
                context: fixture.context,
                lane: .workbench
            )(kt)

            await fixture.recorder.waitForBatches(2)
            let commits = fixture.recorder.flattened
            #expect(
                commits == [
                    .init(
                        contextID: fixture.contextID,
                        toNodeID: fixture.recipientID,
                        change: .aliasGranted(reachesActionCount: 2),
                        lane: .workbench
                    ),
                    .init(
                        contextID: fixture.contextID,
                        toNodeID: fixture.recipientID,
                        change: .aliasRevoked,
                        lane: .workbench
                    ),
                ]
            )
        }
    }

    @Test("a throwing grant reports nothing")
    func throwingGrantReportsNothing() async throws {
        let fixture = try await makeFixture()
        let stranger = UUID()

        try await withKeepTalkingClient(fixture.client) { kt async throws in
            await #expect(throws: (any Error).self) {
                try await KeepTalkingActionsActuator.grantActionPermission(
                    actionID: fixture.actionID,
                    toNodeID: stranger,
                    scope: .all,
                    lane: .chat
                )(kt)
            }

            await fixture.recorder.settle()
            #expect(fixture.recorder.flattened.isEmpty)
        }
    }

    @Test("scope-only updates stay silent")
    func scopeUpdateIsSilent() async throws {
        let fixture = try await makeFixture()

        var grant = KeepTalkingGrantTransaction()
        grant.grant(in: fixture.contextID, actionID: fixture.actionID, to: fixture.recipientID)
        try await withKeepTalkingClient(fixture.client) { kt in
            try await KeepTalkingActionsActuator.grantActionPermission(
                transaction: grant,
                lane: .chat
            )(kt)
            let row = try #require(
                try await KeepTalkingNodeRelationActionRelation.query(on: fixture.store.database)
                    .first()
            )

            try await KeepTalkingActionsActuator.updateGrantPermission(
                grantID: try row.requireID(),
                grantScope: .verbs([])
            )(kt)

            await fixture.recorder.waitForBatches(1)
            await fixture.recorder.settle()
            #expect(fixture.recorder.flattened.count == 1)
        }
    }
}
