import Crypto
import FluentKit
import Foundation

/// Asymmetric envelope encryption, decryption, and Curve25519 key-agreement helpers.
public enum KeepTalkingCryptoActuator {
    struct LocalKeyAgreementMaterial {
        let relationID: UUID
        let createdAt: Date
        let privateKey: Curve25519.KeyAgreement.PrivateKey
        let privateKeyBase64: String
        let publicKeyBase64: String
    }

    struct RemotePublicKeyCandidate {
        let relationID: UUID
        let createdAt: Date
        let publicKeyBase64: String
        let publicKey: Curve25519.KeyAgreement.PublicKey
    }

    @KeepTalkingOperation
    private static func trustedEnvelopeCryptorSource(_ kt: KeepTalkingClientContext)
        -> KeepTalkingTrustedEnvelopeCryptorSource
    {
        { envelope in trustedEnvelopeCryptor(kt, for: envelope) }
    }

    private static func trustedEnvelopeCryptor(
        _ kt: KeepTalkingClientContext,
        for envelope: any KeepTalkingEnvelope
    ) -> KeepTalkingTrustedEnvelopeCryptor? {
        switch envelope.kind {
            case .actionCallRequest, .encryptedActionCallRequest:
                return makeTrustedEnvelopeCryptor(
                    plaintext: { $0.actionCallRequest },
                    encrypted: { $0.encryptedActionCallRequest },
                    wrapPlaintext: { $0 },
                    wrapEncrypted: KeepTalkingEncryptedActionCallRequestEnvelope.init,
                    encrypt: { try await encryptActionCallRequestEnvelope($0)(kt) },
                    decrypt: { try await decryptActionCallRequestEnvelope($0)(kt) }
                )
            case .requestAck, .encryptedRequestAck:
                return makeTrustedEnvelopeCryptor(
                    plaintext: { $0.requestAck },
                    encrypted: { $0.encryptedRequestAck },
                    wrapPlaintext: { $0 },
                    wrapEncrypted: KeepTalkingEncryptedRequestAckEnvelope.init,
                    encrypt: { try await encryptRequestAckEnvelope($0)(kt) },
                    decrypt: { try await decryptRequestAckEnvelope($0)(kt) }
                )
            case .actionCallResult, .encryptedActionCallResult:
                return makeTrustedEnvelopeCryptor(
                    plaintext: { $0.actionCallResult },
                    encrypted: { $0.encryptedActionCallResult },
                    wrapPlaintext: { $0 },
                    wrapEncrypted: KeepTalkingEncryptedActionCallResultEnvelope.init,
                    encrypt: { try await encryptActionCallResultEnvelope($0)(kt) },
                    decrypt: { try await decryptActionCallResultEnvelope($0)(kt) }
                )
            case .actionCatalogRequest, .encryptedActionCatalogRequest:
                return makeTrustedEnvelopeCryptor(
                    plaintext: { $0.actionCatalogRequest },
                    encrypted: { $0.encryptedActionCatalogRequest },
                    wrapPlaintext: { $0 },
                    wrapEncrypted: KeepTalkingEncryptedActionCatalogRequestEnvelope.init,
                    encrypt: { try await encryptActionCatalogRequestEnvelope($0)(kt) },
                    decrypt: { try await decryptActionCatalogRequestEnvelope($0)(kt) }
                )
            case .actionCatalogResult, .encryptedActionCatalogResult:
                return makeTrustedEnvelopeCryptor(
                    plaintext: { $0.actionCatalogResult },
                    encrypted: { $0.encryptedActionCatalogResult },
                    wrapPlaintext: { $0 },
                    wrapEncrypted: KeepTalkingEncryptedActionCatalogResultEnvelope.init,
                    encrypt: { try await encryptActionCatalogResultEnvelope($0)(kt) },
                    decrypt: { try await decryptActionCatalogResultEnvelope($0)(kt) }
                )
            case .encryptedAgentTurnContinuationResponse:
                return makeTrustedEnvelopeCryptor(
                    plaintext: { $0.agentTurnContinuationResponse },
                    encrypted: { $0.encryptedAgentTurnContinuationResponse },
                    wrapPlaintext: { $0 },
                    wrapEncrypted: KeepTalkingEncryptedAgentTurnContinuationResponseEnvelope.init,
                    encrypt: { try await encryptAgentTurnContinuationResponseEnvelope($0)(kt) },
                    decrypt: { try await decryptAgentTurnContinuationResponseEnvelope($0)(kt) }
                )
            default:
                return nil
        }
    }

    @KeepTalkingOperation
    private static func decryptTrustedEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: any KeepTalkingEnvelope
    ) async throws -> any KeepTalkingEnvelope {
        guard let cryptor = trustedEnvelopeCryptor(kt, for: envelope) else {
            throw KeepTalkingTrustedEnvelopeCryptorError.missingCryptor(envelope.kind)
        }

        return try await cryptor.decrypt(envelope)
    }

    @KeepTalkingOperation
    private static func encryptActionCallRequestEnvelope(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingActionCallRequest
    ) async throws -> KeepTalkingAsymmetricCipherEnvelope {
        let encoded = try JSONEncoder().encode(request)
        return try await encryptAsymmetricPayload(
            encoded,
            recipientNodeID: request.targetNodeID,
            purpose: "action-call-request"
        )(kt)
    }

    @KeepTalkingOperation
    private static func decryptActionCallRequestEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope
    ) async throws -> KeepTalkingActionCallRequest {
        let payload = try await decryptAsymmetricPayload(
            envelope,
            expectedSenderNodeID: envelope.senderNodeID,
            purpose: "action-call-request"
        )(kt)
        let request = try JSONDecoder().decode(
            KeepTalkingActionCallRequest.self,
            from: payload
        )
        guard
            request.callerNodeID == envelope.senderNodeID,
            request.targetNodeID == envelope.recipientNodeID
        else {
            throw KeepTalkingClientError.malformedEncryptedActionCall
        }
        return request
    }

    @KeepTalkingOperation
    private static func encryptActionCallResultEnvelope(
        _ kt: KeepTalkingClientContext,
        _ result: KeepTalkingActionCallResult
    ) async throws -> KeepTalkingAsymmetricCipherEnvelope {
        let encoded = try JSONEncoder().encode(result)
        return try await encryptAsymmetricPayload(
            encoded,
            recipientNodeID: result.callerNodeID,
            purpose: "action-call-result"
        )(kt)
    }

    @KeepTalkingOperation
    private static func decryptActionCallResultEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope
    ) async throws -> KeepTalkingActionCallResult {
        let payload = try await decryptAsymmetricPayload(
            envelope,
            expectedSenderNodeID: envelope.senderNodeID,
            purpose: "action-call-result"
        )(kt)
        let result = try JSONDecoder().decode(
            KeepTalkingActionCallResult.self,
            from: payload
        )
        guard
            result.callerNodeID == envelope.recipientNodeID,
            result.targetNodeID == envelope.senderNodeID
        else {
            throw KeepTalkingClientError.malformedEncryptedActionCall
        }
        return result
    }

    @KeepTalkingOperation
    private static func encryptRequestAckEnvelope(
        _ kt: KeepTalkingClientContext,
        _ acknowledgement: KeepTalkingRequestAck
    ) async throws -> KeepTalkingAsymmetricCipherEnvelope {
        let encoded = try JSONEncoder().encode(acknowledgement)
        return try await encryptAsymmetricPayload(
            encoded,
            recipientNodeID: acknowledgement.callerNodeID,
            purpose: "request-ack"
        )(kt)
    }

    @KeepTalkingOperation
    private static func decryptRequestAckEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope
    ) async throws -> KeepTalkingRequestAck {
        let payload = try await decryptAsymmetricPayload(
            envelope,
            expectedSenderNodeID: envelope.senderNodeID,
            purpose: "request-ack"
        )(kt)
        let acknowledgement = try JSONDecoder().decode(
            KeepTalkingRequestAck.self,
            from: payload
        )
        guard
            acknowledgement.callerNodeID == envelope.recipientNodeID,
            acknowledgement.targetNodeID == envelope.senderNodeID
        else {
            throw KeepTalkingClientError.malformedEncryptedRequestAck
        }
        return acknowledgement
    }

    @KeepTalkingOperation
    private static func encryptActionCatalogRequestEnvelope(
        _ kt: KeepTalkingClientContext,
        _ request: KeepTalkingActionCatalogRequest
    ) async throws -> KeepTalkingAsymmetricCipherEnvelope {
        let encoded = try JSONEncoder().encode(request)
        return try await encryptAsymmetricPayload(
            encoded,
            recipientNodeID: request.targetNodeID,
            purpose: "action-catalog-request"
        )(kt)
    }

    @KeepTalkingOperation
    private static func decryptActionCatalogRequestEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope
    ) async throws -> KeepTalkingActionCatalogRequest {
        let payload = try await decryptAsymmetricPayload(
            envelope,
            expectedSenderNodeID: envelope.senderNodeID,
            purpose: "action-catalog-request"
        )(kt)
        let request = try JSONDecoder().decode(
            KeepTalkingActionCatalogRequest.self,
            from: payload
        )
        guard
            request.callerNodeID == envelope.senderNodeID,
            request.targetNodeID == envelope.recipientNodeID
        else {
            throw KeepTalkingClientError.malformedEncryptedActionCatalog
        }
        return request
    }

    @KeepTalkingOperation
    private static func encryptActionCatalogResultEnvelope(
        _ kt: KeepTalkingClientContext,
        _ result: KeepTalkingActionCatalogResult
    ) async throws -> KeepTalkingAsymmetricCipherEnvelope {
        let encoded = try JSONEncoder().encode(result)
        return try await encryptAsymmetricPayload(
            encoded,
            recipientNodeID: result.callerNodeID,
            purpose: "action-catalog-result"
        )(kt)
    }

    @KeepTalkingOperation
    private static func decryptActionCatalogResultEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope
    ) async throws -> KeepTalkingActionCatalogResult {
        let payload = try await decryptAsymmetricPayload(
            envelope,
            expectedSenderNodeID: envelope.senderNodeID,
            purpose: "action-catalog-result"
        )(kt)
        let result = try JSONDecoder().decode(
            KeepTalkingActionCatalogResult.self,
            from: payload
        )
        guard
            result.callerNodeID == envelope.recipientNodeID,
            result.targetNodeID == envelope.senderNodeID
        else {
            throw KeepTalkingClientError.malformedEncryptedActionCatalog
        }
        return result
    }

    @KeepTalkingOperation
    private static func encryptAgentTurnContinuationResponseEnvelope(
        _ kt: KeepTalkingClientContext,
        _ response: KeepTalkingAgentTurnContinuationResponse
    ) async throws -> KeepTalkingAsymmetricCipherEnvelope {
        let encoded = try JSONEncoder().encode(response)
        return try await encryptAsymmetricPayload(
            encoded,
            recipientNodeID: response.originNodeID,
            purpose: "agent-turn-continuation-response"
        )(kt)
    }

    @KeepTalkingOperation
    private static func decryptAgentTurnContinuationResponseEnvelope(
        _ kt: KeepTalkingClientContext,
        _ envelope: KeepTalkingAsymmetricCipherEnvelope
    ) async throws -> KeepTalkingAgentTurnContinuationResponse {
        let payload = try await decryptAsymmetricPayload(
            envelope,
            expectedSenderNodeID: envelope.senderNodeID,
            purpose: "agent-turn-continuation-response"
        )(kt)
        let response = try JSONDecoder().decode(
            KeepTalkingAgentTurnContinuationResponse.self,
            from: payload
        )
        guard
            response.responderNodeID == envelope.senderNodeID,
            response.originNodeID == envelope.recipientNodeID
        else {
            throw KeepTalkingClientError.malformedEncryptedActionCall
        }
        return response
    }
}
