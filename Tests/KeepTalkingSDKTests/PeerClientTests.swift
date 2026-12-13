#if canImport(Darwin)
import AIProxy
import Crypto
import FluentKit
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import KeepTalkingSDK

struct DirectPeerGateTests {
    @Test("anyTrusted admits owners and trusted nodes; ownerOnly admits owners alone")
    func gateAdmits() {
        let anyTrusted = KeepTalkingDirectPeerGate.anyTrusted
        #expect(anyTrusted.admits(.owner))
        #expect(anyTrusted.admits(.trustedInAllContext))
        #expect(anyTrusted.admits(.trusted([])))
        #expect(!anyTrusted.admits(.pending))
        #expect(KeepTalkingDirectPeerGate.ownerOnly.admits(.owner))
        #expect(!KeepTalkingDirectPeerGate.ownerOnly.admits(.trustedInAllContext))
    }

    @Test("calls, catalog and one-time blobs ride direct links; conversation traffic doesn't")
    func kindGates() {
        for kind in [
            KeepTalkingEnvelopeKind.actionCatalogRequest, .actionCatalogResult, .actionCallRequest, .requestAck,
            .actionCallResult, .oneTimeBlob,
        ] {
            #expect(kind.directPeerGate == .anyTrusted)
        }
        #expect(KeepTalkingEnvelopeKind.message.directPeerGate == nil)
        #expect(KeepTalkingEnvelopeKind.blobTransfer.directPeerGate == nil)
        #expect(KeepTalkingEnvelopeKind.ownedContextJoinRequest.directPeerGate == .ownerOnly)
        #expect(KeepTalkingEnvelopeKind.ownedContextJoinBundle.directPeerGate == .ownerOnly)
        #expect(KeepTalkingEnvelopeKind.directTransactionSync.directPeerGate == .ownerOnly)
        #expect(KeepTalkingEnvelopeKind.ownedDeviceState.directPeerGate == .ownerOnly)
        #expect(KeepTalkingEnvelopeKind.ownedDeviceManage.directPeerGate == .ownerOnly)
    }
}

private struct Seed {
    let localID: UUID
    let localKey: Curve25519.KeyAgreement.PrivateKey

    func trust(
        _ remoteID: UUID,
        remoteKey: Curve25519.KeyAgreement.PrivateKey,
        relationship: KeepTalkingRelationship,
        storePrivateKey: Bool = true,
        on database: any Database,
        keychain: any KeepTalkingKeychainStore
    ) async throws {
        try await KeepTalkingNode.findOrCreate(localID, on: database)
        try await KeepTalkingNode.findOrCreate(remoteID, on: database)
        let outgoing = KeepTalkingNodeRelation(fromID: localID, toID: remoteID, relationship: relationship)
        try await outgoing.create(on: database)
        if storePrivateKey {
            try await keychain.set(
                .nodeIdentityPriv(relationID: try outgoing.requireID()),
                value: Data(localKey.rawRepresentation)
            )
            try await KeepTalkingNodeIdentityKey(
                relation: outgoing,
                publicKey: Data(localKey.publicKey.rawRepresentation).base64EncodedString()
            ).create(on: database)
        }
        let incoming = KeepTalkingNodeRelation(fromID: remoteID, toID: localID, relationship: .pending)
        try await incoming.create(on: database)
        try await KeepTalkingNodeIdentityKey(
            relation: incoming,
            publicKey: Data(remoteKey.publicKey.rawRepresentation).base64EncodedString()
        ).create(on: database)
    }
}

struct DirectPeerAllowlistTests {
    @Test("the allowlist holds trusted peers whose keys we both hold, nothing else")
    func allowlist() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let keychain = KeepTalkingInMemoryKeychainStore()
        let seed = Seed(localID: UUID(), localKey: .init())
        let trusted = UUID()
        let trustedKey = Curve25519.KeyAgreement.PrivateKey()
        let owner = UUID()
        try await seed.trust(
            trusted, remoteKey: trustedKey, relationship: .trustedInAllContext,
            on: store.database, keychain: keychain)
        try await seed.trust(
            owner, remoteKey: .init(), relationship: .owner,
            on: store.database, keychain: keychain)
        try await seed.trust(
            UUID(), remoteKey: .init(), relationship: .pending,
            on: store.database, keychain: keychain)
        try await seed.trust(
            UUID(), remoteKey: .init(), relationship: .owner,
            storePrivateKey: false, on: store.database, keychain: keychain)

        let entries = try await KeepTalkingNodesActuator.directPeers(
            localNodeID: seed.localID,
            keychain: keychain
        )(store.database)
        #expect(Set(entries.map(\.nodeID)) == [trusted, owner])
        let entry = try #require(entries.first { $0.nodeID == trusted })
        #expect(entry.relationship == .trustedInAllContext)
        #expect(entry.remotePublicKey == Data(trustedKey.publicKey.rawRepresentation))
        #expect(entry.localPrivateKey.publicKey.rawRepresentation == seed.localKey.publicKey.rawRepresentation)
        await store.shutdown()
    }

    @Test("revoking demotes the relation to pending and drops the peer from the allowlist")
    func revokeDemotes() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let keychain = KeepTalkingInMemoryKeychainStore()
        let seed = Seed(localID: UUID(), localKey: .init())
        let remote = UUID()
        try await seed.trust(
            remote, remoteKey: .init(), relationship: .trustedInAllContext,
            on: store.database, keychain: keychain)

        try await KeepTalkingNodesActuator.revokeDirectTrust(of: remote, localNodeID: seed.localID)(store.database)
        let relation = try await KeepTalkingNodeRelation.strongest(from: seed.localID, to: remote, on: store.database)
        #expect(relation?.relationship == .pending)
        let entries = try await KeepTalkingNodesActuator.directPeers(
            localNodeID: seed.localID,
            keychain: keychain
        )(store.database)
        #expect(entries.isEmpty)
        await store.shutdown()
    }
}

@Suite(.serialized)
struct PeerClientTests {
    private final class Lines: Sendable {
        private let box = NIOLockedValueBox<[String]>([])

        func append(_ line: String) {
            box.withLockedValue { $0.append(line) }
        }

        func contains(_ match: (String) -> Bool) -> Bool {
            box.withLockedValue { $0.contains(where: match) }
        }

        func waitFor(within timeout: Duration = .seconds(10), _ match: (String) -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if contains(match) { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }

            return contains(match)
        }
    }

    private struct Node {
        let seed: Seed
        let store: KeepTalkingInMemoryStore
        let keychain: KeepTalkingInMemoryKeychainStore
        let executor: KeepTalkingClient
        let client: KeepTalkingPeerClient
        let lines: Lines
        let subscription: KeepTalkingSignalSubscription

        var id: UUID { seed.localID }

        static func started(
            on sfu: FakePairSFU,
            addressBook: KeepTalkingIrohDirectAddressBook? = nil,
            primitiveRegistry: KeepTalkingPrimitiveRegistry? = nil
        ) async throws -> Node {
            let seed = Seed(localID: UUID(), localKey: .init())
            let store = try await KeepTalkingInMemoryStore.make()
            let keychain = KeepTalkingInMemoryKeychainStore()
            let executor = KeepTalkingClient(
                config: KeepTalkingConfig(node: seed.localID),
                runtime: KeepTalkingActionRuntime(
                    node: seed.localID,
                    localStore: store,
                    keychain: keychain,
                    primitiveRegistry: primitiveRegistry
                ),
                localStore: store,
                keychain: keychain
            )
            let client = KeepTalkingPeerClient(
                localNodeID: seed.localID,
                localStore: store,
                keychain: keychain,
                transport: sfu.transport,
                configuration: .init(
                    dialTimeout: .seconds(2),
                    handshakeTimeout: .seconds(5),
                    pairHelloInterval: .milliseconds(200),
                    addressBook: addressBook
                ),
                runtime: executor.runtime,
                executor: { _ in executor }
            )
            let lines = Lines()
            let subscription = client.signals.log.observe { lines.append($0) }
            try await client.start()

            return Node(
                seed: seed,
                store: store,
                keychain: keychain,
                executor: executor,
                client: client,
                lines: lines,
                subscription: subscription
            )
        }

        func trust(_ other: Node, as relationship: KeepTalkingRelationship = .trustedInAllContext) async throws {
            try await seed.trust(
                other.id,
                remoteKey: other.seed.localKey,
                relationship: relationship,
                on: store.database,
                keychain: keychain
            )
            try await client.reloadPeers()
        }

        func stop() async {
            await client.stop()
            await store.shutdown()
        }
    }

    @Test("a catalog request crosses to a trusted peer and its answer comes back")
    func catalogRoundTrip() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        #expect(alice.client.signals.lifecycle.current.state == .running)
        try await alice.trust(bob)
        try await bob.trust(alice)

        let unknownAction = UUID()
        let result = try await alice.client.requestActionCatalog(
            from: bob.id,
            queries: [KeepTalkingActionCatalogQuery(actionID: unknownAction, kind: .mcpTools)],
            timeout: .seconds(10)
        )
        #expect(result.callerNodeID == alice.id)
        #expect(result.targetNodeID == bob.id)
        #expect(result.items.map(\.actionID) == [unknownAction])
        #expect(result.items.first?.isError == true)
        #expect(alice.client.signals.onlinePeerNodeIDs.current.contains(bob.id))

        await alice.stop()
        await bob.stop()
    }

    @Test("a catalog request naming another caller is refused")
    func spoofedCallerRefused() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        try await alice.trust(bob)
        try await bob.trust(alice)

        let spoofed = KeepTalkingActionCatalogRequest(
            contextID: KeepTalkingPeerClient.noContext,
            callerNodeID: UUID(),
            targetNodeID: bob.id,
            queries: []
        )
        try alice.client.send(spoofed, to: bob.id)
        #expect(await bob.lines.waitFor { $0.contains("refused catalog request") && $0.contains("mismatched") })

        await alice.stop()
        await bob.stop()
    }

    @Test("a remote action call crosses the direct link, runs on the target and returns its result")
    func remoteCallCrossesDirectLink() async throws {
        let sfu = FakePairSFU()
        let addresses = KeepTalkingIrohDirectAddressBook()
        let alice = try await Node.started(on: sfu, addressBook: addresses)
        let bob = try await Node.started(
            on: sfu,
            addressBook: addresses,
            primitiveRegistry: KeepTalkingPrimitiveRegistry(
                toolParameters: { _ in ["type": AIProxyJSONValue.string("object")] },
                callAction: { _, _, _, _ in KeepTalkingPrimitiveActionResponse(text: "opened") }
            )
        )
        try await alice.trust(bob)
        try await bob.trust(alice)
        let contextID = UUID()
        try await KeepTalkingContext(id: contextID).save(on: alice.store.database)
        try await KeepTalkingContext(id: contextID).save(on: bob.store.database)
        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(name: "open-with-url", indexDescription: "Open a URL", action: .openWithURL)
            ),
            node: try await KeepTalkingNode.findOrCreate(bob.id, on: bob.store.database)
        )(bob.store.database)
        let relation = try #require(
            try await KeepTalkingNodeRelation.strongest(from: bob.id, to: alice.id, on: bob.store.database)
        )
        try await KeepTalkingNodeRelationActionRelation(
            relation: relation,
            action: action,
            approvingContext: .contexts([KeepTalkingContext(id: contextID)])
        ).save(on: bob.store.database)

        let result = try await withKeepTalkingClient(alice.executor.context) { kt in
            try await KeepTalkingActionsActuator.dispatchActionCall(
                actionOwner: bob.id,
                call: KeepTalkingActionCall(
                    action: try action.requireID(),
                    arguments: ["url": .string("https://example.com")],
                    metadata: .init()
                ),
                context: KeepTalkingContext(id: contextID)
            )(kt)
        }
        #expect(!result.isError, "\(result.errorMessage ?? "")")
        #expect(result.content == [.text(text: "opened", annotations: nil, _meta: nil)])
        #expect(result.callerNodeID == alice.id)
        #expect(result.targetNodeID == bob.id)

        await alice.stop()
        await bob.stop()
    }

    @Test("a one-time blob crosses the direct link to its recipient, and only to it")
    func oneTimeBlobCrossesDirectLink() async throws {
        let sfu = FakePairSFU()
        let addresses = KeepTalkingIrohDirectAddressBook()
        let alice = try await Node.started(on: sfu, addressBook: addresses)
        let bob = try await Node.started(on: sfu, addressBook: addresses)
        let carol = try await Node.started(on: sfu, addressBook: addresses)
        try await alice.trust(bob)
        try await bob.trust(alice)
        try await carol.trust(bob)
        try await bob.trust(carol)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let payload = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let source = directory.appendingPathComponent("source.bin")
        try payload.write(to: source)

        let ref = try await withKeepTalkingClient(bob.executor.context) { kt in
            try await KeepTalkingTransferActuator.sendOneTimeBlob(
                fileURL: source,
                filename: "report.bin",
                mimeType: "application/octet-stream",
                to: alice.id
            )(kt)
        }
        let received = try await withKeepTalkingClient(alice.executor.context) { kt in
            try await KeepTalkingTransferActuator.materializeOneTimeBlob(
                ref,
                from: bob.id,
                into: directory.appendingPathComponent("alice"),
                timeout: 20
            )(kt)
        }
        #expect(try Data(contentsOf: received) == payload)

        await #expect(throws: KeepTalkingOneTimeBlobError.self) {
            try await withKeepTalkingClient(carol.executor.context) { kt in
                try await KeepTalkingTransferActuator.materializeOneTimeBlob(
                    ref,
                    from: bob.id,
                    into: directory.appendingPathComponent("carol"),
                    timeout: 10
                )(kt)
            }
        }

        await alice.stop()
        await bob.stop()
        await carol.stop()
    }

    @Test("a one-time blob crosses the SFU pair room when there's no direct path")
    func oneTimeBlobCrossesPairRoom() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        try await alice.trust(bob)
        try await bob.trust(alice)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let payload = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        let source = directory.appendingPathComponent("source.bin")
        try payload.write(to: source)

        let ref = try await withKeepTalkingClient(bob.executor.context) { kt in
            try await KeepTalkingTransferActuator.sendOneTimeBlob(
                fileURL: source,
                filename: "notes.bin",
                mimeType: "application/octet-stream",
                to: alice.id
            )(kt)
        }
        let received = try await withKeepTalkingClient(alice.executor.context) { kt in
            try await KeepTalkingTransferActuator.materializeOneTimeBlob(
                ref,
                from: bob.id,
                into: directory.appendingPathComponent("alice"),
                timeout: 30
            )(kt)
        }
        #expect(try Data(contentsOf: received) == payload)

        await alice.stop()
        await bob.stop()
    }

    @Test("stopping the peer client cancels in-flight incoming calls and fails pending outgoing ones")
    func stopCancelsCalls() async throws {
        let sfu = FakePairSFU()
        let node = try await Node.started(on: sfu)
        let coordinator = node.executor.runtime.actionCallCoordinator
        let request = KeepTalkingActionCallRequest(
            contextID: UUID(),
            callerNodeID: UUID(),
            targetNodeID: node.id,
            call: KeepTalkingActionCall(action: UUID())
        )
        let cancelled = NIOLockedValueBox(false)
        let decision = coordinator.beginOrJoinIncoming(request: request) {
            Task<KeepTalkingActionCallResult, Never> {
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch {
                    cancelled.withLockedValue { $0 = error is CancellationError }
                }
                return KeepTalkingActionsActuator.actionCallCancelledResult(request)
            }
        }
        guard case .started(let incoming) = decision else {
            Issue.record("Expected the incoming call to start")
            return
        }
        let outgoing = Task {
            try await withCheckedThrowingContinuation { continuation in
                coordinator.registerResultWaiter(requestID: UUID(), continuation: continuation)
            }
        }
        try await Task.sleep(for: .milliseconds(100))

        await node.stop()

        _ = await incoming.value
        #expect(cancelled.withLockedValue { $0 })
        await #expect(throws: KeepTalkingPeerClientError.self) { _ = try await outgoing.value }
    }

    private final class Changes: Sendable {
        private let box = NIOLockedValueBox<[KeepTalkingOwnedContextChange]>([])

        func append(_ change: KeepTalkingOwnedContextChange) {
            box.withLockedValue { $0.append(change) }
        }

        var all: [KeepTalkingOwnedContextChange] { box.withLockedValue { $0 } }

        var joined: Set<UUID> {
            Set(
                all.compactMap { change in
                    guard case .joined(let join) = change else { return nil }
                    return join.contextID
                })
        }
    }

    private static func follow(_ node: Node) -> (Changes, KeepTalkingSignalSubscription) {
        let changes = Changes()
        let database = node.store.database
        let subscription = node.client.signals.ownedContextChanges.observe { change in
            changes.append(change)
            Task {
                switch change {
                    case .joined(let join):
                        _ = try? await KeepTalkingContextActuator.applyContextJoin(join)(database)
                    case .left(let contextID):
                        try? await KeepTalkingContextActuator.applyContextLeave(contextID)(database)
                    case .renamed:
                        break
                }
            }
        }

        return (changes, subscription)
    }

    @discardableResult
    private static func addContext(
        _ contextID: UUID,
        named name: String? = nil,
        updatedAt: Date? = nil,
        secret: Data?,
        to node: Node
    ) async throws -> [KeepTalkingDirectTransactionDTO] {
        if let secret {
            try await node.keychain.set(.groupSecret(contextID: contextID), value: secret)
        }
        return try await KeepTalkingContextActuator.recordContextCreation(
            contextID: contextID,
            named: name,
            updatedAt: updatedAt,
            by: node.id
        )(node.store.database)
    }

    private static func name(of contextID: UUID, on node: Node) async throws -> String? {
        try await KeepTalkingNodesActuator.alias(for: .context(contextID))(node.store.database)
    }

    private static func holds(_ contextID: UUID, _ node: Node) async throws -> Bool {
        try await KeepTalkingContext.find(contextID, on: node.store.database) != nil
    }

    @Test("owner devices take in the conversations the other holds, named and in place, never left or secretless ones")
    func ownedContextsJoin() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let plain = UUID()
        let named = UUID()
        let left = UUID()
        let secretless = UUID()
        try await Self.addContext(plain, secret: Data(repeating: 1, count: 32), to: alice)
        let lastActive = Date(timeIntervalSince1970: 1_780_000_000)
        try await Self.addContext(
            named,
            named: "Plans",
            updatedAt: lastActive,
            secret: Data(repeating: 2, count: 32),
            to: alice
        )
        try await Self.addContext(left, secret: Data(repeating: 3, count: 32), to: alice)
        try await KeepTalkingContextActuator.recordContextLeave(left, by: alice.id)(alice.store.database)
        try await Self.addContext(secretless, secret: nil, to: alice)
        let (changes, subscription) = Self.follow(bob)
        defer { subscription.cancel() }

        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)

        #expect(
            try await Self.eventually {
                let plainHeld = try await Self.holds(plain, bob)
                let namedHeld = try await Self.holds(named, bob)
                return plainHeld && namedHeld
            }
        )
        #expect(try await Self.name(of: named, on: bob) == "Plans")
        let joined = try await KeepTalkingContext.find(named, on: bob.store.database)
        #expect(joined?.updatedAt == lastActive)

        let fresh = UUID()
        let rows = try await Self.addContext(fresh, named: "Fresh", secret: Data(repeating: 5, count: 32), to: alice)
        alice.client.publishTransactions(rows)
        #expect(try await Self.eventually { try await Self.holds(fresh, bob) })
        #expect(try await Self.name(of: fresh, on: bob) == "Fresh")
        try await Task.sleep(for: .milliseconds(300))
        #expect(changes.joined.isDisjoint(with: [left, secretless]))
        let leftHeld = try await Self.holds(left, bob)
        let secretlessHeld = try await Self.holds(secretless, bob)
        #expect(!leftHeld && !secretlessHeld)
        let unapplied =
            try await KeepTalkingDirectTransactionActuator
            .unappliedDirectTransactions()(bob.store.database)
        #expect(
            unapplied.map(\.subject) == [
                KeepTalkingDirectTransactionBody.contextMembership(contextID: secretless, member: true).subject
            ])

        await alice.stop()
        await bob.stop()
    }

    @Test("a rename and then a leave on one owner device reach the other")
    func ownedRenameAndLeave() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let context = UUID()
        try await Self.addContext(context, named: "Old", secret: Data(repeating: 1, count: 32), to: alice)
        let (changes, subscription) = Self.follow(bob)
        defer { subscription.cancel() }
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)
        #expect(try await Self.eventually { try await Self.name(of: context, on: bob) == "Old" })

        let renamed = try await KeepTalkingContextActuator.recordContextRename(
            context,
            to: "New",
            by: alice.id
        )(alice.store.database)
        alice.client.publishTransactions([renamed])
        #expect(try await Self.eventually { try await Self.name(of: context, on: bob) == "New" })
        #expect(changes.all.contains(.renamed(context)))

        let leave = try await KeepTalkingContextActuator.recordContextLeave(context, by: alice.id)(alice.store.database)
        alice.client.publishTransactions([leave])
        #expect(try await Self.eventually { !(try await Self.holds(context, bob)) })
        #expect(changes.all.contains(.left(context)))
        #expect(
            try await Self.eventually {
                try await KeepTalkingDirectTransactionActuator.unappliedDirectTransactions()(bob.store.database)
                    .isEmpty
            }
        )

        await alice.stop()
        await bob.stop()
    }

    @Test("a trusted peer that isn't an owner device can't ask for conversation secrets")
    func nonOwnerGetsNoContexts() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let context = UUID()
        try await Self.addContext(context, secret: Data(repeating: 1, count: 32), to: alice)
        try await alice.trust(bob)
        try await bob.trust(alice)

        try bob.client.send(KeepTalkingOwnedContextJoinRequest(contextIDs: [context]), to: alice.id)
        #expect(await alice.lines.waitFor { $0.contains("refused ownedContextJoinRequest") })
        #expect(!alice.lines.contains { $0.contains("sent ") })

        await alice.stop()
        await bob.stop()
    }

    @Test("a peer that doesn't trust us never answers")
    func untrustedPeerIsSilent() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        try await alice.trust(bob)
        try await bob.trust(alice, as: .pending)

        await #expect(throws: KeepTalkingPeerClientError.self) {
            try await alice.client.requestActionCatalog(
                from: bob.id,
                queries: [KeepTalkingActionCatalogQuery(actionID: UUID(), kind: .mcpTools)],
                timeout: .seconds(2)
            )
        }
        #expect(!bob.lines.contains { $0.contains("catalog") })

        await alice.stop()
        await bob.stop()
    }

    private static func transactions(_ node: Node) async throws -> [KeepTalkingDirectTransactionDTO] {
        try await KeepTalkingDirectTransactionActuator.directTransactions()(node.store.database)
    }

    private static func eventually(
        within timeout: Duration = .seconds(15),
        _ condition: () async throws -> Bool
    ) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }

        return try await condition()
    }

    @Test("owner devices reconcile their transactions when the link comes up, both ways and across pages")
    func transactionsReconcileOnLink() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let shared = UUID()
        for _ in 0..<100 {
            try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
                .contextMembership(contextID: UUID(), member: true),
                by: alice.id
            )(alice.store.database)
        }
        try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
            .contextName(contextID: shared, name: "Old"),
            by: alice.id
        )(alice.store.database)
        for _ in 0..<2 {
            try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
                .contextMembership(contextID: UUID(), member: true),
                by: bob.id
            )(bob.store.database)
        }
        let renamed = try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
            .contextName(contextID: shared, name: "New"),
            by: bob.id,
            at: .now.addingTimeInterval(60)
        )(bob.store.database)

        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)

        #expect(
            try await Self.eventually {
                let ours = try await Self.transactions(alice)
                let theirs = try await Self.transactions(bob)
                return ours.count == 103 && ours == theirs
            }
        )
        let held = try await Self.transactions(alice)
        #expect(held.first { $0.subject == renamed.subject } == renamed)

        await alice.stop()
        await bob.stop()
    }

    @Test("a published write reaches an owner device only through another owner")
    func transactionsRelay() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let carol = try await Node.started(on: sfu)
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)
        try await bob.trust(carol, as: .owner)
        try await carol.trust(bob, as: .owner)
        #expect(
            try await Self.eventually {
                alice.client.onlineOwners() == [bob.id]
                    && Set(bob.client.onlineOwners()) == [alice.id, carol.id]
            }
        )

        let written = try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
            .contextName(contextID: UUID(), name: "Trip"),
            by: alice.id
        )(alice.store.database)
        alice.client.publishTransactions([written])

        #expect(try await Self.eventually { try await Self.transactions(carol) == [written] })
        let unapplied =
            try await KeepTalkingDirectTransactionActuator
            .unappliedDirectTransactions()(carol.store.database)
        #expect(unapplied == [written])

        await alice.stop()
        await bob.stop()
        await carol.stop()
    }

    private static func primitive(
        _ kind: KeepTalkingPrimitiveActionKind,
        on node: Node
    ) async throws -> KeepTalkingAction {
        try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(name: kind.rawValue, indexDescription: kind.rawValue, action: kind)
            ),
            node: try await KeepTalkingNode.findOrCreate(node.id, on: node.store.database)
        )(node.store.database)
    }

    private static func grant(
        _ action: KeepTalkingAction,
        from host: Node,
        to nodeID: UUID,
        in approving: KeepTalkingNodeRelationApprovingContext
    ) async throws {
        let relation = try #require(
            try await KeepTalkingNodeRelation.strongest(from: host.id, to: nodeID, on: host.store.database)
        )
        try await KeepTalkingNodeRelationActionRelation(
            relation: relation,
            action: action,
            approvingContext: approving
        ).save(on: host.store.database)
    }

    private static func allowed(
        _ action: KeepTalkingAction,
        for node: Node,
        in context: KeepTalkingContext?
    ) async throws -> KeepTalkingActionScope? {
        guard let local = try await KeepTalkingAction.find(try action.requireID(), on: node.store.database)
        else { return nil }

        return try await KeepTalkingActionsActuator.allowedActionScope(
            node: KeepTalkingNode(id: node.id),
            action: local,
            context: context
        )(node.store.database)
    }

    @Test("owner devices describe themselves when the link comes up: grants to the other land, the rest stays in view")
    func ownedStateOnLink() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let carol = UUID()
        try await alice.seed.trust(
            carol,
            remoteKey: .init(),
            relationship: .trustedInAllContext,
            on: alice.store.database,
            keychain: alice.keychain
        )
        try await KeepTalkingNodesActuator.setAlias("Carol", for: .node(carol))(alice.store.database)
        let trip = KeepTalkingContext(id: UUID())
        try await trip.save(on: alice.store.database)
        let open = try await Self.primitive(.openWithURL, on: alice)
        let reading = try await Self.primitive(.addToReadingList, on: alice)
        try await alice.trust(bob, as: .owner)
        try await Self.grant(open, from: alice, to: bob.id, in: .all)
        try await Self.grant(open, from: alice, to: carol, in: .contexts([trip]))
        try await Self.grant(reading, from: alice, to: carol, in: .all)
        try await bob.trust(alice, as: .owner)

        #expect(try await Self.eventually { try await Self.allowed(open, for: bob, in: nil) == .all })
        let view = try #require(bob.client.ownedDeviceStates[alice.id])
        #expect(Set(view.actions.map(\.actionID)) == [try open.requireID(), try reading.requireID()])
        #expect(view.grants.count == 3)
        let carolEntry = try #require(view.trustedNodes.first { $0.nodeID == carol })
        #expect(carolEntry.name == "Carol")
        #expect(carolEntry.relationship == .trustedInAllContext)
        #expect(try await KeepTalkingAction.find(try reading.requireID(), on: bob.store.database) == nil)

        try await Self.grant(reading, from: alice, to: bob.id, in: .contexts([trip]))
        alice.client.localStateChanged()
        #expect(try await Self.eventually { try await Self.allowed(reading, for: bob, in: trip) == .all })
        #expect(try await Self.allowed(reading, for: bob, in: nil) == nil)

        await alice.stop()
        await bob.stop()
    }

    @Test(
        "an owner device grants and revokes the other's action to a node the other trusts, and sees it in the next state"
    )
    func ownedManageGrants() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let carol = UUID()
        try await alice.seed.trust(
            carol,
            remoteKey: .init(),
            relationship: .trustedInAllContext,
            on: alice.store.database,
            keychain: alice.keychain
        )
        let open = try await Self.primitive(.openWithURL, on: alice)
        let openID = try open.requireID()
        let mine = try await Self.primitive(.addToReadingList, on: bob)
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)
        #expect(try await Self.eventually { bob.client.ownedDeviceStates[alice.id] != nil })

        func carolScope() async throws -> KeepTalkingActionScope? {
            try await KeepTalkingActionsActuator.allowedActionScope(
                node: KeepTalkingNode(id: carol),
                action: open,
                context: nil
            )(alice.store.database)
        }
        func carolInView() -> Bool {
            bob.client.ownedDeviceStates[alice.id]?.grants.contains { $0.actionID == openID && $0.nodeID == carol }
                ?? false
        }

        try await bob.client.manage(
            .grant(actionID: openID, nodeID: carol, contextID: nil, permission: nil),
            on: alice.id
        )
        #expect(try await carolScope() == .all)
        #expect(try await Self.eventually { carolInView() })

        let grantID = try #require(
            bob.client.ownedDeviceStates[alice.id]?.grants.first { $0.actionID == openID && $0.nodeID == carol }?
                .grantID
        )
        try await bob.client.manage(.setGrantPermission(grantID: grantID, permission: .verbs([.read])), on: alice.id)
        #expect(try await carolScope() == .verbs([.read]))
        try await bob.client.manage(.revokeGrant(grantID: grantID, contextID: nil), on: alice.id)
        #expect(try await carolScope() == nil)
        #expect(try await Self.eventually { !carolInView() })

        try await bob.client.manage(
            .grant(actionID: openID, nodeID: carol, contextID: nil, permission: nil),
            on: alice.id
        )
        #expect(try await Self.eventually { carolInView() })
        try await bob.client.manage(.revoke(actionID: openID, nodeID: carol, contextID: nil), on: alice.id)
        #expect(try await carolScope() == nil)
        #expect(try await Self.eventually { !carolInView() })

        await #expect(throws: KeepTalkingPeerClientError.self) {
            try await bob.client.manage(
                .grant(actionID: openID, nodeID: UUID(), contextID: nil, permission: nil),
                on: alice.id
            )
        }
        await #expect(throws: KeepTalkingPeerClientError.self) {
            try await bob.client.manage(
                .grant(actionID: try mine.requireID(), nodeID: carol, contextID: nil, permission: nil),
                on: alice.id
            )
        }
        await #expect(throws: KeepTalkingPeerClientError.self) {
            try await bob.client.manage(
                .grant(actionID: openID, nodeID: carol, contextID: nil, permission: nil),
                on: carol
            )
        }

        await alice.stop()
        await bob.stop()
    }

    @Test("a trusted peer that isn't an owner device can't send owned state, and room status skips owner devices")
    func ownedStateStaysOwned() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let carol = try await Node.started(on: sfu)
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)
        try await alice.trust(carol)
        try await carol.trust(alice)
        let open = try await Self.primitive(.openWithURL, on: carol)
        try await Self.grant(open, from: carol, to: alice.id, in: .all)
        #expect(try await Self.eventually { alice.client.onlineOwners() == [bob.id] })
        let forged = try await withKeepTalkingClient(carol.executor.context) { kt in
            try await KeepTalkingNodesActuator.ownedDeviceState(for: alice.id)(kt)
        }
        try carol.client.send(forged, to: alice.id)
        #expect(await alice.lines.waitFor { $0.contains("refused ownedDeviceState") })
        #expect(alice.client.ownedDeviceStates[carol.id] == nil)
        #expect(try await Self.allowed(open, for: alice, in: nil) == nil)

        let current = KeepTalkingContext(id: alice.executor.context.config.contextID)
        try await current.save(on: alice.store.database)
        let statuses = try await KeepTalkingNodesActuator.qualifiedNodeStatuses(
            alice.executor.context,
            in: current,
            from: nil
        )
        #expect(Set(statuses.keys) == [carol.id])

        await alice.stop()
        await bob.stop()
        await carol.stop()
    }

    @Test("a trusted peer that isn't an owner device can't push transactions")
    func nonOwnerCannotPushTransactions() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        try await alice.trust(bob)
        try await bob.trust(alice)
        let forged = KeepTalkingDirectTransactionDTO(
            body: .contextMembership(contextID: UUID(), member: false),
            versionCounter: 1,
            versionWriter: alice.id
        )

        try alice.client.send(KeepTalkingDirectTransactionSyncEnvelope.push([forged]), to: bob.id)
        #expect(await bob.lines.waitFor { $0.contains("refused directTransactionSync") })
        #expect(try await Self.transactions(bob).isEmpty)

        await alice.stop()
        await bob.stop()
    }

    private final class Connections: Sendable {
        private let box = NIOLockedValueBox<[KeepTalkingPeerConnection]>([])

        func append(_ connection: KeepTalkingPeerConnection) {
            box.withLockedValue { $0.append(connection) }
        }

        var all: [KeepTalkingPeerConnection] { box.withLockedValue { $0 } }
    }

    private static func relationship(from node: Node, to other: Node) async throws -> KeepTalkingRelationship? {
        try await KeepTalkingNodeRelation.query(on: node.store.database)
            .filter(\.$from.$id == node.id)
            .filter(\.$to.$id == other.id)
            .first()?
            .relationship
    }

    @Test("an invite made in a conversation connects two strangers, and the direct link carries a catalog round trip")
    func inviteConnectsStrangers() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let aliceSeen = Connections()
        let bobSeen = Connections()
        let aliceSubscription = alice.client.signals.connections.observe { aliceSeen.append($0) }
        let bobSubscription = bob.client.signals.connections.observe { bobSeen.append($0) }
        defer {
            aliceSubscription.cancel()
            bobSubscription.cancel()
        }

        let invite = try await alice.client.createInvite(for: bob.id, scope: .allContexts)
        try await bob.client.acceptInvite(invite, scope: .allContexts)

        #expect(try await Self.relationship(from: alice, to: bob) == .trustedInAllContext)
        #expect(try await Self.relationship(from: bob, to: alice) == .trustedInAllContext)
        #expect(try await Self.eventually { aliceSeen.all.count == 1 && bobSeen.all.count == 1 })
        #expect(
            aliceSeen.all.first
                == KeepTalkingPeerConnection(nodeID: bob.id, inviteID: invite.id, contextID: nil, asInviter: true))
        #expect(
            bobSeen.all.first
                == KeepTalkingPeerConnection(nodeID: alice.id, inviteID: invite.id, contextID: nil, asInviter: false))

        let result = try await alice.client.requestActionCatalog(
            from: bob.id,
            queries: [KeepTalkingActionCatalogQuery(actionID: UUID(), kind: .mcpTools)],
            timeout: .seconds(10)
        )
        #expect(result.targetNodeID == bob.id)

        await alice.stop()
        await bob.stop()
    }

    @Test("an invite connects once; a second use, a tampered secret or the wrong device is refused")
    func inviteIsSingleUse() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let carol = try await Node.started(on: sfu)

        let forBob = try await alice.client.createInvite(for: bob.id, scope: .allContexts)
        await #expect(throws: KeepTalkingPeerClientError.self) {
            try await carol.client.acceptInvite(forBob, scope: .allContexts)
        }
        let tampered = KeepTalkingPeerInvite(
            id: forBob.id,
            inviter: forBob.inviter,
            invitee: forBob.invitee,
            endpointID: forBob.endpointID,
            relayURL: forBob.relayURL,
            addresses: forBob.addresses,
            secret: Data(repeating: 7, count: 32),
            expiresAt: forBob.expiresAt
        )
        await #expect(throws: (any Error).self) {
            try await bob.client.acceptInvite(tampered, scope: .allContexts)
        }
        #expect(try await Self.relationship(from: alice, to: bob) == nil)

        try await bob.client.acceptInvite(forBob, scope: .allContexts)
        await #expect(throws: (any Error).self) {
            try await bob.client.acceptInvite(forBob, scope: .allContexts)
        }

        await alice.stop()
        await bob.stop()
        await carol.stop()
    }

    @Test("a peer invite survives the conversation envelope's encoding")
    func inviteEnvelopeRoundTrip() throws {
        let invite = KeepTalkingPeerInvite(
            id: UUID(),
            inviter: UUID(),
            invitee: UUID(),
            endpointID: Data(repeating: 1, count: 32),
            relayURL: "https://relay.example/",
            addresses: ["127.0.0.1:4433"],
            secret: Data(repeating: 2, count: 32),
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let envelope = KeepTalkingPeerInviteEnvelope(context: UUID(), invite: invite, claimingSlot: UUID())
        let data = try JSONEncoder().encode(KeepTalkingEnvelopePacket(envelope))
        let decoded = try JSONDecoder().decode(KeepTalkingEnvelopePacket.self, from: data).envelope
        #expect(decoded as? KeepTalkingPeerInviteEnvelope == envelope)
        #expect(envelope.targetPeerNodeID == invite.invitee)
        #expect(KeepTalkingEnvelopeKind.peerInvite.directPeerGate == nil)
    }
}
#endif
