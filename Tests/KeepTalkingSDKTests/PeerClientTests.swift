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
        #expect(anyTrusted.admits(.trusted))
        #expect(!anyTrusted.admits(.seen))
        #expect(KeepTalkingDirectPeerGate.ownerOnly.admits(.owner))
        #expect(!KeepTalkingDirectPeerGate.ownerOnly.admits(.trusted))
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
        #expect(KeepTalkingEnvelopeKind.blobTransfer.directPeerGate == .ownerOnly)
        #expect(KeepTalkingEnvelopeKind.blobChunk.directPeerGate == .ownerOnly)
        #expect(KeepTalkingEnvelopeKind.ownedContextJoinRequest.directPeerGate == .ownerOnly)
        #expect(KeepTalkingEnvelopeKind.ownedContextJoinBundle.directPeerGate == .ownerOnly)
        #expect(KeepTalkingEnvelopeKind.directTransactionSync.directPeerGate == .ownerOnly)
        #expect(KeepTalkingEnvelopeKind.ownedDeviceState.directPeerGate == .ownerOnly)
        #expect(KeepTalkingEnvelopeKind.remoteAction.directPeerGate == .ownerOnly)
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
        let incoming = KeepTalkingNodeRelation(fromID: remoteID, toID: localID, relationship: .seen)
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
            trusted, remoteKey: trustedKey, relationship: .trusted,
            on: store.database, keychain: keychain)
        try await seed.trust(
            owner, remoteKey: .init(), relationship: .owner,
            on: store.database, keychain: keychain)
        try await seed.trust(
            UUID(), remoteKey: .init(), relationship: .seen,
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
        #expect(entry.relationship == .trusted)
        #expect(entry.remotePublicKey == Data(trustedKey.publicKey.rawRepresentation))
        #expect(entry.localPrivateKey.publicKey.rawRepresentation == seed.localKey.publicKey.rawRepresentation)
    }

    @Test("revoking demotes the relation to seen and drops the peer from the allowlist")
    func revokeDemotes() async throws {
        let store = try await KeepTalkingInMemoryStore.make()
        let keychain = KeepTalkingInMemoryKeychainStore()
        let seed = Seed(localID: UUID(), localKey: .init())
        let remote = UUID()
        try await seed.trust(
            remote, remoteKey: .init(), relationship: .trusted,
            on: store.database, keychain: keychain)

        try await KeepTalkingNodesActuator.revokeDirectTrust(of: remote, localNodeID: seed.localID)(store.database)
        let relation = try await KeepTalkingNodeRelation.strongest(from: seed.localID, to: remote, on: store.database)
        #expect(relation?.relationship == .seen)
        let entries = try await KeepTalkingNodesActuator.directPeers(
            localNodeID: seed.localID,
            keychain: keychain
        )(store.database)
        #expect(entries.isEmpty)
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

        func waitFor(within timeout: Duration = testPatience, _ match: (String) -> Bool) async -> Bool {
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
            primitiveRegistry: KeepTalkingPrimitiveRegistry? = nil,
            wakeService: KeepTalkingWakeService? = nil
        ) async throws -> Node {
            let seed = Seed(localID: UUID(), localKey: .init())
            let store = try await KeepTalkingInMemoryStore.make()
            let keychain = KeepTalkingInMemoryKeychainStore()
            let identity = KeepTalkingIdentity(
                node: seed.localID,
                localStore: store,
                keychain: keychain,
                primitiveRegistry: primitiveRegistry
            )
            let executor = KeepTalkingClient(
                config: KeepTalkingConfig(node: seed.localID),
                identity: identity,
                wakeService: wakeService
            )
            let client = KeepTalkingPeerClient(
                identity: identity,
                transport: sfu.transport,
                configuration: .init(
                    dialTimeout: .seconds(2),
                    handshakeTimeout: .seconds(5),
                    pairHelloInterval: .milliseconds(200),
                    addressBook: addressBook
                ),
                wakeService: wakeService,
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

        func trust(_ other: Node, as relationship: KeepTalkingRelationship = .trusted) async throws {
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
        }

        func restarted(on sfu: FakePairSFU, addressBook: KeepTalkingIrohDirectAddressBook) async throws -> Node {
            let client = KeepTalkingPeerClient(
                identity: executor.identity,
                transport: sfu.transport,
                configuration: .init(
                    dialTimeout: .seconds(2),
                    handshakeTimeout: .seconds(5),
                    pairHelloInterval: .milliseconds(200),
                    addressBook: addressBook
                ),
                executor: { [executor] _ in executor }
            )
            let subscription = client.signals.log.observe { [lines] in lines.append($0) }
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

        let result = try await withKeepTalkingClient(alice.executor) { kt in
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
        #expect(!result.isError, "\(result.outcome.reason ?? "")")
        #expect(result.content == [.text(text: "opened", annotations: nil, _meta: nil)])
        #expect(result.callerNodeID == alice.id)
        #expect(result.targetNodeID == bob.id)

        await alice.stop()
        await bob.stop()
    }

    @Test("a call is a run on both devices until it ends, and the host can stop it")
    func actionRunsOnBothSides() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(
            on: sfu,
            primitiveRegistry: KeepTalkingPrimitiveRegistry(
                toolParameters: { _ in ["type": AIProxyJSONValue.string("object")] },
                callAction: { _, _, _, _ in
                    try await Task.sleep(for: .seconds(30))
                    return KeepTalkingPrimitiveActionResponse(text: "opened")
                }
            )
        )
        try await alice.trust(bob)
        try await bob.trust(alice)
        let contextID = UUID()
        try await KeepTalkingContext(id: contextID).save(on: alice.store.database)
        try await KeepTalkingContext(id: contextID).save(on: bob.store.database)
        let action = try await Self.primitive(.openWithURL, on: bob)
        let actionID = try action.requireID()
        try await Self.grant(action, from: bob, to: alice.id, in: .all)

        let call = Task {
            try await KeepTalkingActionsActuator.dispatchActionCall(
                actionOwner: bob.id,
                call: KeepTalkingActionCall(action: actionID, arguments: ["url": .string("https://example.com")]),
                context: KeepTalkingContext(id: contextID)
            )(alice.executor)
        }
        let aliceRuns = alice.executor.identity.actionRuns.runs
        let bobRuns = bob.executor.identity.actionRuns.runs
        #expect(try await eventually { aliceRuns.current.count == 1 && bobRuns.current.count == 1 })
        #expect(aliceRuns.current.map(\.call.id) == bobRuns.current.map(\.call.id))
        #expect(bobRuns.current.map(\.state) == [.running])
        #expect(bobRuns.current.map(\.use.callerNodeID) == [alice.id])

        let requestID = try #require(bobRuns.current.first?.call.id)
        KeepTalkingActionsActuator.stopActionRun(requestID)(bob.executor.identity)
        let result = try await call.value
        #expect(result.isError)
        #expect(
            try await eventually {
                aliceRuns.current.map(\.state) == [.finished] && bobRuns.current.map(\.state) == [.finished]
            })
        await alice.stop()
        await bob.stop()
    }

    @Test("owner devices see and stop each other's calls, ended ones too; others see only their own")
    func actionRunsShared() async throws {
        let sfu = FakePairSFU()
        let caller = try await Node.started(on: sfu)
        let phone = try await Node.started(on: sfu)
        let mac = try await Node.started(
            on: sfu,
            primitiveRegistry: KeepTalkingPrimitiveRegistry(
                toolParameters: { _ in ["type": AIProxyJSONValue.string("object")] },
                callAction: { _, _, _, _ in
                    try await Task.sleep(for: .seconds(30))
                    return KeepTalkingPrimitiveActionResponse(text: "opened")
                }
            )
        )
        try await caller.trust(mac)
        try await mac.trust(caller)
        try await phone.trust(mac, as: .owner)
        try await mac.trust(phone, as: .owner)
        #expect(try await eventually { phone.client.ownedDeviceStates[mac.id] != nil })
        let contextID = UUID()
        try await KeepTalkingContext(id: contextID).save(on: caller.store.database)
        try await KeepTalkingContext(id: contextID).save(on: mac.store.database)
        let action = try await Self.primitive(.openWithURL, on: mac)
        let actionID = try action.requireID()
        try await Self.grant(action, from: mac, to: caller.id, in: .all)

        let call = Task {
            try await KeepTalkingActionsActuator.dispatchActionCall(
                actionOwner: mac.id,
                call: KeepTalkingActionCall(action: actionID, arguments: ["url": .string("https://example.com")]),
                context: KeepTalkingContext(id: contextID)
            )(caller.executor)
        }
        let onPhone = phone.client.signals.ownedDeviceActionRuns
        #expect(try await eventually { onPhone.current[mac.id]?.map(\.use.actionID) == [actionID] })
        #expect(caller.client.signals.ownedDeviceActionRuns.current.isEmpty)

        #expect(onPhone.current[mac.id]?.first?.call.parameters == ["url": "https://example.com"])
        let requestID = try #require(onPhone.current[mac.id]?.first?.call.id)
        try await phone.client.mutate(.stopExecution(requestID: requestID), on: mac.id)
        #expect(try await call.value.isError)
        #expect(try await eventually { onPhone.current[mac.id]?.map(\.state) == [.finished] })
        await #expect(throws: (any Error).self) {
            try await caller.client.mutate(.stopExecution(requestID: requestID), on: mac.id)
        }
        await caller.stop()
        await mac.stop()
        phone.client.dropActionRuns(exceptFrom: [])
        #expect(onPhone.current[mac.id]?.map(\.call.id) == [requestID])
        await phone.stop()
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

        let ref = try await withKeepTalkingClient(bob.executor) { kt in
            try await KeepTalkingTransferActuator.sendOneTimeBlob(
                fileURL: source,
                filename: "report.bin",
                mimeType: "application/octet-stream",
                to: alice.id
            )(kt)
        }
        let received = try await withKeepTalkingClient(alice.executor) { kt in
            try await KeepTalkingTransferActuator.materializeOneTimeBlob(
                ref,
                from: bob.id,
                into: directory.appendingPathComponent("alice"),
                timeout: 20
            )(kt)
        }
        #expect(try Data(contentsOf: received) == payload)

        await #expect(throws: KeepTalkingOneTimeBlobError.self) {
            try await withKeepTalkingClient(carol.executor) { kt in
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

        let ref = try await withKeepTalkingClient(bob.executor) { kt in
            try await KeepTalkingTransferActuator.sendOneTimeBlob(
                fileURL: source,
                filename: "notes.bin",
                mimeType: "application/octet-stream",
                to: alice.id
            )(kt)
        }
        let received = try await withKeepTalkingClient(alice.executor) { kt in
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
                return KeepTalkingActionsActuator.actionCallStoppedResult(request)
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
            try await eventually {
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
        #expect(try await eventually { try await Self.holds(fresh, bob) })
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
        #expect(try await eventually { try await Self.name(of: context, on: bob) == "Old" })

        try await Self.change(.name("New"), for: .context(context), on: alice)
        #expect(try await eventually { try await Self.name(of: context, on: bob) == "New" })
        #expect(changes.all.contains(.renamed(context)))

        let leave = try await KeepTalkingContextActuator.recordContextLeave(context, by: alice.id)(alice.store.database)
        alice.client.publishTransactions([leave])
        #expect(try await eventually { !(try await Self.holds(context, bob)) })
        #expect(changes.all.contains(.left(context)))
        #expect(
            try await eventually {
                try await KeepTalkingDirectTransactionActuator.unappliedDirectTransactions()(bob.store.database)
                    .isEmpty
            }
        )

        await alice.stop()
        await bob.stop()
    }

    private static func change(
        _ field: KeepTalkingAliasChange.Field,
        for target: KeepTalkingMappingTarget,
        in scope: UUID? = nil,
        on node: Node
    ) async throws {
        let change = KeepTalkingAliasChange(field, for: target, scopeContextID: scope)
        let transaction = try await KeepTalkingNodesActuator.changeAlias(change, by: node.id)(node.store.database)
        node.client.publishTransactions([try #require(transaction)])
    }

    private static func name(
        _ target: KeepTalkingMappingTarget, in scope: UUID? = nil, on node: Node
    ) async throws -> String? {
        try await KeepTalkingNodesActuator.alias(for: target, scopeContextID: scope)(node.store.database)
    }

    @Test("what one owner device calls people reaches the other: names from before the link, then changes, both ways")
    func aliasesFollowOwner() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let carol = UUID()
        let trip = UUID()
        for node in [alice, bob] {
            try await KeepTalkingNode.findOrCreate(carol, on: node.store.database)
            try await KeepTalkingContext(id: trip).save(on: node.store.database)
        }
        try await KeepTalkingNodesActuator.setAlias("Carol", for: .node(carol))(alice.store.database)
        await alice.client.seedTransactions()

        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)
        #expect(try await eventually { try await Self.name(.node(carol), on: bob) == "Carol" })

        let fox = KeepTalkingMappingAppearance(
            icon: [.init(.emoji(value: "🦊"))], avatar: .init(blobID: "a-photo-alice-chose"))
        try await Self.change(.name("Guide"), for: .node(carol), in: trip, on: alice)
        try await Self.change(.appearance(fox), for: .node(carol), on: alice)
        #expect(
            try await eventually {
                let scoped = try await Self.name(.node(carol), in: trip, on: bob)
                let look = try await KeepTalkingNodesActuator.appearance(for: .node(carol))(bob.store.database)
                return scoped == "Guide" && look == fox
            }
        )
        #expect(try await Self.name(.node(carol), on: bob) == "Carol")
        let missing = try await withKeepTalkingClient(bob.executor) { kt in
            try await KeepTalkingNodesActuator.missingAvatarBlobIDs()(kt)
        }
        #expect(missing == ["a-photo-alice-chose"])

        try await Self.change(.name("Caz"), for: .node(carol), on: bob)
        #expect(try await eventually { try await Self.name(.node(carol), on: alice) == "Caz" })
        try await Self.change(.name(nil), for: .node(carol), on: alice)
        #expect(try await eventually { try await Self.name(.node(carol), on: bob) == nil })

        await alice.stop()
        await bob.stop()
    }

    private static func photo(_ seed: UInt8, on node: Node) async throws -> String {
        try await KeepTalkingTransferActuator.storeBlob(
            Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) &+ seed }),
            mimeType: "image/png",
            pathExtension: "png",
            blobStore: node.executor.blobStore
        )(node.store.database)
    }

    private static func holds(_ blobID: String, _ node: Node) async throws -> Bool {
        try await withKeepTalkingClient(node.executor) { kt in
            try await KeepTalkingTransferActuator.isBlobReady(blobID: blobID)(kt)
        }
    }

    private static func look(_ blobID: String) -> KeepTalkingAliasChange.Field {
        .appearance(KeepTalkingMappingAppearance(avatar: .init(blobID: blobID)))
    }

    @Test(
        "an alias's image reaches the other owner device with no conversation between them, peer to peer or relayed",
        arguments: [true, false])
    func aliasImageFollowsOwner(peerToPeer: Bool) async throws {
        let sfu = FakePairSFU()
        let addresses = peerToPeer ? KeepTalkingIrohDirectAddressBook() : nil
        let alice = try await Node.started(on: sfu, addressBook: addresses)
        let bob = try await Node.started(on: sfu, addressBook: addresses)
        let carol = UUID()
        for node in [alice, bob] { try await KeepTalkingNode.findOrCreate(carol, on: node.store.database) }
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)

        let first = try await Self.photo(1, on: alice)
        try await Self.change(Self.look(first), for: .node(carol), on: alice)
        #expect(try await eventually { try await Self.holds(first, bob) })

        let own = try await Self.photo(2, on: alice)
        try await KeepTalkingNodesActuator.setAppearance(
            KeepTalkingMappingAppearance(avatar: .init(blobID: own)), for: .node(alice.id))(alice.store.database)
        alice.client.localStateChanged()
        #expect(try await eventually { try await Self.holds(own, bob) })

        let pruned = try await KeepTalkingTransferActuator.pruneAllStrayBlobs(blobStore: bob.executor.blobStore)(
            bob.store.database)
        #expect(pruned.isEmpty)

        await alice.stop()
        await bob.stop()
    }

    @Test("an alias's image its holder couldn't send yet is asked for again at the next link")
    func aliasImageIsAskedForAgain() async throws {
        let sfu = FakePairSFU()
        let addresses = KeepTalkingIrohDirectAddressBook()
        let alice = try await Node.started(on: sfu, addressBook: addresses)
        let bob = try await Node.started(on: sfu, addressBook: addresses)
        let carol = UUID()
        for node in [alice, bob] { try await KeepTalkingNode.findOrCreate(carol, on: node.store.database) }
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)

        let blobID = try await Self.photo(3, on: alice)
        try await KeepTalkingBlobRecord.find(blobID, on: alice.store.database)?.delete(on: alice.store.database)
        try await Self.change(Self.look(blobID), for: .node(carol), on: alice)
        #expect(
            try await eventually {
                try await KeepTalkingNodesActuator.appearance(for: .node(carol))(bob.store.database) != nil
            }
        )
        #expect(try await !Self.holds(blobID, bob))

        await bob.stop()
        _ = try await Self.photo(3, on: alice)
        let back = try await bob.restarted(on: sfu, addressBook: addresses)
        #expect(try await eventually { try await Self.holds(blobID, back) })

        await alice.stop()
        await back.stop()
    }

    @Test("a device keeps only what something on it claims, whatever the other one offers")
    func unclaimedBlobsArePruned() async throws {
        let sfu = FakePairSFU()
        let addresses = KeepTalkingIrohDirectAddressBook()
        let alice = try await Node.started(on: sfu, addressBook: addresses)
        let bob = try await Node.started(on: sfu, addressBook: addresses)
        let carol = UUID()
        for node in [alice, bob] { try await KeepTalkingNode.findOrCreate(carol, on: node.store.database) }
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)

        let stray = try await Self.photo(4, on: alice)
        try alice.client.send(
            KeepTalkingBlobTransferEnvelope(
                context: KeepTalkingPeerClient.noContext, sender: alice.id, recipient: bob.id,
                step: .offer([.init(item: .attachment(blobID: stray), byteCount: 300_000)])))
        let first = try await Self.photo(5, on: alice)
        try await Self.change(Self.look(first), for: .node(carol), on: alice)
        #expect(try await eventually { try await Self.holds(first, bob) })
        #expect(
            try await eventually { try await KeepTalkingBlobRecord.find(stray, on: bob.store.database) == nil })

        let second = try await Self.photo(6, on: alice)
        try await Self.change(Self.look(second), for: .node(carol), on: alice)
        #expect(try await eventually { try await Self.holds(second, bob) })
        #expect(
            try await eventually { try await KeepTalkingBlobRecord.find(first, on: bob.store.database) == nil })

        let late = try await Self.photo(7, on: bob)
        bob.client.blobArrived(late, in: bob.client.contextID)
        bob.client.blobArrived(second, in: bob.client.contextID)
        #expect(
            try await eventually { try await KeepTalkingBlobRecord.find(late, on: bob.store.database) == nil })
        #expect(try await Self.holds(second, bob))

        await alice.stop()
        await bob.stop()
    }

    @Test("blobs are refused to a trusted person, and from a device naming another sender")
    func blobsStayAmongOwners() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        try await alice.trust(bob)
        try await bob.trust(alice)
        func wanted(of node: Node, by sender: UUID) -> KeepTalkingBlobTransferEnvelope {
            .init(
                context: KeepTalkingPeerClient.noContext, sender: sender, recipient: node.id,
                step: .wanted([.attachment(blobID: "a-photo")]))
        }

        try alice.client.send(wanted(of: bob, by: alice.id))
        #expect(await bob.lines.waitFor { $0.contains("refused blobTransfer") && $0.contains("relationship") })

        await alice.stop()
        await bob.stop()

        let mac = try await Node.started(on: sfu)
        let phone = try await Node.started(on: sfu)
        try await mac.trust(phone, as: .owner)
        try await phone.trust(mac, as: .owner)
        try mac.client.send(wanted(of: phone, by: UUID()))
        #expect(await phone.lines.waitFor { $0.contains("refused blob transfer") && $0.contains("mismatched") })
        await mac.stop()
        await phone.stop()
    }

    @Test(
        "a named person the other owner device hasn't met is added there as seen; names in a conversation wait for it")
    func aliasIntroducesPeople() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let carol = UUID()
        let dave = UUID()
        let trip = UUID()
        for person in [carol, dave] { try await KeepTalkingNode.findOrCreate(person, on: alice.store.database) }
        try await KeepTalkingContext(id: trip).save(on: alice.store.database)
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)

        try await Self.change(.name("Carol"), for: .node(carol), on: alice)
        #expect(try await eventually { try await Self.name(.node(carol), on: bob) == "Carol" })
        let relations = try await KeepTalkingNodeRelation.rows(from: bob.id, to: carol, on: bob.store.database)
        #expect(relations.map(\.relationship) == [.seen])
        let added = try #require(try await KeepTalkingNode.find(carol, on: bob.store.database))
        #expect(added.lastSeenAt < Date(timeIntervalSince1970: 0))
        #expect(!bob.client.onlineOwners().contains(carol))

        try await Self.change(.name("Guide"), for: .node(dave), in: trip, on: alice)
        #expect(try await eventually { try await Self.transactions(bob).count == 2 })
        #expect(try await KeepTalkingNode.find(dave, on: bob.store.database) == nil)
        try await KeepTalkingContext(id: trip).save(on: bob.store.database)
        #expect(try await eventually { try await Self.name(.node(dave), in: trip, on: bob) == "Guide" })

        await alice.stop()
        await bob.stop()
    }

    @Test("what an owner device calls another reaches a third, and never becomes the other's own name")
    func aliasLeavesOwnNameAlone() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let carol = try await Node.started(on: sfu)
        try await KeepTalkingNode.findOrCreate(bob.id, on: carol.store.database)
        for (one, other) in [(alice, bob), (bob, alice), (alice, carol), (carol, alice)] {
            try await one.trust(other, as: .owner)
        }
        #expect(try await eventually { Set(alice.client.onlineOwners()) == [bob.id, carol.id] })
        try await Self.change(.name("Old Mac"), for: .node(bob.id), on: alice)
        #expect(try await eventually { try await Self.name(.node(bob.id), on: carol) == "Old Mac" })
        #expect(try await eventually { try await Self.transactions(bob).count == 1 })
        #expect(
            try await eventually {
                try await KeepTalkingDirectTransactionActuator.unappliedDirectTransactions()(bob.store.database)
                    .isEmpty
            }
        )
        #expect(try await Self.name(.node(bob.id), on: bob) == nil)

        await alice.stop()
        await bob.stop()
        await carol.stop()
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
        try await bob.trust(alice, as: .seen)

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
            try await eventually {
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
            try await eventually {
                alice.client.onlineOwners() == [bob.id]
                    && Set(bob.client.onlineOwners()) == [alice.id, carol.id]
            }
        )

        let written = try await KeepTalkingDirectTransactionActuator.writeDirectTransaction(
            .contextName(contextID: UUID(), name: "Trip"),
            by: alice.id
        )(alice.store.database)
        alice.client.publishTransactions([written])

        #expect(try await eventually { try await Self.transactions(carol) == [written] })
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
            relationship: .trusted,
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

        #expect(try await eventually { try await Self.allowed(open, for: bob, in: nil) == .all })
        let view = try #require(bob.client.ownedDeviceStates[alice.id])
        #expect(Set(view.actions.map(\.actionID)) == [try open.requireID(), try reading.requireID()])
        #expect(view.grants.count == 3)
        let carolEntry = try #require(view.trustedNodes.first { $0.nodeID == carol })
        #expect(carolEntry.name == "Carol")
        #expect(carolEntry.relationship == .trusted)
        #expect(try await KeepTalkingAction.find(try reading.requireID(), on: bob.store.database) == nil)

        try await Self.grant(reading, from: alice, to: bob.id, in: .contexts([trip]))
        alice.client.localStateChanged()
        #expect(try await eventually { try await Self.allowed(reading, for: bob, in: trip) == .all })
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
            relationship: .trusted,
            on: alice.store.database,
            keychain: alice.keychain
        )
        let open = try await Self.primitive(.openWithURL, on: alice)
        let openID = try open.requireID()
        let mine = try await Self.primitive(.addToReadingList, on: bob)
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)
        #expect(try await eventually { bob.client.ownedDeviceStates[alice.id] != nil })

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

        try await bob.client.mutate(
            .grant(actionID: openID, nodeID: carol, contextID: nil, permission: nil),
            on: alice.id
        )
        #expect(try await carolScope() == .all)
        #expect(try await eventually { carolInView() })

        let grantID = try #require(
            bob.client.ownedDeviceStates[alice.id]?.grants.first { $0.actionID == openID && $0.nodeID == carol }?
                .grantID
        )
        let announced = SignalRecorder<String>()
        alice.client.identity.localNodeChanges.observe { announced.record($0) }
        try await bob.client.mutate(.setGrantPermission(grantID: grantID, permission: .verbs([.read])), on: alice.id)
        #expect(announced.snapshot.contains { $0.contains("update_grant_permission") })
        #expect(try await carolScope() == .verbs([.read]))
        try await bob.client.mutate(.revokeGrant(grantID: grantID, contextID: nil), on: alice.id)
        #expect(try await carolScope() == nil)
        #expect(try await eventually { !carolInView() })

        try await bob.client.mutate(
            .grant(actionID: openID, nodeID: carol, contextID: nil, permission: nil),
            on: alice.id
        )
        #expect(try await eventually { carolInView() })
        try await bob.client.mutate(.revoke(actionID: openID, nodeID: carol, contextID: nil), on: alice.id)
        #expect(try await carolScope() == nil)
        #expect(try await eventually { !carolInView() })

        await #expect(throws: KeepTalkingPeerClientError.self) {
            try await bob.client.mutate(
                .grant(actionID: openID, nodeID: UUID(), contextID: nil, permission: nil),
                on: alice.id
            )
        }
        await #expect(throws: KeepTalkingPeerClientError.self) {
            try await bob.client.mutate(
                .grant(actionID: try mine.requireID(), nodeID: carol, contextID: nil, permission: nil),
                on: alice.id
            )
        }
        await #expect(throws: KeepTalkingPeerClientError.self) {
            try await bob.client.mutate(
                .grant(actionID: openID, nodeID: carol, contextID: nil, permission: nil),
                on: carol
            )
        }

        await alice.stop()
        await bob.stop()
    }

    @Test("an owner device turns the other's action off and on and makes it ask first; nobody else can")
    func ownedManageActionSettings() async throws {
        let sfu = FakePairSFU()
        let mac = try await Node.started(on: sfu)
        let phone = try await Node.started(on: sfu)
        let friend = try await Node.started(on: sfu)
        let action = try await Self.primitive(.openWithURL, on: mac)
        let actionID = try action.requireID()
        try await mac.trust(phone, as: .owner)
        try await phone.trust(mac, as: .owner)
        try await mac.trust(friend)
        try await friend.trust(mac)
        #expect(try await eventually { phone.client.ownedDeviceStates[mac.id] != nil })

        let changed = SignalRecorder<UUID>()
        mac.client.signals.hostedActionChanges.observe { changed.record($0) }
        func stored() async throws -> KeepTalkingAction {
            try #require(try await KeepTalkingAction.find(actionID, on: mac.store.database))
        }
        func advertised() -> KeepTalkingAdvertisedAction? {
            phone.client.ownedDeviceStates[mac.id]?.actions.first { $0.actionID == actionID }
        }

        try await phone.client.mutate(.setDisabled(actionID: actionID, disabled: true), on: mac.id)
        #expect(try await stored().disabled == true)
        #expect(try await eventually { advertised()?.availability == .disabled })
        try await phone.client.mutate(.setDisabled(actionID: actionID, disabled: false), on: mac.id)
        #expect(try await stored().disabled == false)
        #expect(try await eventually { advertised()?.availability == .notApplicable })

        try await phone.client.mutate(.setBlockingAuthorisation(actionID: actionID, blocking: true), on: mac.id)
        #expect(try await stored().blockingAuthorisation == true)
        #expect(try await eventually { advertised()?.blockingAuthorisation == true })
        #expect(changed.snapshot == [actionID, actionID, actionID])

        let required = KeepTalkingActionsActuator.requiresBlockingAuthorisation
        #expect(phone.client.ownedDeviceStates[mac.id]?.requiresBlockingAuthorisation == required)
        if required {
            await #expect(throws: KeepTalkingPeerClientError.self) {
                try await phone.client.mutate(
                    .setBlockingAuthorisation(actionID: actionID, blocking: false), on: mac.id)
            }
        } else {
            try await phone.client.mutate(.setBlockingAuthorisation(actionID: actionID, blocking: false), on: mac.id)
        }
        #expect(try await stored().blockingAuthorisation == required)

        await #expect(throws: KeepTalkingPeerClientError.self) {
            try await friend.client.mutate(.setDisabled(actionID: actionID, disabled: true), on: mac.id)
        }
        await #expect(throws: KeepTalkingPeerClientError.self) {
            try await phone.client.mutate(.setDisabled(actionID: UUID(), disabled: true), on: mac.id)
        }
        #expect(try await stored().disabled == false)

        await mac.stop()
        await phone.stop()
        await friend.stop()
    }

    @Test("an owner device approves a card on the host over the link, sees its parameters, and hears it settle")
    func ownedApprovalAnswered() async throws {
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
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)
        let contextID = UUID()
        try await KeepTalkingContext(id: contextID).save(on: alice.store.database)
        try await KeepTalkingContext(id: contextID).save(on: bob.store.database)
        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(name: "open-with-url", indexDescription: "Open a URL", action: .openWithURL)
            ),
            blockingAuthorisation: true,
            node: try await KeepTalkingNode.findOrCreate(bob.id, on: bob.store.database)
        )(bob.store.database)
        try await Self.grant(action, from: bob, to: alice.id, in: .contexts([KeepTalkingContext(id: contextID)]))
        #expect(try await eventually { alice.client.isLinked(to: bob.id) })

        let settlements = NIOLockedValueBox<[KeepTalkingApprovalSettlement]>([])
        let watching = alice.client.signals.approvalSettlements.observe { settlement in
            settlements.withLockedValue { $0.append(settlement) }
        }
        defer { _ = watching }

        let call = Task {
            try await withKeepTalkingClient(alice.executor) { kt in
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
        }

        var cardID: UUID?
        #expect(
            try await eventually {
                cardID = try await KeepTalkingContextMessage.query(on: bob.store.database).all().first {
                    if case .agentTurnContinuation(_, _, bob.id, _, _, .pending) = $0.type { return true }
                    return false
                }?.id
                return cardID != nil
            }
        )
        let card = try #require(cardID)

        let posted = try #require(try await KeepTalkingContextMessage.find(card, on: bob.store.database))
        let replica = KeepTalkingContextMessage(
            id: card, context: KeepTalkingContext(id: contextID), sender: posted.sender, content: posted.content,
            type: posted.type)
        try await replica.create(on: alice.store.database)
        let parameters = try await alice.client.approvalParameters(card: card, contextID: contextID, on: bob.id)
        #expect(parameters["url"] == "https://example.com")
        #expect(
            try await KeepTalkingCallParameters.find(card, on: alice.store.database)?.parameters == parameters)
        #expect(try await KeepTalkingCallParameters.find(card, on: bob.store.database)?.parameters == parameters)

        try await alice.client.mutate(
            .answerApproval(card: card, contextID: contextID, answer: .approveStep), on: bob.id)
        let result = try await call.value
        #expect(!result.isError, "\(result.outcome.reason ?? "")")
        #expect(result.content == [.text(text: "opened", annotations: nil, _meta: nil)])

        #expect(try await eventually { !settlements.withLockedValue { $0 }.isEmpty })
        let settled = try #require(settlements.withLockedValue { $0 }.first)
        #expect(settled.card == card)
        #expect(settled.hostNodeID == bob.id)
        #expect(settled.state == .fulfilled)
        #expect(settled.decidedBy == alice.id)

        try await alice.client.mutate(
            .answerApproval(card: card, contextID: contextID, answer: .approveStep), on: bob.id)
        await #expect(throws: KeepTalkingPeerClientError.self) {
            try await alice.client.mutate(.answerApproval(card: card, contextID: contextID, answer: .deny), on: bob.id)
        }

        await alice.stop()
        await bob.stop()
    }

    @Test(
        "the host pushes its card's ask to every owner device, settles linked ones over the link, and withdraws every push"
    )
    func ownedApprovalPushes() async throws {
        let sfu = FakePairSFU()
        let addresses = KeepTalkingIrohDirectAddressBook()
        let wake = FakeWakeServer()
        let alice = try await Node.started(on: sfu, addressBook: addresses)
        let carol = try await Node.started(on: sfu, addressBook: addresses)
        let bob = try await Node.started(
            on: sfu,
            addressBook: addresses,
            primitiveRegistry: KeepTalkingPrimitiveRegistry(
                toolParameters: { _ in ["type": AIProxyJSONValue.string("object")] },
                callAction: { _, _, _, _ in KeepTalkingPrimitiveActionResponse(text: "opened") }
            ),
            wakeService: wake.service
        )
        for (a, b) in [(alice, bob), (bob, alice), (carol, bob), (bob, carol)] {
            try await a.trust(b, as: .owner)
        }
        func handles(_ name: String) -> [KeepTalkingPushWakeHandle] {
            [
                KeepTalkingPushWakeHandle(
                    id: UUID(),
                    purpose: .actionAuthorisation,
                    opaqueValue: "apns:" + Data("\(name)-ask".utf8).base64EncodedString()
                ),
                KeepTalkingPushWakeHandle(
                    id: UUID(),
                    purpose: .contextMessage,
                    opaqueValue: "apns:" + Data("\(name)-settle".utf8).base64EncodedString()
                ),
            ]
        }
        alice.client.setDeviceWakeHandles(handles("alice"))
        carol.client.setDeviceWakeHandles(handles("carol"))
        #expect(
            try await eventually {
                bob.client.ownedDeviceStates[alice.id]?.deviceWakeHandles?.count == 2
                    && bob.client.ownedDeviceStates[carol.id]?.deviceWakeHandles?.count == 2
            }
        )

        let contextID = UUID()
        for node in [alice, bob, carol] {
            try await KeepTalkingContext(id: contextID).save(on: node.store.database)
        }
        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(name: "open-with-url", indexDescription: "Open a URL", action: .openWithURL)
            ),
            blockingAuthorisation: true,
            node: try await KeepTalkingNode.findOrCreate(bob.id, on: bob.store.database)
        )(bob.store.database)
        try await Self.grant(action, from: bob, to: alice.id, in: .contexts([KeepTalkingContext(id: contextID)]))

        let settlements = NIOLockedValueBox<[UUID: KeepTalkingApprovalSettlement]>([:])
        let watchers = [alice, carol].map { node in
            node.client.signals.approvalSettlements.observe { settlement in
                settlements.withLockedValue { $0[node.id] = settlement }
            }
        }
        defer { _ = watchers }

        let call = Task {
            try await withKeepTalkingClient(alice.executor) { kt in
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
        }

        #expect(try await eventually { await wake.sent.filter { $0.kind == .action }.count == 2 })
        let asks = await wake.sent.filter { $0.kind == .action }
        #expect(Set(asks.map(\.handle)) == [Data("alice-ask".utf8), Data("carol-ask".utf8)])
        let toAlice = try #require(asks.first { $0.handle == Data("alice-ask".utf8) })
        let sealed = try JSONDecoder().decode(KeepTalkingAsymmetricCipherEnvelope.self, from: toAlice.payload)
        let ask = try await KeepTalkingTransferActuator.decryptPushWakeApprovalAsk(
            sealed,
            localNodeID: alice.id,
            keychain: alice.keychain
        )(alice.store.database)
        #expect(ask.hostNodeID == bob.id)
        #expect(ask.callerNodeID == alice.id)
        #expect(ask.contextID == contextID)
        #expect(ask.parameters["url"] == "https://example.com")
        let text = try await KeepTalkingPushWakeActionResolver.resolveApproval(ask, on: alice.store.database)
        #expect(text.contextID == contextID)
        #expect(text.body.contains("url: https://example.com"))
        let target = KeepTalkingApprovalTarget(card: ask.card, contextID: contextID, hostNodeID: bob.id)
        #expect(KeepTalkingApprovalTarget(userInfo: target.userInfo) == target)

        try await carol.client.mutate(
            .answerApproval(card: ask.card, contextID: contextID, answer: .approveStep), on: bob.id)
        let result = try await call.value
        #expect(!result.isError, "\(result.outcome.reason ?? "")")

        #expect(try await eventually { settlements.withLockedValue { $0.count } == 2 })
        #expect(
            settlements.withLockedValue { $0.values.allSatisfy { $0.decidedBy == carol.id && $0.state == .fulfilled } })
        #expect(
            try await eventually {
                Set(await wake.sent.filter { $0.kind == .revocation }.map(\.handle))
                    == [Data("alice-settle".utf8), Data("carol-settle".utf8)]
            }
        )

        await alice.stop()
        await bob.stop()
        await carol.stop()
    }

    @Test("an owner device that went offline gets the settle as a sealed withdrawal push")
    func ownedApprovalWithdrawnByPush() async throws {
        let sfu = FakePairSFU()
        let addresses = KeepTalkingIrohDirectAddressBook()
        let wake = FakeWakeServer()
        let alice = try await Node.started(on: sfu, addressBook: addresses)
        let carol = try await Node.started(on: sfu, addressBook: addresses)
        let bob = try await Node.started(
            on: sfu,
            addressBook: addresses,
            primitiveRegistry: KeepTalkingPrimitiveRegistry(
                toolParameters: { _ in ["type": AIProxyJSONValue.string("object")] },
                callAction: { _, _, _, _ in KeepTalkingPrimitiveActionResponse(text: "opened") }
            ),
            wakeService: wake.service
        )
        for (a, b) in [(alice, bob), (bob, alice), (carol, bob), (bob, carol)] {
            try await a.trust(b, as: .owner)
        }
        carol.client.setDeviceWakeHandles([
            KeepTalkingPushWakeHandle(
                id: UUID(),
                purpose: .actionAuthorisation,
                opaqueValue: "apns:" + Data("carol-ask".utf8).base64EncodedString()
            ),
            KeepTalkingPushWakeHandle(
                id: UUID(),
                purpose: .contextMessage,
                opaqueValue: "apns:" + Data("carol-settle".utf8).base64EncodedString()
            ),
        ])
        #expect(try await eventually { bob.client.ownedDeviceStates[carol.id]?.deviceWakeHandles?.count == 2 })
        await carol.client.stop()

        let contextID = UUID()
        for node in [alice, bob, carol] {
            try await KeepTalkingContext(id: contextID).save(on: node.store.database)
        }
        let action = try await KeepTalkingActionsActuator.registerAction(
            payload: .primitive(
                KeepTalkingPrimitiveBundle(name: "open-with-url", indexDescription: "Open a URL", action: .openWithURL)
            ),
            blockingAuthorisation: true,
            node: try await KeepTalkingNode.findOrCreate(bob.id, on: bob.store.database)
        )(bob.store.database)
        try await Self.grant(action, from: bob, to: alice.id, in: .contexts([KeepTalkingContext(id: contextID)]))

        let call = Task {
            try await withKeepTalkingClient(alice.executor) { kt in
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
        }
        var cardID: UUID?
        #expect(
            try await eventually {
                cardID = try await KeepTalkingContextMessage.query(on: bob.store.database).all().first {
                    if case .agentTurnContinuation(_, _, bob.id, _, _, .pending) = $0.type { return true }
                    return false
                }?.id
                return cardID != nil
            }
        )
        let card = try #require(cardID)
        try await alice.client.mutate(.answerApproval(card: card, contextID: contextID, answer: .deny), on: bob.id)
        let result = try await call.value
        #expect(result.isError)

        #expect(try await eventually { await wake.sent.contains { $0.kind == .revocation } })
        let withdrawal = try #require(await wake.sent.first { $0.kind == .revocation })
        #expect(withdrawal.handle == Data("carol-settle".utf8))
        let sealed = try JSONDecoder().decode(KeepTalkingAsymmetricCipherEnvelope.self, from: withdrawal.payload)
        let settlement = try await KeepTalkingTransferActuator.decryptPushWakeApprovalSettlement(
            sealed,
            localNodeID: carol.id,
            keychain: carol.keychain
        )(carol.store.database)
        #expect(settlement.card == card)
        #expect(settlement.state == .rejected)
        #expect(settlement.decidedBy == alice.id)
        #expect(
            KeepTalkingAsymmetricCipherEnvelope.decodePushWakeRevocationEnvelope(
                from: ["kt_context_revoke": String(decoding: withdrawal.payload, as: UTF8.self)]
            )?.ciphertext == sealed.ciphertext
        )

        await alice.stop()
        await bob.stop()
    }

    @Test("the caller hears that its card was approved before the action has run")
    func approvalReachesTheCallerFirst() async throws {
        let sfu = FakePairSFU()
        let gate = TestGate()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(
            on: sfu,
            primitiveRegistry: KeepTalkingPrimitiveRegistry(
                toolParameters: { _ in ["type": AIProxyJSONValue.string("object")] },
                callAction: { _, _, _, _ in
                    await gate.wait()
                    return KeepTalkingPrimitiveActionResponse(text: "opened")
                }
            )
        )
        try await alice.trust(bob)
        try await bob.trust(alice)
        let contextID = UUID()
        try await KeepTalkingContext(id: contextID).save(on: alice.store.database)
        let context = KeepTalkingContext(id: contextID)
        try await context.save(on: bob.store.database)
        let action = try await Self.primitive(.openWithURL, on: bob)
        try await Self.grant(action, from: bob, to: alice.id, in: .all)

        let request = KeepTalkingActionCallRequest(
            contextID: contextID,
            callerNodeID: alice.id,
            targetNodeID: bob.id,
            call: KeepTalkingActionCall(
                action: try action.requireID(), arguments: ["url": .string("https://example.com")])
        )
        let sealed = try await KeepTalkingCryptoActuator.encryptActionCallRequestEnvelope(request)(alice.executor)
        let card = KeepTalkingContextMessage(
            context: context,
            sender: .node(node: alice.id),
            content: "open",
            type: .agentTurnContinuation(
                toolCallID: request.id.uuidString.lowercased(),
                actionID: request.call.action,
                targetNodeID: bob.id,
                kind: "open",
                encryptedPayload: sealed.ciphertext,
                state: .pending
            ),
            agentTurnID: UUID()
        )
        try await card.create(on: bob.store.database)
        let cardID = try card.requireID()

        let room = FakeMultiplexer()
        let host = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: bob.id),
            identity: bob.executor.identity
        )
        try await host.activate(on: room)
        let answering = Task {
            try await KeepTalkingActionsActuator.answerApprovalCard(cardID, with: .approveStep)(host)
        }
        let approved = try await eventually {
            room.current?.envelopes.contains { envelope in
                guard let message = envelope as? KeepTalkingContextMessage, message.id == cardID,
                    case .agentTurnContinuation(_, _, _, _, _, .fulfilled) = message.type
                else { return false }
                return true
            } == true
        }
        #expect(approved)
        await gate.open()
        try await answering.value
        host.deactivate()
        await host.awaitStartupWork()
        await alice.stop()
        await bob.stop()
    }

    @Test(
        "a wake carries its card to an offline host, which keeps it only for a caller it granted",
        arguments: [true, false])
    func wakeCarriesItsCard(granted: Bool) async throws {
        let sfu = FakePairSFU()
        let wake = FakeWakeServer()
        let alice = try await Node.started(on: sfu, wakeService: wake.service)
        let bob = try await Node.started(on: sfu)
        try await alice.trust(bob)
        try await bob.trust(alice)
        let contextID = UUID()
        let context = KeepTalkingContext(id: contextID)
        try await context.save(on: alice.store.database)
        try await KeepTalkingContext(id: contextID).save(on: bob.store.database)
        let action = try await Self.primitive(.openWithURL, on: bob)
        let actionID = try action.requireID()
        if granted { try await Self.grant(action, from: bob, to: alice.id, in: .all) }

        let known = KeepTalkingAction(payload: action.payload, remoteAuthorisable: true, blockingAuthorisation: true)
        known.id = actionID
        known.$node.id = bob.id
        known.descriptor = action.descriptor
        try await known.save(on: alice.store.database)
        let back = try KeepTalkingNodeRelation(
            from: try await KeepTalkingNode.findOrCreate(bob.id, on: alice.store.database),
            to: try await KeepTalkingNode.findOrCreate(alice.id, on: alice.store.database),
            relationship: .trusted
        )
        try await back.save(on: alice.store.database)
        let received = try KeepTalkingNodeRelationActionRelation(
            relation: back,
            action: known,
            approvingContext: .all
        )
        received.wakeHandles = [
            KeepTalkingPushWakeHandle(
                id: UUID(),
                purpose: .actionAuthorisation,
                actionID: actionID,
                opaqueValue: "apns:" + Data("bob-wake".utf8).base64EncodedString()
            )
        ]
        try await received.save(on: alice.store.database)

        let request = KeepTalkingActionCallRequest(
            contextID: contextID,
            callerNodeID: alice.id,
            targetNodeID: bob.id,
            call: KeepTalkingActionCall(action: actionID, arguments: ["url": .string("https://example.com")])
        )
        let card = try await withKeepTalkingClient(alice.executor) { kt in
            let sealed = try await KeepTalkingCryptoActuator.encryptActionCallRequestEnvelope(request)(kt)
            let card = KeepTalkingContextMessage(
                context: context,
                sender: .node(node: alice.id),
                content: "open-url-in-browser",
                type: .agentTurnContinuation(
                    toolCallID: request.id.uuidString.lowercased(),
                    actionID: actionID,
                    targetNodeID: bob.id,
                    kind: "open-url-in-browser",
                    encryptedPayload: sealed.ciphertext,
                    state: .pending
                ),
                agentTurnID: UUID()
            )
            await KeepTalkingTransferActuator.wakeHost(bob.id, for: card, actionID: actionID)(kt)
            return card
        }

        let sent = try #require(await wake.sent.first)
        #expect(sent.kind == .action)
        #expect(sent.handle == Data("bob-wake".utf8))
        #expect(sent.payload.count <= 4096 - 256)
        let envelope = try JSONDecoder().decode(KeepTalkingAsymmetricCipherEnvelope.self, from: sent.payload)
        let arrived = try await KeepTalkingTransferActuator.receiveActionWake(
            envelope,
            localNodeID: bob.id,
            keychain: bob.keychain
        )(bob.store.database)
        #expect(arrived.cardID == card.id)
        #expect(arrived.card != nil)
        let stored = try await KeepTalkingContextMessage.find(card.id, on: bob.store.database)
        #expect((stored != nil) == granted)
        if let stored {
            #expect(
                KeepTalkingApprovalTarget(card: stored)
                    == KeepTalkingApprovalTarget(card: arrived.cardID, contextID: contextID, hostNodeID: bob.id)
            )
        }

        let text = try #require(
            try await KeepTalkingPushWakeActionResolver.resolveNotification(
                arrived,
                localNodeID: bob.id,
                on: bob.store.database,
                keychain: bob.keychain
            )
        )
        #expect(text.body.contains("url: https://example.com"))
        await #expect(throws: (any Error).self) {
            try await KeepTalkingTransferActuator.decryptPushWakeApprovalAsk(
                envelope,
                localNodeID: bob.id,
                keychain: bob.keychain
            )(bob.store.database)
        }

        await alice.stop()
        await bob.stop()
    }

    @Test("an answer reaches a host that came back behind a stale link")
    func ownedApprovalAfterHostRestart() async throws {
        let sfu = FakePairSFU()
        let addresses = KeepTalkingIrohDirectAddressBook()
        let alice = try await Node.started(on: sfu, addressBook: addresses)
        let bob = try await Node.started(on: sfu, addressBook: addresses)
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)
        #expect(try await eventually { alice.client.isLinked(to: bob.id) })

        await bob.client.stop()
        let returned = KeepTalkingPeerClient(
            identity: bob.executor.identity,
            transport: sfu.transport,
            configuration: .init(
                dialTimeout: .seconds(2),
                handshakeTimeout: .seconds(5),
                pairHelloInterval: .milliseconds(200),
                addressBook: addresses
            ),
            executor: { _ in bob.executor }
        )
        try await returned.start()

        do {
            try await alice.client.mutate(
                .answerApproval(card: UUID(), contextID: UUID(), answer: .approveStep), on: bob.id)
            Issue.record("answered a card that doesn't exist")
        } catch KeepTalkingPeerClientError.remoteActionRefused {
        }

        await alice.stop()
        await returned.stop()
    }

    @Test("a network change reaches the direct links, which keep carrying requests")
    func networkChangeReachesDirectLinks() async throws {
        let sfu = FakePairSFU()
        let addresses = KeepTalkingIrohDirectAddressBook()
        let alice = try await Node.started(on: sfu, addressBook: addresses)
        let bob = try await Node.started(on: sfu, addressBook: addresses)
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)
        #expect(try await eventually { alice.client.isLinked(to: bob.id) })
        #expect(sfu.networkObserverCount == 2)

        await sfu.changeNetwork()
        do {
            try await alice.client.mutate(
                .answerApproval(card: UUID(), contextID: UUID(), answer: .approveStep), on: bob.id)
            Issue.record("answered a card that doesn't exist")
        } catch KeepTalkingPeerClientError.remoteActionRefused {
        }
        #expect(try await eventually { alice.client.isLinked(to: bob.id) })

        await alice.stop()
        await bob.stop()
        #expect(sfu.networkObserverCount == 0)
    }

    @Test("answering a card on an owner device that can't be reached fails fast as offline")
    func ownedApprovalHostOffline() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        try await alice.trust(bob, as: .owner)
        await bob.stop()

        let started = ContinuousClock.now
        do {
            try await alice.client.mutate(
                .answerApproval(card: UUID(), contextID: UUID(), answer: .approveStep), on: bob.id)
            Issue.record("answered an offline host")
        } catch KeepTalkingPeerClientError.hostOffline(let host) {
            #expect(host == bob.id)
        }
        #expect(ContinuousClock.now - started < .seconds(10))

        await alice.stop()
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
        #expect(try await eventually { alice.client.onlineOwners() == [bob.id] })
        let forged = try await withKeepTalkingClient(carol.executor) { kt in
            try await KeepTalkingNodesActuator.ownedDeviceState(for: alice.id)(kt)
        }
        try carol.client.send(forged, to: alice.id)
        #expect(await alice.lines.waitFor { $0.contains("refused ownedDeviceState") })
        #expect(alice.client.ownedDeviceStates[carol.id] == nil)
        #expect(try await Self.allowed(open, for: alice, in: nil) == nil)

        let current = KeepTalkingContext(id: alice.executor.config.contextID)
        try await current.save(on: alice.store.database)
        let statuses = try await KeepTalkingNodesActuator.qualifiedNodeStatuses(
            alice.executor,
            in: current,
            from: nil
        )
        #expect(Set(statuses.keys) == [carol.id])

        await alice.stop()
        await bob.stop()
        await carol.stop()
    }

    @Test("a setting changed on one owner device reaches the other over the link and by push")
    func preferencesReachOwners() async throws {
        let sfu = FakePairSFU()
        let wake = FakeWakeServer()
        let alice = try await Node.started(on: sfu, wakeService: wake.service)
        let bob = try await Node.started(on: sfu)
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)
        bob.client.setDeviceWakeHandles([
            KeepTalkingPushWakeHandle(
                id: UUID(), purpose: .contextMessage,
                opaqueValue: "apns:" + Data("bob".utf8).base64EncodedString())
        ])
        #expect(try await eventually { alice.client.ownedDeviceStates[bob.id]?.deviceWakeHandles?.count == 1 })
        let signalled = NIOLockedValueBox(false)
        let subscription = bob.client.signals.preferenceChanges.observe { signalled.withLockedValue { $0 = true } }
        defer { subscription.cancel() }

        let contextID = UUID()
        let row = try await KeepTalkingPreferenceActuator.changePreferences(
            KeepTalkingPreferenceChange(.notificationLevel(.muted), for: .context(contextID)),
            by: alice.id
        )(alice.store.database)
        alice.client.publishPreferences([row])

        #expect(try await eventually { signalled.withLockedValue { $0 } })
        let settings = try await KeepTalkingPreferenceActuator.notificationSettings(
            localNodeID: bob.id)(bob.store.database)
        #expect(settings.level(in: contextID) == .muted)

        #expect(try await eventually { await wake.sent.contains { $0.kind == .revocation } })
        let push = try #require(await wake.sent.first { $0.kind == .revocation })
        let sealed = try JSONDecoder().decode(KeepTalkingAsymmetricCipherEnvelope.self, from: push.payload)
        try await KeepTalkingDirectTransaction.query(on: bob.store.database).delete()
        try await KeepTalkingPreferences.query(on: bob.store.database).delete()
        let taken = try await KeepTalkingPreferenceActuator.receivePushedPreferences(
            sealed, localNodeID: bob.id, keychain: bob.keychain)(bob.store.database)
        #expect(taken)
        let pushed = try await KeepTalkingPreferenceActuator.notificationSettings(
            localNodeID: bob.id)(bob.store.database)
        #expect(pushed.level(in: contextID) == .muted)

        await alice.stop()
        await bob.stop()
    }

    @Test("own-device notification toggles stay local to each device, while guiding what the other pushes")
    func ownDeviceNotificationsStayLocal() async throws {
        let sfu = FakePairSFU()
        let wake = FakeWakeServer()
        let alice = try await Node.started(on: sfu, wakeService: wake.service)
        let bob = try await Node.started(on: sfu)
        try await alice.trust(bob, as: .owner)
        try await bob.trust(alice, as: .owner)
        bob.client.setDeviceWakeHandles([
            KeepTalkingPushWakeHandle(
                id: UUID(), purpose: .actionAuthorisation,
                opaqueValue: "apns:" + Data("bob-approval".utf8).base64EncodedString())
        ])
        #expect(try await eventually { alice.client.ownedDeviceStates[bob.id]?.deviceWakeHandles?.count == 1 })

        // Turning off approvals on Alice does not sync to Bob, and Alice still pushes approvals to Bob.
        try await KeepTalkingPreferenceActuator.setOwnDeviceNotifications(
            .init(messages: true, agentReplies: true, approvals: false),
            for: alice.id
        )(alice.store.database)
        alice.client.localStateChanged()
        #expect(
            try await eventually {
                bob.client.ownedDeviceStates[alice.id]?.ownDeviceNotifications
                    == KeepTalkingOwnDeviceNotifications(messages: true, agentReplies: true, approvals: false)
            })
        let bobSettings = try await KeepTalkingPreferenceActuator.notificationSettings(
            localNodeID: bob.id)(bob.store.database)
        #expect(!bobSettings.receivesOwnDeviceMessages)
        #expect(!bobSettings.receivesOwnDeviceAgentReplies)
        #expect(bobSettings.receivesOwnDeviceApprovals)

        let ask = KeepTalkingApprovalAsk(
            card: UUID(),
            contextID: UUID(),
            hostNodeID: alice.id,
            callerNodeID: UUID(),
            actionID: UUID(),
            actionDescription: "Run command",
            parameters: [:],
            expiry: Date().addingTimeInterval(60),
            offersRun: false
        )
        alice.client.approvalAsked(ask)
        #expect(try await eventually { await wake.sent.count == 1 })

        // Turning off approvals on Bob stops Alice from pushing approvals to Bob.
        try await KeepTalkingPreferenceActuator.setOwnDeviceNotifications(
            .init(approvals: false),
            for: bob.id
        )(bob.store.database)
        bob.client.localStateChanged()
        #expect(
            try await eventually {
                alice.client.ownedDeviceStates[bob.id]?.ownDeviceNotifications?.receivesApprovals == false
            })
        alice.client.approvalAsked(ask)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await wake.sent.count == 1)

        await alice.stop()
        await bob.stop()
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
        try await relationship(from: node.id, to: other.id, storedBy: node)
    }

    private static func relationship(
        from fromID: UUID,
        to toID: UUID,
        storedBy node: Node
    ) async throws -> KeepTalkingRelationship? {
        try await KeepTalkingNodeRelation.strongest(from: fromID, to: toID, on: node.store.database)?.relationship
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

        let invite = try await alice.client.createInvite(for: bob.id)
        try await Self.accept(invite, as: bob)

        #expect(try await Self.relationship(from: alice, to: bob) == .trusted)
        #expect(try await Self.relationship(from: bob, to: alice) == .trusted)
        #expect(try await Self.relationship(from: bob.id, to: alice.id, storedBy: alice) == .trusted)
        #expect(try await Self.relationship(from: alice.id, to: bob.id, storedBy: bob) == .trusted)
        #expect(try await eventually { aliceSeen.all.count == 1 && bobSeen.all.count == 1 })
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

        let forBob = try await alice.client.createInvite(for: bob.id)
        await #expect(throws: KeepTalkingPeerClientError.self) {
            try await carol.client.acceptInvite(forBob)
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
        await #expect(throws: InviteFailed.self) { try await Self.accept(tampered, as: bob) }
        #expect(try await Self.relationship(from: alice, to: bob) == nil)

        try await Self.accept(forBob, as: bob)
        let reused = KeepTalkingPeerInvite(
            id: forBob.id,
            inviter: forBob.inviter,
            endpointID: forBob.endpointID,
            relayURL: forBob.relayURL,
            addresses: forBob.addresses,
            secret: forBob.secret,
            expiresAt: forBob.expiresAt
        )
        await #expect(throws: InviteFailed.self) { try await Self.accept(reused, as: carol) }
        #expect(try await Self.relationship(from: alice, to: carol) == nil)
        #expect(alice.client.signals.invites.current.offers.isEmpty)

        await alice.stop()
        await bob.stop()
        await carol.stop()
    }

    private struct InviteFailed: Error, Equatable {
        let reason: String
    }

    private static func accept(_ invite: KeepTalkingPeerInvite, as node: Node) async throws {
        let outcome = NIOLockedValueBox<Result<Void, InviteFailed>?>(nil)
        let connections = node.client.signals.connections.observe { connection in
            guard connection.inviteID == invite.id else { return }
            outcome.withLockedValue { $0 = .success(()) }
        }
        let failures = node.client.signals.inviteFailures.observe { failure in
            guard failure.invite == invite else { return }
            outcome.withLockedValue { $0 = .failure(InviteFailed(reason: failure.reason)) }
        }
        defer {
            connections.cancel()
            failures.cancel()
        }
        try await node.client.acceptInvite(invite)
        #expect(try await eventually { outcome.withLockedValue { $0 != nil } })
        try outcome.withLockedValue { $0 }?.get()
    }

    private static func name(_ node: Node, _ name: String) async throws {
        try await KeepTalkingNode.findOrCreate(node.id, on: node.store.database)
        try await KeepTalkingNodesActuator.setAlias(name, for: .node(node.id))(node.store.database)
    }

    @Test("an open invite connects whoever holds it, once, and each side learns the other's name")
    func openInviteConnects() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        try await Self.name(alice, "Alice")
        try await Self.name(bob, "Bob")

        let invite = try await alice.client.createInvite()
        #expect(invite.invitee == nil)
        #expect(invite.inviterName == "Alice")
        try await Self.accept(invite, as: bob)

        #expect(try await Self.relationship(from: alice, to: bob) == .trusted)
        #expect(try await Self.relationship(from: bob, to: alice) == .trusted)
        func suggestion(of other: Node, at node: Node) async throws -> String? {
            try await KeepTalkingMapping.query(on: node.store.database)
                .filter(\.$node.$id == other.id)
                .all()
                .compactMap { $0.suggestion?.alias.name }
                .first
        }
        #expect(try await suggestion(of: bob, at: alice) == "Bob")
        #expect(try await suggestion(of: alice, at: bob) == "Alice")

        await alice.stop()
        await bob.stop()
    }

    @Test("a confirming invite connects only the claimant the inviter approves; a declined one leaves it open")
    func confirmingInvite() async throws {
        let sfu = FakePairSFU()
        let alice = try await Node.started(on: sfu)
        let bob = try await Node.started(on: sfu)
        let mallory = try await Node.started(on: sfu)
        let invite = try await alice.client.createInvite(confirming: true, lifetime: .seconds(600))

        async let refused: Void = Self.accept(invite, as: mallory)
        #expect(
            try await eventually {
                alice.client.signals.invites.current.claims.map(\.nodeID) == [mallory.id]
            })
        #expect(
            try await eventually {
                mallory.client.signals.invites.current.acceptances.first?.awaitsConfirmation == true
            })
        #expect(try await Self.relationship(from: alice, to: mallory) == nil)
        try await alice.client.answerClaim(of: mallory.id, on: invite.id, approve: false)
        do {
            try await refused
            Issue.record("a declined claimant connected")
        } catch is InviteFailed {
        }

        async let approved: Void = Self.accept(invite, as: bob)
        #expect(
            try await eventually { alice.client.signals.invites.current.claims.map(\.nodeID) == [bob.id] })
        try await alice.client.answerClaim(of: bob.id, on: invite.id, approve: true)
        try await approved

        #expect(try await Self.relationship(from: alice, to: bob) == .trusted)
        #expect(try await Self.relationship(from: alice, to: mallory) == nil)
        #expect(alice.client.signals.invites.current == KeepTalkingPeerInviteState())

        await alice.stop()
        await bob.stop()
        await mallory.stop()
    }

    @Test("an invite and an acceptance both survive a restart, and a withdrawn invite is refused")
    func invitesSurviveRestart() async throws {
        let sfu = FakePairSFU()
        let addresses = KeepTalkingIrohDirectAddressBook()
        let alice = try await Node.started(on: sfu, addressBook: addresses)
        let bob = try await Node.started(on: sfu, addressBook: addresses)
        let invite = try await alice.client.createInvite(confirming: true)
        let withdrawn = try await alice.client.createInvite()
        try await alice.client.withdrawInvite(withdrawn.id)

        await alice.stop()
        try await bob.client.acceptInvite(invite)
        await bob.stop()

        let aliceReturned = try await alice.restarted(on: sfu, addressBook: addresses)
        let bobReturned = try await bob.restarted(on: sfu, addressBook: addresses)
        #expect(aliceReturned.client.signals.invites.current.offers == [.init(invite: invite, isConfirming: true)])
        #expect(
            try await eventually {
                aliceReturned.client.signals.invites.current.claims.map(\.nodeID) == [bob.id]
            })
        try await aliceReturned.client.answerClaim(of: bob.id, on: invite.id, approve: true)
        #expect(
            try await eventually {
                bobReturned.client.signals.invites.current.acceptances.isEmpty
            })
        #expect(try await Self.relationship(from: bob, to: alice) == .trusted)

        await #expect(throws: (any Error).self) { try await Self.accept(withdrawn, as: bobReturned) }

        await aliceReturned.stop()
        await bobReturned.stop()
    }

    @Test("no invite replaces the keys of an owned device, and an open one leaves trusted nodes alone too")
    func invitesNeverReplaceTrustedKeys() async throws {
        let sfu = FakePairSFU()
        for relationship in [KeepTalkingRelationship.owner, .trusted] {
            let victim = try await Node.started(on: sfu)
            let other = try await Node.started(on: sfu)
            try await victim.trust(other, as: relationship)

            let open = try await victim.client.createInvite()
            await #expect(throws: InviteFailed.self) { try await Self.accept(open, as: other) }
            await #expect(throws: KeepTalkingPeerClientError.self) {
                try await victim.client.acceptInvite(try await other.client.createInvite())
            }
            let named = try await victim.client.createInvite(for: other.id)
            if relationship == .owner {
                await #expect(throws: InviteFailed.self) { try await Self.accept(named, as: other) }
            } else {
                try await Self.accept(named, as: other)
            }
            #expect(try await Self.relationship(from: victim, to: other) == relationship)
            await victim.stop()
            await other.stop()
        }
    }

    @Test("a peer invite survives the conversation envelope's encoding")
    func inviteEnvelopeRoundTrip() throws {
        let invite = KeepTalkingPeerInvite(
            id: UUID(),
            inviter: UUID(),
            inviterName: "Alice",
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
