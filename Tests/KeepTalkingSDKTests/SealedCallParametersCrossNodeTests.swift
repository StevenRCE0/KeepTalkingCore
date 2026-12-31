import Crypto
import FluentKit
import Foundation
import Testing

@testable import KeepTalkingSDK

/// The tool-hint arguments are sealed by the caller (the node running the main
/// agent) for the *host* (the node that owns/executes the action), and the row
/// replicates to everyone. Both ends must be able to reopen it; a third peer
/// must not. These tests exercise the genuinely cross-node path — two nodes,
/// two stores, two keychains — which the self→self round-trip never touches.
struct SealedCallParametersCrossNodeTests {
    private struct Peer {
        let node: KeepTalkingNode
        let id: UUID
        let store: any KeepTalkingLocalStore
        let keychain: KeepTalkingInMemoryKeychainStore
        let client: KeepTalkingClient
    }

    private static func makePeer(
        id: UUID,
        contextID: UUID,
        knownNodeIDs: [UUID]
    ) async throws -> Peer {
        let store = try await KeepTalkingInMemoryStore.make()
        let keychain = KeepTalkingInMemoryKeychainStore()
        let node = KeepTalkingNode(id: id)
        try await node.save(on: store.database)
        for other in knownNodeIDs where other != id {
            try await KeepTalkingNode(id: other).save(on: store.database)
        }
        try await KeepTalkingContext(id: contextID).save(on: store.database)
        let client = KeepTalkingClient(
            config: KeepTalkingConfig(contextID: contextID, node: id),
            identity: KeepTalkingIdentity(node: id, localStore: store, keychain: keychain)
        )
        return try await withKeepTalkingClient(client) { kt in
            try await KeepTalkingNodesActuator.persistMyNode()(kt)
            return Peer(node: node, id: id, store: store, keychain: keychain, client: client)
        }
    }

    /// Wires a full bidirectional trust + public-key exchange between two peers,
    /// exactly as a real handshake would leave both stores.
    private static func handshake(_ a: Peer, _ b: Peer) async throws {
        let (aKey, bKey) = (Curve25519.KeyAgreement.PrivateKey(), Curve25519.KeyAgreement.PrivateKey())
        try await connect(a, to: b.id, own: aKey, theirs: bKey)
        try await connect(b, to: a.id, own: bKey, theirs: aKey)
    }

    private static func connect(
        _ peer: Peer, to other: UUID,
        own: Curve25519.KeyAgreement.PrivateKey, theirs: Curve25519.KeyAgreement.PrivateKey
    ) async throws {
        try await KeepTalkingNodesActuator.connectPeer(
            node: other, localPrivateKey: own, remotePublicKey: theirs.publicKey.rawRepresentation,
            localNodeID: peer.id, keychain: peer.keychain
        )(peer.store.database)
    }

    @Test("a call's parameters seal for the host and reopen on the host node")
    func crossNodeParametersReopenOnHost() async throws {
        let contextID = UUID()
        let callerID = UUID()
        let hostID = UUID()
        let caller = try await Self.makePeer(
            id: callerID, contextID: contextID, knownNodeIDs: [hostID]
        )
        let host = try await Self.makePeer(
            id: hostID, contextID: contextID, knownNodeIDs: [callerID]
        )
        try await Self.handshake(caller, host)

        let parameters = ["command": "echo hello", "path": "/tmp/x"]
        try await withKeepTalkingClient(caller.client) { kt in
            let sealed = await KeepTalkingActionsActuator.sealCallParameters(
                parameters, for: hostID
            )(kt)
            let payload = try #require(sealed, "caller must seal to the host")

            let openedOnCaller = await KeepTalkingActionsActuator.openSealedCallParameters(
                payload
            )(kt)
            #expect(openedOnCaller == parameters, "the caller can reopen what it sealed")

            let openedOnHost = await withKeepTalkingClient(host.client) { kt in
                await KeepTalkingActionsActuator.openSealedCallParameters(
                    payload
                )(kt)
            }
            #expect(openedOnHost == parameters, "the host must be able to decrypt the parameters")
        }
    }

    /// When the pair has more than one (host→caller) relation — each with its own
    /// keypair — and the caller sealed against a key that is not the host's newest,
    /// the host must still find the matching private key. The recipient path that
    /// only tries the newest local relation fails here while the caller (sender)
    /// path still succeeds: exactly the "caller can, host can't" asymmetry.
    @Test("the host reopens parameters sealed against a non-newest relation key")
    func crossNodeParametersReopenAcrossMultipleRelations() async throws {
        let contextID = UUID()
        let callerID = UUID()
        let hostID = UUID()
        let caller = try await Self.makePeer(
            id: callerID, contextID: contextID, knownNodeIDs: [hostID]
        )
        let host = try await Self.makePeer(
            id: hostID, contextID: contextID, knownNodeIDs: [callerID]
        )

        let callerKey = Curve25519.KeyAgreement.PrivateKey()
        let incoming = try KeepTalkingNodeRelation(from: caller.node, to: host.node, relationship: .seen)
        try await incoming.save(on: host.store.database)
        try await KeepTalkingNodeIdentityKey(
            relation: incoming, publicKey: callerKey.publicKey.rawRepresentation.base64EncodedString()
        ).save(on: host.store.database)

        // The host stands up TWO (host→caller) relations, each with its own key,
        // with explicit, well-separated creation times so "newest" is deterministic.
        func mintHostRelation(createdAt: Date) async throws -> Curve25519.KeyAgreement.PrivateKey {
            let relation = try KeepTalkingNodeRelation(
                from: host.node, to: caller.node, relationship: .trusted
            )
            try await relation.save(on: host.store.database)
            let relationID = try #require(relation.id)
            let priv = Curve25519.KeyAgreement.PrivateKey()
            let pub = Data(priv.publicKey.rawRepresentation).base64EncodedString()
            try await host.keychain.set(
                .nodeIdentityPriv(relationID: relationID), value: Data(priv.rawRepresentation)
            )
            let key = try KeepTalkingNodeIdentityKey(relation: relation, publicKey: pub)
            try await key.save(on: host.store.database)
            key.createdAt = createdAt
            try await key.save(on: host.store.database)
            return priv
        }
        let hostKeyOld = try await mintHostRelation(createdAt: Date(timeIntervalSince1970: 1000))
        _ = try await mintHostRelation(createdAt: Date(timeIntervalSince1970: 2000))

        // The caller only knows the host's OLDER public key, so it seals against it.
        try await Self.connect(caller, to: hostID, own: callerKey, theirs: hostKeyOld)

        let parameters = ["query": "weather in tokyo"]
        try await withKeepTalkingClient(caller.client) { kt in
            let sealed = await KeepTalkingActionsActuator.sealCallParameters(
                parameters, for: hostID
            )(kt)
            let payload = try #require(sealed)

            let openedOnCaller = await KeepTalkingActionsActuator.openSealedCallParameters(
                payload
            )(kt)
            #expect(openedOnCaller == parameters, "the caller reopens its own seal")

            let openedOnHost = await withKeepTalkingClient(host.client) { kt in
                await KeepTalkingActionsActuator.openSealedCallParameters(
                    payload
                )(kt)
            }
            #expect(openedOnHost == parameters, "the host must try every one of its relation keys")
        }
    }

    @Test("the caller keeps the arguments of a card its host posted, until the card's message goes")
    func callerKeepsHostCardArguments() async throws {
        let (contextID, callerID, hostID, otherID) = (UUID(), UUID(), UUID(), UUID())
        let everyone = [callerID, hostID, otherID]
        let caller = try await Self.makePeer(id: callerID, contextID: contextID, knownNodeIDs: everyone)
        let host = try await Self.makePeer(id: hostID, contextID: contextID, knownNodeIDs: everyone)
        let other = try await Self.makePeer(id: otherID, contextID: contextID, knownNodeIDs: everyone)
        try await Self.handshake(caller, host)
        try await Self.handshake(other, host)

        let request = KeepTalkingActionCallRequest(
            contextID: contextID, callerNodeID: callerID, targetNodeID: hostID,
            call: KeepTalkingActionCall(action: UUID(), arguments: ["command": .string("ls")]))
        let sealed = try await KeepTalkingCryptoActuator.encryptActionCallRequestEnvelope(request)(host.client)
        let cardID = UUID()
        func card() -> KeepTalkingContextMessage {
            KeepTalkingContextMessage(
                id: cardID, context: KeepTalkingContext(id: contextID), sender: .node(node: hostID), content: "mcp",
                type: .agentTurnContinuation(
                    toolCallID: request.id.uuidString.lowercased(), actionID: request.call.action,
                    targetNodeID: hostID, kind: "mcp", encryptedPayload: sealed.ciphertext, state: .pending))
        }

        caller.client.actionRuns.begin(request)
        for peer in [caller, other] {
            #expect(
                try await KeepTalkingMessagingActuator.saveIncomingMessages([card()], in: contextID)(peer.client))
        }
        caller.client.actionRuns.end(request.id)
        #expect(caller.client.actionRuns.runs.current.isEmpty)

        #expect(
            await KeepTalkingActionsActuator.continuationCallParameters(for: card())(caller.client)
                == ["command": "ls"])
        #expect(await KeepTalkingActionsActuator.continuationCallParameters(for: card())(other.client) == nil)

        let stored = try #require(try await KeepTalkingContextMessage.find(cardID, on: caller.store.database))
        try await stored.delete(on: caller.store.database)
        #expect(try await KeepTalkingCallParameters.query(on: caller.store.database).count() == 0)
    }
}
