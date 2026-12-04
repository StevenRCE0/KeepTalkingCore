import Crypto
import Foundation
import Testing

@testable import KeepTalkingSDK

struct LureTests {
    @Test("static lure creates pending relation and stores remote public key")
    func staticLureCreatesPendingRelation() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let localNodeID = UUID()
        let remoteNodeID = UUID()

        try await KeepTalkingNode(id: localNodeID).save(on: localStore.database)

        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = privateKey.publicKey.rawRepresentation.base64EncodedString()

        try await KeepTalkingNodesActuator.lure(
            node: remoteNodeID,
            publicKey: publicKey,
            localNodeID: localNodeID
        )(localStore.database)

        let relation = try #require(
            try await KeepTalkingNodeRelation.query(on: localStore.database)
                .filter(\.$from.$id, .equal, remoteNodeID)
                .filter(\.$to.$id, .equal, localNodeID)
                .first()
        )

        #expect(relation.relationship == .pending)

        let keys = try await relation.$identityKeys.get(on: localStore.database)
        #expect(keys.count == 1)
        #expect(keys.first?.publicKey == publicKey)
    }

    @Test("static lure does not duplicate pending identity keys")
    func staticLureIsIdempotent() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let localNodeID = UUID()
        let remoteNodeID = UUID()

        try await KeepTalkingNode(id: localNodeID).save(on: localStore.database)

        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = privateKey.publicKey.rawRepresentation.base64EncodedString()

        try await KeepTalkingNodesActuator.lure(
            node: remoteNodeID,
            publicKey: publicKey,
            localNodeID: localNodeID
        )(localStore.database)
        try await KeepTalkingNodesActuator.lure(
            node: remoteNodeID,
            publicKey: publicKey,
            localNodeID: localNodeID
        )(localStore.database)

        let relation = try #require(
            try await KeepTalkingNodeRelation.query(on: localStore.database)
                .filter(\.$from.$id, .equal, remoteNodeID)
                .filter(\.$to.$id, .equal, localNodeID)
                .first()
        )

        let keys = try await relation.$identityKeys.get(on: localStore.database)
        #expect(keys.count == 1)
    }

    @Test("static lure overwrite replaces stale identity key")
    func staticLureOverwriteReplacesStaleKey() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let localNodeID = UUID()
        let remoteNodeID = UUID()

        try await KeepTalkingNode(id: localNodeID).save(on: localStore.database)

        let stalePublicKey = Curve25519.KeyAgreement.PrivateKey()
            .publicKey.rawRepresentation.base64EncodedString()
        let freshPublicKey = Curve25519.KeyAgreement.PrivateKey()
            .publicKey.rawRepresentation.base64EncodedString()

        try await KeepTalkingNodesActuator.lure(
            node: remoteNodeID,
            publicKey: stalePublicKey,
            localNodeID: localNodeID
        )(localStore.database)
        try await KeepTalkingNodesActuator.lure(
            node: remoteNodeID,
            publicKey: freshPublicKey,
            localNodeID: localNodeID,
            overwrite: true
        )(localStore.database)

        let relation = try #require(
            try await KeepTalkingNodeRelation.query(on: localStore.database)
                .filter(\.$from.$id, .equal, remoteNodeID)
                .filter(\.$to.$id, .equal, localNodeID)
                .first()
        )

        let keys = try await relation.$identityKeys.get(on: localStore.database)
        #expect(keys.map(\.publicKey) == [freshPublicKey])
    }

    @Test("static lure rejects invalid public key")
    func staticLureRejectsInvalidKey() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let localNodeID = UUID()

        try await KeepTalkingNode(id: localNodeID).save(on: localStore.database)

        do {
            try await KeepTalkingNodesActuator.lure(
                node: UUID(),
                publicKey: "not-a-valid-key",
                localNodeID: localNodeID
            )(localStore.database)
            Issue.record("expected invalidStoredValue error")
        } catch let error as KeepTalkingKVServiceError {
            switch error {
                case .invalidStoredValue:
                    break
                default:
                    Issue.record("unexpected KeepTalkingKVServiceError: \(error)")
            }
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test("instance lure wrapper delegates to static implementation")
    func instanceLureWrapperWorks() async throws {
        let localStore = try await KeepTalkingInMemoryStore.make()
        let localNodeID = UUID()
        let remoteNodeID = UUID()

        try await KeepTalkingNode(id: localNodeID).save(on: localStore.database)

        let client = KeepTalkingClient(
            config: KeepTalkingConfig(
                contextID: UUID(),
                node: localNodeID
            ),
            localStore: localStore
        )

        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = privateKey.publicKey.rawRepresentation.base64EncodedString()

        try await withKeepTalkingClient(client.context) { kt in
            try await KeepTalkingNodesActuator.lure(node: remoteNodeID, publicKey: publicKey)(kt)

            let relation = try #require(
                try await KeepTalkingNodeRelation.query(on: localStore.database)
                    .filter(\.$from.$id, .equal, remoteNodeID)
                    .filter(\.$to.$id, .equal, localNodeID)
                    .first()
            )

            #expect(relation.relationship == .pending)
        }
    }
}
