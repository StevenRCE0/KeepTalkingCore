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
    private static func encryptActionCallRequestEnvelope(
        _ kt: any KeepTalkingReceivingContext,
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
        _ kt: any KeepTalkingReceivingContext,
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
    private static func encryptAgentTurnContinuationResponseEnvelope(
        _ kt: any KeepTalkingReceivingContext,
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
        _ kt: any KeepTalkingReceivingContext,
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
