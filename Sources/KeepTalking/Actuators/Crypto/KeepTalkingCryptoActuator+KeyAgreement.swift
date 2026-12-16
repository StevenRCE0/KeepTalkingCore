import Crypto
import FluentKit
import Foundation

extension KeepTalkingCryptoActuator {
    @KeepTalkingOperation
    private static func encryptAsymmetricPayload(
        _ kt: any KeepTalkingReceivingContext,
        _ payload: Data,
        recipientNodeID: UUID,
        purpose: String
    ) async throws -> KeepTalkingAsymmetricCipherEnvelope {
        let node = try await KeepTalkingNode.findOrCreate(
            recipientNodeID,
            on: kt.database
        )

        let localKeyMaterial = try await localKeyAgreementMaterial(to: node)(kt)
        let recipientCandidate = try await remoteKeyAgreementPublicKeys(
            nodeID: recipientNodeID
        )(kt).first
        guard let recipientCandidate else {
            throw KeepTalkingClientError.remoteIdentityPublicKeyMissing(recipientNodeID)
        }

        kt.debug(
            "[asym.encrypt] purpose=\(purpose) sender=\(kt.config.node.uuidString.lowercased()) recipient=\(recipientNodeID.uuidString.lowercased()) localPublicKey=\(localKeyMaterial.publicKeyBase64) remotePublicKey=\(recipientCandidate.publicKeyBase64) relation=\(recipientCandidate.relationID.uuidString.lowercased()) payloadBytes=\(payload.count)"
        )

        let sharedSecret = try localKeyMaterial.privateKey.sharedSecretFromKeyAgreement(
            with: recipientCandidate.publicKey
        )
        let symmetricKey = asymmetricEnvelopeSymmetricKey(from: sharedSecret)
        let sealed = try AES.GCM.seal(payload, using: symmetricKey)
        guard let ciphertext = sealed.combined else {
            throw KeepTalkingClientError.malformedEncryptedActionCall
        }

        return KeepTalkingAsymmetricCipherEnvelope(
            senderNodeID: kt.config.node,
            recipientNodeID: recipientNodeID,
            ciphertext: ciphertext
        )
    }

    @KeepTalkingOperation
    private static func decryptAsymmetricPayload(
        _ kt: any KeepTalkingReceivingContext,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope,
        expectedSenderNodeID: UUID,
        purpose: String
    ) async throws -> Data {
        try await decryptAsymmetricPayload(
            envelope,
            expectedSenderNodeID: expectedSenderNodeID,
            localNodeID: kt.config.node,
            remoteNodeID: envelope.senderNodeID,
            keychain: kt.keychain,
            purpose: purpose,
            debug: { [weak client = kt] message in
                client?.debug(message)
            }
        )(kt.database)
    }

    @KeepTalkingOperation
    private static func decryptAsymmetricPayload(
        _ database: any Database,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope,
        expectedSenderNodeID: UUID,
        localNodeID: UUID,
        remoteNodeID: UUID,
        keychain: any KeepTalkingKeychainStore,
        purpose: String,
        debug: (@Sendable (String) -> Void)? = nil
    ) async throws -> Data {
        guard envelope.recipientNodeID == localNodeID else {
            throw KeepTalkingClientError.malformedEncryptedActionCall
        }
        guard
            envelope.senderNodeID == expectedSenderNodeID,
            envelope.senderNodeID == remoteNodeID
        else {
            throw KeepTalkingClientError.malformedEncryptedActionCall
        }

        let localKeyMaterials = try await localKeyAgreementMaterials(
            localNodeID: localNodeID,
            remoteNodeID: remoteNodeID,
            keychain: keychain
        )(database)
        let senderPublicKeys = try await remoteKeyAgreementPublicKeys(
            nodeID: remoteNodeID,
            localNodeID: localNodeID
        )(database)
        let sealed = try AES.GCM.SealedBox(combined: envelope.ciphertext)

        for localKeyMaterial in localKeyMaterials {
            for (index, senderCandidate) in senderPublicKeys.enumerated() {
                debug?(
                    "[asym.decrypt] purpose=\(purpose) sender=\(envelope.senderNodeID.uuidString.lowercased()) recipient=\(envelope.recipientNodeID.uuidString.lowercased()) localPublicKey=\(localKeyMaterial.publicKeyBase64) localRelation=\(localKeyMaterial.relationID.uuidString.lowercased()) remotePublicKey=\(senderCandidate.publicKeyBase64) relation=\(senderCandidate.relationID.uuidString.lowercased()) candidate=\(index + 1)/\(senderPublicKeys.count) cipherBytes=\(envelope.ciphertext.count)"
                )

                let sharedSecret = try localKeyMaterial.privateKey
                    .sharedSecretFromKeyAgreement(with: senderCandidate.publicKey)
                let symmetricKey = asymmetricEnvelopeSymmetricKey(from: sharedSecret)
                if let decrypted = try? AES.GCM.open(sealed, using: symmetricKey) {
                    debug?(
                        "[asym.decrypt] success purpose=\(purpose) sender=\(envelope.senderNodeID.uuidString.lowercased()) localRelation=\(localKeyMaterial.relationID.uuidString.lowercased()) relation=\(senderCandidate.relationID.uuidString.lowercased())"
                    )
                    return decrypted
                }
            }
        }

        throw KeepTalkingClientError.remoteIdentityPublicKeyInvalid(remoteNodeID)
    }

    @KeepTalkingOperation
    private static func decryptAsymmetricPayloadAsSender(
        _ kt: any KeepTalkingReceivingContext,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope,
        purpose: String
    ) async throws -> Data {
        guard envelope.senderNodeID == kt.config.node else {
            throw KeepTalkingClientError.malformedEncryptedActionCall
        }

        let recipientNodeID = envelope.recipientNodeID
        let localMaterials = try await localKeyAgreementMaterials(
            localNodeID: kt.config.node,
            remoteNodeID: recipientNodeID,
            keychain: kt.keychain
        )(kt.database)
        let recipientCandidates = try await remoteKeyAgreementPublicKeys(
            nodeID: recipientNodeID
        )(kt)
        let sealed = try AES.GCM.SealedBox(combined: envelope.ciphertext)

        for material in localMaterials {
            for candidate in recipientCandidates {
                let sharedSecret = try material.privateKey
                    .sharedSecretFromKeyAgreement(with: candidate.publicKey)
                let symmetricKey = asymmetricEnvelopeSymmetricKey(from: sharedSecret)
                if let decrypted = try? AES.GCM.open(sealed, using: symmetricKey) {
                    kt.debug(
                        "[asym.decrypt] success-as-sender purpose=\(purpose) recipient=\(recipientNodeID.uuidString.lowercased()) relation=\(candidate.relationID.uuidString.lowercased())"
                    )

                    return decrypted
                }
            }
        }

        throw KeepTalkingClientError.remoteIdentityPublicKeyInvalid(recipientNodeID)
    }

    private static func asymmetricEnvelopeSymmetricKey(
        from sharedSecret: SharedSecret
    ) -> SymmetricKey {
        derivedSymmetricKey(
            from: sharedSecret,
            salt: "kt-asym-envelope-v1".data(using: .utf8) ?? Data(),
            sharedInfo: Data()
        )
    }

    static func derivedSymmetricKey(
        from sharedSecret: SharedSecret,
        salt: Data,
        sharedInfo: Data
    ) -> SymmetricKey {
        sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: sharedInfo,
            outputByteCount: 32
        )
    }

    @KeepTalkingOperation
    private static func localKeyAgreementMaterial(
        _ kt: any KeepTalkingReceivingContext,
        to node: KeepTalkingNode
    ) async throws -> LocalKeyAgreementMaterial {
        guard let nodeID = node.id else {
            throw KeepTalkingClientError.missingNode
        }

        return try await localKeyAgreementMaterial(
            localNodeID: kt.config.node,
            remoteNodeID: nodeID,
            keychain: kt.keychain
        )(kt.database)
    }

    @KeepTalkingOperation
    private static func localKeyAgreementMaterials(
        _ kt: any KeepTalkingReceivingContext,
        to node: KeepTalkingNode
    ) async throws -> [LocalKeyAgreementMaterial] {
        guard let nodeID = node.id else {
            throw KeepTalkingClientError.missingNode
        }

        return try await localKeyAgreementMaterials(
            localNodeID: kt.config.node,
            remoteNodeID: nodeID,
            keychain: kt.keychain
        )(kt.database)
    }

    @KeepTalkingOperation
    private static func localKeyAgreementMaterial(
        _ database: any Database,
        localNodeID: UUID,
        remoteNodeID: UUID,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> LocalKeyAgreementMaterial {
        guard
            let material = try await localKeyAgreementMaterials(
                localNodeID: localNodeID,
                remoteNodeID: remoteNodeID,
                keychain: keychain
            )(database).first
        else {
            throw KeepTalkingClientError.localIdentityPrivateKeyMissing
        }
        return material
    }

    @KeepTalkingOperation
    private static func remoteKeyAgreementPublicKeys(
        _ kt: any KeepTalkingReceivingContext,
        nodeID: UUID
    ) async throws -> [RemotePublicKeyCandidate] {
        try await remoteKeyAgreementPublicKeys(
            nodeID: nodeID,
            localNodeID: kt.config.node
        )(kt.database)
    }

    @KeepTalkingOperation
    private static func localKeyAgreementMaterials(
        _ database: any Database,
        localNodeID: UUID,
        remoteNodeID: UUID,
        keychain: any KeepTalkingKeychainStore
    ) async throws -> [LocalKeyAgreementMaterial] {
        let relations = try await KeepTalkingNodeRelation.query(on: database)
            .filter(\.$from.$id, .equal, localNodeID)
            .filter(\.$to.$id, .equal, remoteNodeID)
            .all()

        guard !relations.isEmpty else {
            throw KeepTalkingClientError.missingRelation
        }

        var materials: [LocalKeyAgreementMaterial] = []
        for relation in relations {
            guard let relationID = relation.id else {
                continue
            }
            let keypairs = try await KeepTalkingNodeIdentityKey.query(on: database)
                .filter(\.$relation.$id, .equal, relationID)
                .sort(\.$createdAt, .descending)
                .all()

            guard !keypairs.isEmpty else { continue }
            let stored = KeepTalkingKeychainKey.nodeIdentityPriv(relationID: relationID)
            guard var privateKeyData = try await keychain.get(stored), !privateKeyData.isEmpty else { continue }
            var privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKeyData)
            let publicKey = privateKey.publicKey.rawRepresentation.base64EncodedString()
            if !keypairs.contains(where: { $0.publicKey == publicKey }),
                let fresh = try await keychain.reload(stored), !fresh.isEmpty
            {
                privateKeyData = fresh
                privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: fresh)
            }

            for key in keypairs {
                let privateKeyBase64 = privateKeyData.base64EncodedString()
                let derivedPublicKeyBase64 = Data(
                    privateKey.publicKey.rawRepresentation
                ).base64EncodedString()
                materials.append(
                    LocalKeyAgreementMaterial(
                        relationID: relationID,
                        createdAt: key.createdAt ?? .distantPast,
                        privateKey: privateKey,
                        privateKeyBase64: privateKeyBase64,
                        publicKeyBase64: derivedPublicKeyBase64
                    )
                )
            }
        }

        materials.sort { lhs, rhs in
            lhs.createdAt > rhs.createdAt
        }

        guard !materials.isEmpty else {
            throw KeepTalkingClientError.localIdentityPrivateKeyMissing
        }
        return materials
    }

    @KeepTalkingOperation
    private static func remoteKeyAgreementPublicKeys(
        _ database: any Database,
        nodeID: UUID,
        localNodeID: UUID
    ) async throws -> [RemotePublicKeyCandidate] {
        let relations = try await KeepTalkingNodeRelation.query(on: database)
            .filter(\.$from.$id, .equal, nodeID)
            .filter(\.$to.$id, .equal, localNodeID)
            .all()
        let relationIDs = relations.compactMap(\.id)
        guard !relationIDs.isEmpty else {
            throw KeepTalkingClientError.remoteIdentityPublicKeyMissing(nodeID)
        }

        var orderedCandidates: [RemotePublicKeyCandidate] = []

        for relationID in relationIDs {
            let keys = try await KeepTalkingNodeIdentityKey.query(on: database)
                .filter(\.$relation.$id, .equal, relationID)
                .sort(\.$createdAt, .descending)
                .all()
            for key in keys {
                guard let publicKeyData = Data(base64Encoded: key.publicKey) else {
                    continue
                }
                if let publicKey = try? Curve25519.KeyAgreement.PublicKey(
                    rawRepresentation: publicKeyData
                ) {
                    orderedCandidates.append(
                        RemotePublicKeyCandidate(
                            relationID: relationID,
                            createdAt: key.createdAt ?? .distantPast,
                            publicKeyBase64: key.publicKey,
                            publicKey: publicKey
                        )
                    )
                }
            }
        }

        let sorted = orderedCandidates.sorted { lhs, rhs in
            lhs.createdAt > rhs.createdAt
        }
        if sorted.isEmpty {
            throw KeepTalkingClientError.remoteIdentityPublicKeyInvalid(nodeID)
        }
        return sorted
    }

    static func makeTrustedEnvelopeCryptor<Plaintext: KeepTalkingEnvelope>(
        plaintext: @escaping @Sendable (any KeepTalkingEnvelope) -> Plaintext?,
        encrypted: @escaping @Sendable (any KeepTalkingEnvelope) -> KeepTalkingAsymmetricCipherEnvelope?,
        wrapPlaintext: @escaping @Sendable (Plaintext) -> any KeepTalkingEnvelope,
        wrapEncrypted: @escaping @Sendable (KeepTalkingAsymmetricCipherEnvelope) -> any KeepTalkingEnvelope,
        encrypt: @escaping @Sendable (Plaintext) async throws -> KeepTalkingAsymmetricCipherEnvelope,
        decrypt: @escaping @Sendable (KeepTalkingAsymmetricCipherEnvelope) async throws -> Plaintext
    ) -> KeepTalkingTrustedEnvelopeCryptor {
        KeepTalkingTrustedEnvelopeCryptor(
            encrypt: { envelope in
                guard let payload = plaintext(envelope) else {
                    throw KeepTalkingTrustedEnvelopeCryptorError.unsupportedEnvelope(envelope.kind)
                }
                return wrapEncrypted(try await encrypt(payload))
            },
            decrypt: { envelope in
                guard let payload = encrypted(envelope) else {
                    throw KeepTalkingTrustedEnvelopeCryptorError.unsupportedEnvelope(envelope.kind)
                }
                return wrapPlaintext(try await decrypt(payload))
            }
        )
    }
}
